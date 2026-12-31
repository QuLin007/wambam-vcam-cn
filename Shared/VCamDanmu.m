// VCamDanmu.m -- Douyin live danmaku client, ported from the PC-side
// DouyinLiveWebFetcher (liveMan.py). Runs in SpringBoard (never inside Douyin).
//
// Flow:  ttwid cookie -> (optional) resolve room_id from web_rid -> build the
// webcast ws URL -> md5 of the 13 signing params -> get_sign() in JSC ->
// connect NSURLSessionWebSocketTask -> gzip PushFrame -> Response -> messages
// -> ChatMessage(user.nickName / content) -> rule match -> notification.
//
// Everything is best-effort: any failure logs to assistant.log and retries.

#import "VCamDanmu.h"
#import "VCamPaths.h"
#import "VCamConfig.h"
#import <JavaScriptCore/JavaScriptCore.h>
#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>
#import <objc/runtime.h>
#include <stdarg.h>

NSString *const VCamDanmuSuggestionNotification = @"VCamAssistantSuggestion";

static NSString *const kDanmuUA =
    @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    @"(KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36 Edg/140.0.0.0";

static void danmu_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    static NSLock *lk = nil; if (!lk) lk = [NSLock new];
    NSString *line = [NSString stringWithFormat:@"%.1f %@\n", CFAbsoluteTimeGetCurrent(), body];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = [VCamLibraryDir() stringByAppendingPathComponent:@"assistant.log"];
    [lk lock];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:d attributes:@{ NSFilePosixPermissions: @(0644) }];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { @try { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; } @catch (...) {} }
    }
    [lk unlock];
}

// ---- protobuf (minimal reader / writer) ---------------------------------
typedef struct { const uint8_t *p; size_t len; size_t pos; } VCPB;

static BOOL vcpb_varint(VCPB *r, uint64_t *v) {
    uint64_t out = 0; int shift = 0;
    while (r->pos < r->len) {
        uint8_t b = r->p[r->pos++];
        out |= ((uint64_t)(b & 0x7F)) << shift;
        if ((b & 0x80) == 0) { *v = out; return YES; }
        shift += 7;
        if (shift >= 70) return NO;
    }
    return NO;
}

static BOOL vcpb_next(VCPB *r, uint32_t *field, uint32_t *wire, uint64_t *v,
                      const uint8_t **data, size_t *dlen) {
    if (r->pos >= r->len) return NO;
    uint64_t key;
    if (!vcpb_varint(r, &key)) return NO;
    *field = (uint32_t)(key >> 3);
    *wire  = (uint32_t)(key & 7);
    *data = NULL; *dlen = 0; *v = 0;
    switch (*wire) {
        case 0: return vcpb_varint(r, v);
        case 1: if (r->len - r->pos < 8) return NO; r->pos += 8; return YES;
        case 5: if (r->len - r->pos < 4) return NO; r->pos += 4; return YES;
        case 2: {
            uint64_t l = 0;
            if (!vcpb_varint(r, &l)) return NO;
            if (l > (uint64_t)(r->len - r->pos)) return NO;
            *data = r->p + r->pos; *dlen = (size_t)l; r->pos += (size_t)l; return YES;
        }
        default: return NO;
    }
}

static NSString *vcpb_str(const uint8_t *d, size_t n) {
    if (!d || !n) return nil;
    return [[NSString alloc] initWithBytes:d length:n encoding:NSUTF8StringEncoding];
}

static void vcpb_put_varint(NSMutableData *d, uint64_t v) {
    do { uint8_t b = (uint8_t)(v & 0x7F); v >>= 7; if (v) b |= 0x80; [d appendBytes:&b length:1]; } while (v);
}
static void vcpb_put_tag(NSMutableData *d, uint32_t f, uint32_t w) {
    vcpb_put_varint(d, ((uint64_t)f << 3) | w);
}
static void vcpb_put_bytes(NSMutableData *d, uint32_t f, const void *p, size_t n) {
    vcpb_put_tag(d, f, 2); vcpb_put_varint(d, n);
    if (n) [d appendBytes:p length:n];
}
static void vcpb_put_str(NSMutableData *d, uint32_t f, NSString *s) {
    NSData *b = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    vcpb_put_bytes(d, f, b.bytes, b.length);
}
static void vcpb_put_uint(NSMutableData *d, uint32_t f, uint64_t v) {
    vcpb_put_tag(d, f, 0); vcpb_put_varint(d, v);
}

// ---- gzip ----------------------------------------------------------------
static NSData *danmu_gunzip(NSData *in) {
    if (in.length == 0) return nil;
    z_stream s; memset(&s, 0, sizeof s);
    if (inflateInit2(&s, 16 + MAX_WBITS) != Z_OK) return nil;
    s.next_in = (Bytef *)in.bytes; s.avail_in = (uInt)in.length;
    NSMutableData *out = [NSMutableData data];
    uint8_t buf[16384];
    int ret = Z_OK;
    do {
        s.next_out = buf; s.avail_out = sizeof buf;
        ret = inflate(&s, Z_NO_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END && ret != Z_BUF_ERROR) break;
        size_t have = sizeof(buf) - s.avail_out;
        if (have) [out appendBytes:buf length:have];
    } while (s.avail_out == 0 && ret != Z_STREAM_END);
    inflateEnd(&s);
    return out.length ? out : nil;
}

// ---- rule table (from 椰乡四季_助播规则.md) --------------------------------
static NSArray<NSArray<NSString *> *> *danmu_rules(void) {
    return @[
        @[ @"在哪", @"乐汇城4层" ], @[ @"地址", @"乐汇城4层" ],
        @[ @"几楼", @"乐汇城4层" ], @[ @"哪个商场", @"乐汇城4层" ],
        @[ @"营业时间", @"十点到九点" ], @[ @"几点开门", @"十点到九点" ],
        @[ @"几点关门", @"十点到九点" ], @[ @"营业到", @"十点到九点" ],
        @[ @"停车", @"乐汇城能停车" ], @[ @"车位", @"乐汇城能停车" ],
        @[ @"大桌", @"有大桌，有沙发位" ], @[ @"包间", @"有大桌，有沙发位" ],
        @[ @"沙发", @"有大桌，有沙发位" ], @[ @"带娃", @"有大桌，有沙发位" ],
        @[ @"好吃吗", @"4.5分，火锅榜第4" ], @[ @"评分", @"4.5分，火锅榜第4" ],
        @[ @"人均", @"看小黄车，领券更划算" ], @[ @"多少钱", @"看小黄车，领券更划算" ],
        @[ @"几块", @"看小黄车，领券更划算" ], @[ @"价格", @"看小黄车，领券更划算" ],
        @[ @"贵不贵", @"看小黄车，领券更划算" ], @[ @"便宜", @"看小黄车，领券更划算" ],
        @[ @"几家店", @"乐汇城一家" ], @[ @"别的门店", @"乐汇城一家" ],
        @[ @"招牌", @"原味椰子鸡，文昌鸡" ], @[ @"推荐", @"原味椰子鸡，文昌鸡" ],
        @[ @"必点", @"原味椰子鸡，文昌鸡" ],
        @[ @"什么鸡", @"文昌鸡半只" ], @[ @"什么锅底", @"椰子锅，可拼鸳鸯" ],
        @[ @"辣不辣", @"椰子锅，可拼鸳鸯" ], @[ @"辣吗", @"椰子锅，可拼鸳鸯" ],
        @[ @"鸳鸯", @"椰子锅，可拼鸳鸯" ],
        @[ @"别的锅底", @"菌香、五指毛桃、党参、无花果" ],
        @[ @"其他锅底", @"菌香、五指毛桃、党参、无花果" ],
        @[ @"几个人吃", @"2人1号，3人4号，4人5号，6人6号" ],
        @[ @"情侣", @"1号双人餐" ], @[ @"双人餐", @"1号双人餐" ],
        @[ @"2个人", @"1号双人餐" ], @[ @"两个人", @"1号双人餐" ],
        @[ @"一家三口", @"拍4号三人餐" ], @[ @"三个人", @"拍4号三人餐" ],
        @[ @"3个人", @"拍4号三人餐" ], @[ @"三人餐", @"拍4号三人餐" ],
        @[ @"4个人", @"5号四人餐" ], @[ @"四个人", @"5号四人餐" ],
        @[ @"四人餐", @"5号四人餐" ],
        @[ @"家庭聚会", @"6号六人餐" ], @[ @"聚餐", @"6号六人餐" ],
        @[ @"六人", @"6号六人餐" ],
        @[ @"工作日", @"3号工作日专享，周末不能用" ],
        @[ @"清远鸡", @"温氏散养清远鸡" ],
        @[ @"潮汕牛肉", @"8号潮汕牛肉，可叠加套餐" ],
        @[ @"加菜", @"8号潮汕牛肉，可叠加套餐" ],
        @[ @"不够吃", @"8号潮汕牛肉，可叠加套餐" ],
        @[ @"素菜", @"菠菜、娃娃菜、土豆片、金针菇" ],
        @[ @"主食", @"广式、菌香煲仔饭" ], @[ @"煲仔饭", @"广式、菌香煲仔饭" ],
        @[ @"甜品", @"清补凉、椰奶冻、雪花糍粑、咖椰吐司" ],
        @[ @"小吃", @"清补凉、椰奶冻、雪花糍粑、咖椰吐司" ],
        @[ @"代金券", @"2号100券，7号300券，7号全场通用" ],
        @[ @"券怎么用", @"2号100券，7号300券，7号全场通用" ],
        @[ @"能叠加吗", @"2号7号不限张数" ], @[ @"能买几张", @"2号7号不限张数" ],
        @[ @"什么不能用", @"除酒水饮料蘸料外通用" ],
        @[ @"能退吗", @"随时退，过期退" ], @[ @"过期了", @"随时退，过期退" ],
        @[ @"能打包吗", @"6号仅餐前外带" ], @[ @"外带", @"6号仅餐前外带" ],
        @[ @"外卖", @"6号仅餐前外带" ],
    ];
}

static NSString *danmu_reply_for(NSString *comment) {
    if (!comment.length) return nil;
    for (NSArray<NSString *> *rule in danmu_rules()) {
        if ([comment containsString:rule[0]]) return rule[1];
    }
    return nil;
}

// ---- client --------------------------------------------------------------
@interface VCamDanmuClient ()
@property (nonatomic, copy, nullable) NSString *room;
@property (nonatomic, strong, nullable) NSURLSession *session;
@property (nonatomic, strong, nullable) NSURLSessionWebSocketTask *ws;
@property (nonatomic, copy, nullable) NSString *ttwid;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL connecting;
@property (nonatomic, strong, nullable) NSTimer *heartbeat;
@property (nonatomic, strong, nullable) NSMutableDictionary<NSString *, NSNumber *> *lastReplyAt;
@property (nonatomic, assign) CFAbsoluteTime lastLLMAt;
@end

static NSString *const kDefaultDanmuLLMKey = @"sk-4b51d1a008a745d8abc30f2dfd110404";

static BOOL danmu_looks_like_question(NSString *s) {
    if (!s.length) return NO;
    NSArray<NSString *> *keys = @[ @"?", @"？", @"吗", @"多少", @"几个", @"几楼", @"几点", @"怎么",
                                   @"什么", @"哪", @"能不能", @"可以", @"有没有", @"好吃", @"推荐",
                                   @"停车", @"营业", @"地址", @"券", @"人均", @"贵", @"几个人", @"几个人吃" ];
    for (NSString *k in keys) if ([s containsString:k]) return YES;
    return NO;
}

static NSString *danmu_system_prompt(void) {
    NSString *custom = [[VCamConfig shared] stringForKey:@"danmuShopPrompt"];
    if (custom.length) {
        return [custom stringByAppendingString:@"\n只输出一句直接给观众的回复，不超过15个字，不要引号、不要解释、不要换行。绝不报任何价格数字（问价就回「看小黄车，领券更划算」），没写到的就回「问店员」。"];
    }
    return @"你是海南椰子鸡（石家庄乐汇城店）直播间的小助手，帮主播在公屏回复观众提问。"
    "只输出一句直接给观众的回复，不超过15个字，不要引号、不要解释、不要换行。"
    "只能依据下面信息回答，绝不编造、绝不报任何价格数字（多少钱、人均、券后价都不说，遇到问价就回「看小黄车，领券更划算」）。"
    "不知道或没写的就回「问店员」。\n"
    "店：椰乡四季·海南椰子鸡（乐汇城店），地址石家庄中山东路乐汇城4层，营业时间10:00-21:00，"
    "有大桌、沙发位，可停车，评分4.5，火锅人气榜第4，只有乐汇城一家店。\n"
    "1号双人餐：三个椰子现开锅底（可免费升级鸳鸯锅：加选菌香鸡汤/五指毛桃/黄芪党参/无花果任一锅底），原味椰子鸡半只（文昌鸡），"
    "鲜切安格斯肥牛，手工虾滑，素菜菠菜娃娃菜七彩土豆片金针菇，煲仔饭2选1（广式/招牌菌香），海南甜品小吃5选2（清补凉/斑斓咖椰吐司/木瓜椰奶冻/手工椰奶冻/雪花糍粑），"
    "灵魂风味蘸料2份；全周可用、免预约、仅堂食。\n"
    "2号100元代金券：除酒水饮料蘸料外全场通用，不限张数可叠加，30天内有效，随时退过期退。\n"
    "3号工作日专享双人餐（周六日不能用）：锅底4选1，温氏散养清远鸡半只，沙葱/沙姜/椰香手切鸡都含，素菜4样，煲仔饭2选1，清补凉和雪花糍粑都含，蘸料2份。\n"
    "4号三人餐：锅底4选2（不可重复：三个现开椰子/海南糟粕醋/冬阴功/菌香鸡汤），原味椰子鸡半只，安格斯肥牛，"
    "潮汕鲜切牛肉4选1（吊龙/肥拼/匙柄/牛腩排），手工虾滑，素菜，煲仔饭2选1，小吃5选2，蘸料3份。\n"
    "5号四人餐：锅底4选2（可重复），原味椰子鸡半只，安格斯肥牛，潮汕手工牛肉4选2（不可重复：吊龙/匙柄/肥拼/牛腩排），"
    "菌香四宫格，煲仔饭2选1，小吃7选3，蘸料4份。\n"
    "6号六人餐（仅餐前外带）：锅底4选2（可重复），椰子鸡半只，潮汕牛肉4选3（可重复），羊肚菌竹荪2选1，谷饲奶香肥牛，"
    "素菜，菌香四宫格，煲仔饭大份2选1，小吃8选4，蘸料6份。\n"
    "7号300元代金券：全场通用，不限张数，30天有效。\n"
    "8号潮汕牛肉：潮汕鲜切牛肉4选1（吊龙/肥拼/匙柄/牛腩排），可叠加套餐使用。\n"
    "人数对应：2人→1号；3人/一家三口→4号；4人→5号；6人/家庭聚会→6号；3号是工作日专享，周末不能用。";
}

@implementation VCamDanmuClient

+ (instancetype)shared {
    static VCamDanmuClient *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [VCamDanmuClient new]; });
    return s;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _lastReplyAt = [NSMutableDictionary dictionary];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyAlways;
    _session = [NSURLSession sessionWithConfiguration:cfg];
    return self;
}

- (void)stop {
    self.running = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectNow) object:nil];
    [self.heartbeat invalidate]; self.heartbeat = nil;
    [self.ws cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
    self.ws = nil;
}

- (void)startWithRoom:(NSString *)room {
    if (!room.length) { danmu_log(@"danmu: no room id configured"); return; }
    [self stop];
    self.room = room;
    self.running = YES;
    danmu_log(@"danmu: start room=%@", room);
    [self loadJS];
    [self fetchTtwid];
}

- (void)loadJS {
    static BOOL loaded = NO;
    static JSContext *ctx = nil;
    if (loaded) return;
    loaded = YES;
    NSString *dir = VCamLibraryDir();
    NSString *sign = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"sign.js"]
                                                encoding:NSUTF8StringEncoding error:nil];
    NSString *ab = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"a_bogus.js"]
                                              encoding:NSUTF8StringEncoding error:nil];
    if (!sign.length || !ab.length) {
        danmu_log(@"danmu: missing JS (sign=%lu ab=%lu)", (unsigned long)sign.length, (unsigned long)ab.length);
        return;
    }
    ctx = [[JSContext alloc] init];
    __weak JSContext *wctx = ctx;
    ctx.exceptionHandler = ^(JSContext *c, JSValue *ex) {
        (void)wctx;
        danmu_log(@"danmu: JS exception %@", ex.toString);
    };
    [ctx evaluateScript:@"var console = { log: function(){}, error: function(){} };"];
    [ctx evaluateScript:sign];
    [ctx evaluateScript:ab];
    if (ctx[@"get_sign"].isUndefined) {
        danmu_log(@"danmu: get_sign missing after sign.js");
    }
    // keep for later use
    objc_setAssociatedObject(self, "vcam.danmu.jsctx", ctx, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (JSContext *)jsctx {
    return objc_getAssociatedObject(self, "vcam.danmu.jsctx");
}

- (NSString *)callSignForMD5:(NSString *)md5 {
    JSContext *ctx = self.jsctx;
    if (!ctx) return nil;
    ctx[@"__md5"] = md5;
    JSValue *v = [ctx evaluateScript:@"get_sign(__md5)"];
    if (!v.isString) return nil;
    return v.toString;
}

// ---- cookie / room -------------------------------------------------------
- (void)fetchTtwid {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://live.douyin.com/"]];
    req.timeoutInterval = 15;
    [req setValue:kDanmuUA forHTTPHeaderField:@"User-Agent"];
    [[self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)data;
        NSString *ttwid = nil;
        for (NSHTTPCookie *c in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies]) {
            if ([c.name isEqualToString:@"ttwid"]) { ttwid = c.value; }
        }
        if (!ttwid.length) {
            danmu_log(@"danmu: no ttwid (err=%@)", err.localizedDescription);
            if (self.running) [self performSelector:@selector(retryLater) withObject:nil afterDelay:10];
            return;
        }
        self.ttwid = ttwid;
        danmu_log(@"danmu: ttwid ok (%lu)", (unsigned long)ttwid.length);
        [self resolveRoomOrConnect];
    }] resume];
}

- (void)retryLater {
    if (!self.running) return;
    [self startWithRoom:self.room];
}

- (void)resolveRoomOrConnect {
    NSString *room = self.room ?: @"";
    if (room.length >= 15) { [self openSocketWithRoom:room]; return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithFormat:@"https://live.douyin.com/%@", room]]];
    req.timeoutInterval = 15;
    [req setValue:kDanmuUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"ttwid=%@&msToken=%@; __ac_nonce=0123407cc00a9e438deb4",
                    self.ttwid ?: @"", [self randomMsToken]] forHTTPHeaderField:@"Cookie"];
    [[self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp;
        NSString *html = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        NSString *rid = nil;
        if (html.length) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"roomId[^0-9]{1,8}([0-9]{10,})" options:0 error:nil];
            NSTextCheckingResult *m = [re firstMatchInString:html options:0 range:NSMakeRange(0, html.length)];
            if (m && m.numberOfRanges > 1) rid = [html substringWithRange:[m rangeAtIndex:1]];
        }
        if (!rid.length) {
            danmu_log(@"danmu: room resolve failed (err=%@)", err.localizedDescription);
            if (self.running) [self performSelector:@selector(retryLater) withObject:nil afterDelay:10];
            return;
        }
        danmu_log(@"danmu: resolved room_id=%@", rid);
        [self openSocketWithRoom:rid];
    }] resume];
}

- (NSString *)randomMsToken {
    static NSString *base = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_";
    NSMutableString *s = [NSMutableString stringWithCapacity:182];
    for (int i = 0; i < 182; i++) {
        int idx = arc4random_uniform((uint32_t)base.length);
        [s appendFormat:@"%C", [base characterAtIndex:(NSUInteger)idx]];
    }
    return s;
}

- (NSString *)md5Hex:(NSString *)s {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:32];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", digest[i]];
    return out;
}

- (void)openSocketWithRoom:(NSString *)rid {
    NSString *q = [NSString stringWithFormat:
        @"app_name=douyin_web&version_code=180800&webcast_sdk_version=1.0.14-beta.0"
        @"&update_version_code=1.0.14-beta.0&compress=gzip&device_platform=web&cookie_enabled=true"
        @"&screen_width=1536&screen_height=864&browser_language=zh-CN&browser_platform=Win32"
        @"&browser_name=Mozilla"
        @"&browser_version=5.0%%20(Windows%%20NT%%2010.0;%%20Win64;%%20x64)%%20AppleWebKit/537.36"
        @"%%20(KHTML,%%20like%%20Gecko)%%20Chrome/126.0.0.0%%20Safari/537.36"
        @"&browser_online=true&tz_name=Asia/Shanghai"
        @"&cursor=d-1_u-1_fh-7392091211001140287_t-1721106114633_r-1"
        @"&internal_ext=internal_src:dim|wss_push_room_id:%@|wss_push_did:7319483754668557238"
        @"|first_req_ms:1721106114541|fetch_time:1721106114633|seq:1|wss_info:0-1721106114633-0-0|"
        @"wrds_v:7392094459690748497"
        @"&host=https://live.douyin.com&aid=6383&live_id=1&did_rule=3&endpoint=live_pc&support_wrds=1"
        @"&user_unique_id=7319483754668557238&im_path=/webcast/im/fetch/&identity=audience"
        @"&need_persist_msg_count=15&insert_task_id=&live_reason=&room_id=%@&heartbeatDuration=0",
        rid, rid];
    NSString *md5Param = [NSString stringWithFormat:
        @"live_id=1,aid=6383,version_code=180800,webcast_sdk_version=1.0.14-beta.0,room_id=%@,"
        @"sub_room_id=,sub_channel_id=,did_rule=3,user_unique_id=7319483754668557238,"
        @"device_platform=web,device_type=,ac=,identity=audience", rid];
    NSString *sig = [self callSignForMD5:[self md5Hex:md5Param]];
    if (!sig.length) {
        danmu_log(@"danmu: signature failed");
        [self performSelector:@selector(retryLater) withObject:nil afterDelay:10];
        return;
    }
    NSString *wss = [@"wss://webcast100-ws-web-lq.douyin.com/webcast/im/push/v2/?" stringByAppendingString:q];
    wss = [wss stringByAppendingFormat:@"&signature=%@", sig];
    // NSURL refuses '|' (it sits in internal_ext); percent-encode it. Only the
    // pipe appears in the query -- everything else is RFC 3986 legal.
    wss = [wss stringByReplacingOccurrencesOfString:@"|" withString:@"%7C"];
    NSURL *wssURL = [NSURL URLWithString:wss];
    if (!wssURL) {
        danmu_log(@"danmu: bad ws URL (len=%lu)", (unsigned long)wss.length);
        [self performSelector:@selector(retryLater) withObject:nil afterDelay:10];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:wssURL];
    req.timeoutInterval = 30;
    [req setValue:kDanmuUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"ttwid=%@", self.ttwid ?: @""] forHTTPHeaderField:@"Cookie"];
    self.ws = [self.session webSocketTaskWithRequest:req];
    danmu_log(@"danmu: connecting ws (sig len=%lu)", (unsigned long)sig.length);
    [self.ws resume];
    [self wsReceiveLoop];
    [self startHeartbeat];
}

- (void)startHeartbeat {
    [self.heartbeat invalidate];
    __weak typeof(self) wself = self;
    self.heartbeat = [NSTimer scheduledTimerWithTimeInterval:10 repeats:YES block:^(NSTimer *t) {
        (void)t;
        VCamDanmuClient *s = wself; if (!s.ws) return;
        NSMutableData *d = [NSMutableData data];
        vcpb_put_str(d, 7, @"hb");
        [s.ws sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithData:d]
               completionHandler:^(NSError *e) { (void)e; }];
    }];
}

- (void)wsReceiveLoop {
    NSURLSessionWebSocketTask *ws = self.ws;
    if (!ws) return;
    __weak typeof(self) wself = self;
    [ws receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
        VCamDanmuClient *s = wself;
        if (!s) return;
        if (error) {
            danmu_log(@"danmu: ws error %@ (code=%ld)", error.localizedDescription, (long)error.code);
            [s scheduleReconnect];
            return;
        }
        NSData *data = message.data ?: [message.string dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length) { @try { [s handleFrame:data]; } @catch (...) {} }
        if (s.running && s.ws == ws) [s wsReceiveLoop];
    }];
}

- (void)scheduleReconnect {
    if (!self.running) return;
    [self.heartbeat invalidate]; self.heartbeat = nil;
    self.ws = nil;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectNow) object:nil];
    [self performSelector:@selector(reconnectNow) withObject:nil afterDelay:6.0];
}

- (void)reconnectNow {
    if (!self.running) return;
    danmu_log(@"danmu: reconnecting room=%@", self.room ?: @"?");
    [self startWithRoom:self.room];
}

- (void)handleFrame:(NSData *)frame {
    VCPB r = { frame.bytes, frame.length, 0 };
    uint32_t f, w; uint64_t v; const uint8_t *d = NULL; size_t dl = 0;
    uint64_t logID = 0;
    NSData *payload = nil;
    while (vcpb_next(&r, &f, &w, &v, &d, &dl)) {
        if (f == 2 && w == 0) logID = v;
        else if (f == 8 && w == 2 && dl) payload = [NSData dataWithBytes:d length:dl];
    }
    if (!payload.length) return;
    NSData *raw = danmu_gunzip(payload) ?: payload;

    VCPB rr = { raw.bytes, raw.length, 0 };
    NSMutableArray<NSData *> *msgs = [NSMutableArray array];
    NSString *internalExt = nil;
    BOOL needAck = NO;
    while (vcpb_next(&rr, &f, &w, &v, &d, &dl)) {
        if (f == 1 && w == 2) [msgs addObject:[NSData dataWithBytes:d length:dl]];
        else if (f == 5 && w == 2) internalExt = vcpb_str(d, dl);
        else if (f == 9 && w == 0) needAck = (v != 0);
    }
    if (needAck && internalExt.length) {
        NSMutableData *ack = [NSMutableData data];
        vcpb_put_uint(ack, 2, logID);
        vcpb_put_str(ack, 7, @"ack");
        vcpb_put_str(ack, 8, internalExt);
        [self.ws sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithData:ack]
           completionHandler:^(NSError *e) { (void)e; }];
    }
    for (NSData *m in msgs) {
        VCPB mr = { m.bytes, m.length, 0 };
        NSString *method = nil; NSData *mp = nil;
        while (vcpb_next(&mr, &f, &w, &v, &d, &dl)) {
            if (f == 1 && w == 2) method = vcpb_str(d, dl);
            else if (f == 2 && w == 2) mp = [NSData dataWithBytes:d length:dl];
        }
        if (method && mp.length && [method isEqualToString:@"WebcastChatMessage"]) {
            [self handleChatPayload:mp];
        }
    }
}

- (void)handleChatPayload:(NSData *)payload {
    VCPB r = { payload.bytes, payload.length, 0 };
    uint32_t f, w; uint64_t v; const uint8_t *d = NULL; size_t dl = 0;
    NSString *content = nil, *nick = nil;
    while (vcpb_next(&r, &f, &w, &v, &d, &dl)) {
        if (f == 3 && w == 2) content = vcpb_str(d, dl);
        else if (f == 2 && w == 2) {
            VCPB ur = { d, dl, 0 };
            while (vcpb_next(&ur, &f, &w, &v, &d, &dl)) {
                if (f == 3 && w == 2) nick = vcpb_str(d, dl);
            }
        }
    }
    if (content.length) {
        BOOL question = danmu_looks_like_question(content);
        NSString *customP = [[VCamConfig shared] stringForKey:@"danmuShopPrompt"];
        NSString *ruleReply = customP.length ? nil : danmu_reply_for(content);
        danmu_log(@"comment [%@] %@ (q=%d rule=%@)", nick ?: @"?", content, question, ruleReply ?: @"-");
        if (question) {
            [self askLLMForComment:content fallback:ruleReply];
        } else if (ruleReply.length) {
            [self postSuggestion:ruleReply];
        }
    }
}

- (void)postSuggestion:(NSString *)reply {
    if (!reply.length) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSNumber *prev = self.lastReplyAt[reply];
    if (prev && now - prev.doubleValue < 25.0) return;
    self.lastReplyAt[reply] = @(now);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:VCamDanmuSuggestionNotification
                          object:nil
                        userInfo:@{ @"text": reply }];
    });
}

- (BOOL)llmReplyIsSafe:(NSString *)s {
    if (s.length == 0 || s.length > 24) return NO;
    // 允许「4号」「5号」这种序号，但价格样式（数字+元/块/折/毛、¥）直接拒掉。
    if ([s containsString:@"元"] || [s containsString:@"¥"] || [s containsString:@"￥"]) return NO;
    static NSRegularExpression *priceRE = nil;
    if (!priceRE) {
        priceRE = [NSRegularExpression regularExpressionWithPattern:@"[0-9一二三四五六七八九十百千]+\\s*(块|毛|折|元)" options:0 error:nil];
    }
    if ([priceRE firstMatchInString:s options:0 range:NSMakeRange(0, s.length)]) return NO;
    return YES;
}

- (void)askLLMForComment:(NSString *)comment fallback:(NSString *)fallback {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - self.lastLLMAt < 3.0) return;
    self.lastLLMAt = now;
    NSString *key = [[VCamConfig shared] stringForKey:@"danmuLLMKey"];
    if (!key.length) key = kDefaultDanmuLLMKey;
    NSString *model = [[VCamConfig shared] stringForKey:@"danmuLLMModel"];
    if (!model.length) model = @"deepseek-chat";
    NSDictionary *body = @{
        @"model": model,
        @"temperature": @0.2,
        @"max_tokens": @60,
        @"messages": @[
            @{ @"role": @"system", @"content": danmu_system_prompt() },
            @{ @"role": @"user", @"content": comment },
        ],
    };
    NSData *jd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!jd) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.deepseek.com/chat/completions"]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 12;
    [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = jd;
    __weak typeof(self) wself = self;
    [[self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp;
        NSString *out = nil;
        if (data.length) {
            id j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([j isKindOfClass:NSDictionary.class]) {
                NSArray *ch = ((NSDictionary *)j)[@"choices"];
                if ([ch isKindOfClass:NSArray.class] && ch.count) {
                    NSDictionary *m = ch[0][@"message"];
                    if ([m isKindOfClass:NSDictionary.class]) out = m[@"content"];
                }
            }
        }
        out = [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        VCamDanmuClient *s = wself;
        danmu_log(@"llm -> %@ (err=%@)", out ?: @"nil", err.localizedDescription ?: @"-");
        if (!s) return;
        if (out.length && [s llmReplyIsSafe:out]) [s postSuggestion:out];
        else if (fallback.length) [s postSuggestion:fallback];
    }] resume];
}

@end
