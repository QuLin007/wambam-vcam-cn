// VCamAudioEngine.m -- Produces the audio that replaces the live microphone
//
// Threading contract -- read before editing:
//   The replacement is requested from BWAudioConverterNode's own render thread,
//   which is part of the live capture graph. That thread must NEVER block on
//   I/O: stalling it stalls the graph, and a long enough stall trips the media
//   watchdog, which takes cameracaptured (and the host app) down. So the render
//   thread here only ever does lock-free-ish work -- copy already-decoded PCM out
//   of a ring buffer and build a CMSampleBuffer. All AVAssetReader decoding
//   happens ahead of time on a private queue (`_q`) that keeps the ring topped
//   up. If the ring is short (startup, or the file briefly can't keep pace) the
//   shortfall is filled with silence for that one buffer -- quiet, never a block
//   and never the real mic leaking through.
//
//   Ownership of state:
//     * `_ring`, `_pendingASBD`, `_havePending`  -- guarded by `_ringLock`;
//       touched by BOTH the render thread and `_q`.
//     * everything else (`_reader`, `_output`, `_carry`, `_targetASBD`,
//       `_haveTarget`, `_url`, `_ringCap`)       -- touched ONLY on `_q`.

#import "VCamAudioEngine.h"
#import "VCamMediaSource.h"
#import "VCamTypes.h"
#import "VCamLicense.h"
#import "VCamFrameEngine.h"
#import "VCamPaths.h"
#import <AVFoundation/AVFoundation.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdarg.h>

// ---- debug log (audio.log in the shared library dir) --------------------
static void vcam_audio_log(const char *fmt, ...) {
    NSString *dir = VCamLibraryDir();
    if (dir.length == 0) return;
    NSString *path = [dir stringByAppendingPathComponent:@"audio.log"];
    static FILE *fp = NULL;
    if (!fp) fp = fopen(path.fileSystemRepresentation, "a");
    if (!fp) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fputc('\n', fp);
    fflush(fp);
}

// Target fill expressed in seconds of audio; the byte cap is derived per format.
static const double kVCamAudioRingSeconds = 0.5;
static const size_t kVCamAudioRingMinBytes = 64 * 1024;
static const size_t kVCamAudioRingMaxBytes = 2 * 1024 * 1024;

static NSInteger vcam_audio_offset_ms(void) {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:VCamConfigPath()];
    id v = [cfg isKindOfClass:NSDictionary.class] ? cfg[@kVCamPrefAudioOffsetMs] : nil;
    NSInteger ms = [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0;
    if (ms < -500) ms = -500;
    if (ms > 500)  ms = 500;
    return ms;
}

@implementation VCamAudioEngine {
    dispatch_queue_t _q;

    // -- `_q`-only reader state ------------------------------------------
    NSURL                      *_url;          // file for Video/Custom (nil otherwise)
    AVAssetReader              *_reader;
    AVAssetReaderTrackOutput   *_output;
    AudioStreamBasicDescription _targetASBD;   // format the reader is emitting
    BOOL                        _haveTarget;
    NSMutableData              *_carry;         // decoded bytes not yet ringed
    size_t                      _ringCap;
    double                      _loopSec;       // video track duration = loop period
    double                      _loopRemainingSec;
    size_t                      _loopBytesWritten;
    NSInteger                   _lastOffsetMs;
    BOOL                        _computeStartFromClock;

    // -- shared, under _ringLock -----------------------------------------
    os_unfair_lock              _ringLock;
    NSMutableData              *_ring;          // decoded PCM in _targetASBD
    AudioStreamBasicDescription _pendingASBD;   // format the render thread needs
    BOOL                        _havePending;

    _Atomic bool                _refillScheduled;
}

+ (VCamAudioEngine *)sharedEngine {
    static VCamAudioEngine *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _q        = dispatch_queue_create("com.yiffysec.vcam.audioengine",
                                       DISPATCH_QUEUE_SERIAL);
    _carry    = [NSMutableData data];
    _ring     = [NSMutableData data];
    _ringLock = OS_UNFAIR_LOCK_INIT;
    _ringCap  = kVCamAudioRingMinBytes;
    atomic_store(&_refillScheduled, false);
    return self;
}

// -- Configuration --------------------------------------------------------
- (void)configureWithSource:(VCamMediaSource *)source {
    NSURL *url = source.audioURL;   // nil for None/Microphone
    vcam_audio_log("configure called: url=%s", url.path.UTF8String ?: "(nil)");
    dispatch_async(_q, ^{
        if ((url == nil && self->_url == nil) ||
            [url.path isEqualToString:self->_url.path]) {
            return;   // unchanged
        }
        self->_url = url;
        self->_computeStartFromClock = YES;   // first build aligns to the video clock
        [self teardownReader];
        os_unfair_lock_lock(&self->_ringLock);
        [self->_ring setLength:0];
        self->_havePending = NO;
        os_unfair_lock_unlock(&self->_ringLock);
        VCamLogI("audio: source set to %{public}@", url.lastPathComponent ?: @"(none)");
        vcam_audio_log("configure: url SET -> %s", url.path.UTF8String ?: "(nil)");
    });
}

- (void)resyncIfOffsetChanged {
    NSInteger ms = vcam_audio_offset_ms();
    dispatch_async(_q, ^{
        if (ms == self->_lastOffsetMs) return;
        self->_lastOffsetMs = ms;
        self->_computeStartFromClock = YES;
        [self teardownReader];
        os_unfair_lock_lock(&self->_ringLock);
        [self->_ring setLength:0];
        os_unfair_lock_unlock(&self->_ringLock);
        self->_loopBytesWritten = 0;
        VCamLogI("audio: offset %ld ms -- resync to video", (long)ms);
    });
}

// -- Replacement (render thread) ------------------------------------------
- (CMSampleBufferRef)replacementForBuffer:(CMSampleBufferRef)original
                                      mode:(VCamAudioMode)mode
                                     muted:(BOOL)muted {
    if (!original) return NULL;
    if (!VCamLicenseOK()) return NULL;   // unlicensed: pass the real microphone

    // Microphone, unmuted: the one mode that passes the real audio through.
    if (mode == VCamAudioMicrophone && !muted) return NULL;

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(original);
    if (!fmt || CMFormatDescriptionGetMediaType(fmt) != kCMMediaType_Audio) {
        return NULL;   // not audio we understand -- leave it alone
    }
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    if (!asbd || asbd->mBytesPerFrame == 0) return NULL;

    CMItemCount frames = CMSampleBufferGetNumSamples(original);
    if (frames <= 0) return NULL;

    size_t bytesNeeded = (size_t)frames * asbd->mBytesPerFrame;

    NSMutableData *pcm;
    BOOL wantFile = (mode == VCamAudioVideo || mode == VCamAudioCustom);
    static int sReplN = 0;
    if (sReplN < 6 || (sReplN % 200) == 0)
        vcam_audio_log("repl #%d mode=%d muted=%d wantFile=%d need=%zu",
                       sReplN, (int)mode, (int)muted, (int)wantFile, bytesNeeded);
    sReplN++;

    if (wantFile) {
        pcm = [self takeFromRing:bytesNeeded wantASBD:asbd];   // never blocks
    }
    if (!pcm) {
        // Silence: a correctly sized, zero-filled buffer. Always works, and is
        // what None / muted / a not-yet-primed file all resolve to.
        pcm = [NSMutableData dataWithLength:bytesNeeded];
    }

    return [self bufferWithPCM:pcm frames:frames format:fmt timing:original];
}

/// Copies up to `bytesNeeded` bytes of decoded PCM out of the ring, consuming
/// them, and zero-pads any shortfall so the result is always exactly the size
/// asked for. Publishes the format the render thread needs and schedules a
/// background refill. Returns nil only when there is nothing decoded yet AND the
/// caller should treat the whole buffer as silence (same effect as a zero-pad,
/// but lets None/muted skip the ring entirely upstream).
- (NSMutableData *)takeFromRing:(size_t)bytesNeeded
                       wantASBD:(const AudioStreamBasicDescription *)asbd {
    NSMutableData *out = [NSMutableData dataWithCapacity:bytesNeeded];

    os_unfair_lock_lock(&_ringLock);
    {
        static int sTakeN = 0;
        if (sTakeN < 5 || (sTakeN % 300) == 0)
            vcam_audio_log("take #%d need=%zu ring=%lu havePending=%d",
                           sTakeN, bytesNeeded, (unsigned long)_ring.length, (int)_havePending);
        sTakeN++;
    }

    // Tell the prefetcher which format to decode into. A change clears the ring
    // so the render thread never reads bytes in a stale format.
    if (!_havePending || memcmp(&_pendingASBD, asbd, sizeof(*asbd)) != 0) {
        _pendingASBD = *asbd;
        _havePending = YES;
        [_ring setLength:0];
    }

    NSUInteger take = MIN((NSUInteger)bytesNeeded, _ring.length);
    if (take > 0) {
        [out appendBytes:_ring.bytes length:take];
        [_ring replaceBytesInRange:NSMakeRange(0, take) withBytes:NULL length:0];
    }

    os_unfair_lock_unlock(&_ringLock);

    if (out.length < bytesNeeded) {
        out.length = bytesNeeded;   // zero-pads the shortfall with silence
    }

    [self scheduleRefill];
    return out;
}

// -- Background prefetch (`_q`) --------------------------------------------
- (void)scheduleRefill {
    bool expected = false;
    if (!atomic_compare_exchange_strong(&_refillScheduled, &expected, true)) {
        return;   // a refill is already queued
    }
    dispatch_async(_q, ^{
        atomic_store(&self->_refillScheduled, false);
        @try {
            [self refill];
        } @catch (NSException *ex) {
            VCamLogE("audio: refill threw %{public}@", ex.reason);
        }
    });
}

- (void)refill {
    static int sRefillN = 0;
    if (sRefillN < 5 || (sRefillN % 200) == 0) {
        os_unfair_lock_lock(&_ringLock);
        size_t rl = _ring.length;
        BOOL hp = _havePending;
        os_unfair_lock_unlock(&_ringLock);
        vcam_audio_log("refill #%d ring=%zu cap=%zu url=%s havePending=%d",
                       sRefillN, rl, _ringCap, _url ? _url.path.UTF8String : "(nil)", (int)hp);
    }
    sRefillN++;
    if (!_url) return;

    // Adopt the render thread's requested format if it changed.
    AudioStreamBasicDescription want;
    BOOL have;
    os_unfair_lock_lock(&_ringLock);
    want = _pendingASBD;
    have = _havePending;
    os_unfair_lock_unlock(&_ringLock);
    if (!have) return;

    if (!_haveTarget || memcmp(&_targetASBD, &want, sizeof(want)) != 0 || !_reader) {
        [self teardownReader];
        if (![self buildReaderForASBD:&want]) return;
        _ringCap = [self ringCapForASBD:&want];
    }

    int loops = 0;
    for (;;) {
        os_unfair_lock_lock(&_ringLock);
        BOOL full    = (_ring.length >= _ringCap);
        BOOL stale   = (memcmp(&_pendingASBD, &_targetASBD, sizeof(_targetASBD)) != 0);
        os_unfair_lock_unlock(&_ringLock);

        if (stale) return;   // format changed under us; next refill rebuilds
        if (full)  return;

        NSData *chunk = [self nextChunk];
        if (!chunk) {
            // EOF: pad with silence up to the video's loop length first, so the
            // audio period matches the video period and the two never drift.
            if (_loopSec > 0.05) {
                double bps = _targetASBD.mSampleRate * (double)_targetASBD.mBytesPerFrame;
                size_t targetBytes = (size_t)(_loopRemainingSec * bps);
                if (_loopBytesWritten < targetBytes) {
                    size_t remain = targetBytes - _loopBytesWritten;
                    size_t pad = remain > 8192 ? 8192 : remain;
                    chunk = [NSMutableData dataWithLength:pad];
                }
            }
            if (!chunk) {
                if (++loops > 2) return;   // file yields nothing -- avoid a spin
                [self restartReader];      // seamless loop from the top
                continue;
            }
        }
        loops = 0;
        _loopBytesWritten += chunk.length;

        os_unfair_lock_lock(&_ringLock);
        if (memcmp(&_pendingASBD, &_targetASBD, sizeof(_targetASBD)) == 0) {
            [_ring appendData:chunk];
        } else {
            [_ring setLength:0];
            os_unfair_lock_unlock(&_ringLock);
            return;
        }
        os_unfair_lock_unlock(&_ringLock);
    }
}

- (size_t)ringCapForASBD:(const AudioStreamBasicDescription *)asbd {
    double bytesPerSec = asbd->mSampleRate * (double)asbd->mBytesPerFrame;
    size_t cap = (size_t)(bytesPerSec * kVCamAudioRingSeconds);
    if (cap < kVCamAudioRingMinBytes) cap = kVCamAudioRingMinBytes;
    if (cap > kVCamAudioRingMaxBytes) cap = kVCamAudioRingMaxBytes;
    return cap;
}

// -- AVAssetReader plumbing (all `_q`) ------------------------------------
- (BOOL)buildReaderForASBD:(const AudioStreamBasicDescription *)asbd {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:_url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (!tracks.count) {
        VCamLogI("audio: %{public}@ has no audio track", _url.lastPathComponent);
        vcam_audio_log("buildReader: NO audio track (%s)", _url.path.UTF8String ?: "(nil)");
        return NO;
    }

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader) { VCamLogE("audio: reader init failed %{public}@", err); vcam_audio_log("buildReader: reader init failed %s", err.localizedDescription.UTF8String ?: "?"); return NO; }

    // Ask the reader for LPCM in exactly the target format, so no separate
    // conversion step is needed and the bytes drop straight into the ring.
    NSDictionary *settings = @{
        AVFormatIDKey:            @(kAudioFormatLinearPCM),
        AVSampleRateKey:          @(asbd->mSampleRate),
        AVNumberOfChannelsKey:    @(asbd->mChannelsPerFrame),
        AVLinearPCMBitDepthKey:   @((asbd->mBitsPerChannel) ?: 16),
        AVLinearPCMIsFloatKey:    @((asbd->mFormatFlags & kAudioFormatFlagIsFloat) ? YES : NO),
        AVLinearPCMIsBigEndianKey:@((asbd->mFormatFlags & kAudioFormatFlagIsBigEndian) ? YES : NO),
        AVLinearPCMIsNonInterleaved:@((asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? YES : NO),
    };
    AVAssetReaderTrackOutput *out =
        [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tracks.firstObject
                                                   outputSettings:settings];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out]) {
        VCamLogE("audio: reader rejected target LPCM format");
        vcam_audio_log("buildReader: rejected LPCM rate=%.0f ch=%u bpf=%u",
                       asbd->mSampleRate, asbd->mChannelsPerFrame, asbd->mBytesPerFrame);
        return NO;
    }
    [reader addOutput:out];
    // --- A/V sync ---
    // Start the audio at the video engine's current position minus the
    // user-chosen offset, and make every loop exactly the video track's
    // length, so picture and sound share one clock and one loop period.
    NSArray<AVAssetTrack *> *vtracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    CMTime loopDur = kCMTimeZero;
    if (vtracks.count) loopDur = vtracks.firstObject.timeRange.duration;
    if (!(CMTIME_IS_VALID(loopDur) && CMTIME_IS_NUMERIC(loopDur) &&
          CMTIME_COMPARE_INLINE(loopDur, >, kCMTimeZero))) {
        loopDur = tracks.firstObject.timeRange.duration;
    }
    double loopSec = CMTIME_IS_VALID(loopDur) ? CMTimeGetSeconds(loopDur) : 0;
    if (!(loopSec > 0.05)) loopSec = 0;
    NSInteger offsetMs  = vcam_audio_offset_ms();
    double    offsetSec = offsetMs / 1000.0;
    double    startAt   = 0;
    if (loopSec > 0) {
        if (_computeStartFromClock) {
            startAt = [VCamFrameEngine.sharedEngine currentMediaTimeSeconds] - offsetSec;
            _computeStartFromClock = NO;
        } else {
            startAt = -offsetSec;
        }
        while (startAt < 0)        startAt += loopSec;
        while (startAt >= loopSec) startAt -= loopSec;
        reader.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(startAt, 600),
                                           CMTimeMakeWithSeconds(loopSec - startAt, 600));
    }
    _loopSec          = loopSec;
    _loopRemainingSec = (loopSec > 0) ? (loopSec - startAt) : 0;
    _loopBytesWritten = 0;
    _lastOffsetMs     = offsetMs;

    vcam_audio_log("buildReader: entering startReading loopSec=%.2f startAt=%.2f offset=%ld rate=%.0f ch=%u",
                   loopSec, startAt, (long)offsetMs, asbd->mSampleRate, asbd->mChannelsPerFrame);
    if (![reader startReading]) {
        VCamLogE("audio: startReading failed %{public}@", reader.error);
        vcam_audio_log("buildReader: startReading FAILED %s", reader.error.localizedDescription.UTF8String ?: "?");
        return NO;
    }
    vcam_audio_log("buildReader: startReading OK");

    _reader     = reader;
    _output     = out;
    _targetASBD = *asbd;
    _haveTarget = YES;
    [_carry setLength:0];
    return YES;
}

- (NSData *)nextChunk {
    if (!_output) return nil;
    CMSampleBufferRef sb = [_output copyNextSampleBuffer];
    if (!sb) return nil;

    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
    if (!block) { CFRelease(sb); return nil; }

    size_t total = 0;
    char *ptr = NULL;
    OSStatus err = CMBlockBufferGetDataPointer(block, 0, NULL, &total, &ptr);
    if (err != noErr || !ptr || total == 0) { CFRelease(sb); return nil; }

    NSData *data = [NSData dataWithBytes:ptr length:total];
    CFRelease(sb);
    return data;
}

- (void)restartReader {
    AudioStreamBasicDescription asbd = _targetASBD;
    BOOL had = _haveTarget;
    [self teardownReader];
    if (had) [self buildReaderForASBD:&asbd];
}

- (void)teardownReader {
    [_reader cancelReading];
    _reader     = nil;
    _output     = nil;
    _haveTarget = NO;
    [_carry setLength:0];
}

// -- Build a CMSampleBuffer from PCM --------------------------------------
- (CMSampleBufferRef)bufferWithPCM:(NSData *)pcm
                            frames:(CMItemCount)frames
                            format:(CMFormatDescriptionRef)fmt
                            timing:(CMSampleBufferRef)original
                                    CF_RETURNS_RETAINED {
    // kCMBlockBufferAssureMemoryNowFlag forces the backing memory to be
    // allocated here, so the ReplaceDataBytes copy below has somewhere to land --
    // without it the allocation can be deferred and the copy fails.
    CMBlockBufferRef block = NULL;
    OSStatus err = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, pcm.length, kCFAllocatorDefault, NULL,
        0, pcm.length, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (err != noErr || !block) return NULL;

    err = CMBlockBufferReplaceDataBytes(pcm.bytes, block, 0, pcm.length);
    if (err != noErr) { CFRelease(block); return NULL; }

    CMSampleTimingInfo timing = {0};
    CMSampleBufferGetSampleTimingInfo(original, 0, &timing);
    if (!CMTIME_IS_VALID(timing.presentationTimeStamp)) {
        timing.presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock());
    }

    CMSampleBufferRef out = NULL;
    err = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault, block, fmt, frames,
        timing.presentationTimeStamp, NULL, &out);
    CFRelease(block);

    if (err != noErr || !out) {
        if (out) CFRelease(out);
        return NULL;
    }
    return out;
}

@end
