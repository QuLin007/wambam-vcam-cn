// VCamPreviewViewController.m -- see header.
#import "VCamPreviewViewController.h"
#import <AVFoundation/AVFoundation.h>
#import <AVFoundation/AVPlayer.h>
#import <AVFoundation/AVPlayerItem.h>
#import <AVFoundation/AVAudioSession.h>

@interface VCamPreviewViewController ()
@property (nonatomic, copy)   NSString *path;
@property (nonatomic, assign) BOOL isVideo;
@property (nonatomic, strong, nullable) AVPlayer *player;
@property (nonatomic, strong, nullable) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UILabel *hintLabel;
@end

@implementation VCamPreviewViewController

- (instancetype)initWithPath:(NSString *)path isVideo:(BOOL)isVideo title:(NSString *)title {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    _path = path.copy;
    _isVideo = isVideo;
    self.title = title;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    if (self.isVideo) {
        NSURL *url = [NSURL fileURLWithPath:self.path];
        AVPlayer *player = [AVPlayer playerWithURL:url];
        player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        self.player = player;

        AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
        layer.videoGravity = AVLayerVideoGravityResizeAspect;
        layer.frame = self.view.bounds;
        layer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view.layer addSublayer:layer];
        self.playerLayer = layer;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(itemDidEnd:)
                                                     name:AVPlayerItemDidPlayToEndTimeNotification
                                                   object:player.currentItem];

        UITapGestureRecognizer *tap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(togglePlay)];
        [self.view addGestureRecognizer:tap];
    } else {
        UIImage *img = [UIImage imageWithContentsOfFile:self.path];
        UIImageView *iv = [[UIImageView alloc] initWithImage:img];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.frame = self.view.bounds;
        iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:iv];
    }

    UILabel *hint = [[UILabel alloc] init];
    hint.text = self.isVideo ? @"点按画面暂停 / 继续 · 播放带原声（用来对广播出时的口型）"
                             : @"静帧图片预览";
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.75];
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hint];
    [NSLayoutConstraint activateConstraints:@[
        [hint.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [hint.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [hint.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
    ]];
    self.hintLabel = hint;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    NSError *err = nil;
    AVAudioSession *s = AVAudioSession.sharedInstance;
    [s setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:&err];
    [s setActive:YES error:&err];
    if (self.player) [self.player play];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.player pause];
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)itemDidEnd:(NSNotification *)note {
    AVPlayerItem *item = note.object;
    [item seekToTime:kCMTimeZero];
    [self.player play];
}

- (void)togglePlay {
    if (!self.player) return;
    if (self.player.rate > 0) [self.player pause];
    else                     [self.player play];
}

@end
