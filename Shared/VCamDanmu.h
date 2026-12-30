// VCamDanmu.h -- in-process (SpringBoard) Douyin live danmaku client.
//
// Talks to the public webcast websocket the same way the PC-side
// DouyinLiveWebFetcher does: ttwid cookie -> room_id -> sign.js/a_bogus.js in
// JavaScriptCore -> NSURLSessionWebSocketTask -> minimal protobuf decode of
// ChatMessage. It never touches the Douyin app process.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Posted on the main thread when a comment matched a rule.
/// userInfo[@"text"] = 建议回复, userInfo[@"comment"] = 原评论.
extern NSString *const VCamDanmuSuggestionNotification;

@interface VCamDanmuClient : NSObject

+ (instancetype)shared;

/// room may be a room_id (long digits) or a web_rid (short).
- (void)startWithRoom:(nullable NSString *)room;
- (void)stop;

@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly, nullable) NSString *room;

@end

NS_ASSUME_NONNULL_END
