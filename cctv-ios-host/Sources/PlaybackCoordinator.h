#import <Foundation/Foundation.h>
#import <MediaPlayer/MediaPlayer.h>
NS_ASSUME_NONNULL_BEGIN
/// Main-thread session contract. A session is never retained by the coordinator.
@protocol PlaybackSession <NSObject>
- (BOOL)sessionHasContent;
- (BOOL)sessionIsPlaying;
- (void)sessionPlay;
- (void)sessionPause;
- (BOOL)sessionStep:(NSInteger)direction;
@optional
- (BOOL)sessionWantsPlayback;
- (void)sessionMediaServicesReset;
/// B5：当前会话是否支持锁屏/耳机 ±10s 快进/快退（仅点播开启，直播/短剧默认关闭）。
- (BOOL)sessionSupportsSkipInterval;
/// B5：按秒数偏移跳转（正数快进，负数快退），返回是否接受。
- (BOOL)sessionSkipByInterval:(NSTimeInterval)delta;
/// 锁屏进度拖动：跳转至绝对秒数。
- (BOOL)sessionSeekToTime:(NSTimeInterval)time;
/// 锁屏倍速切换。
- (BOOL)sessionSetRate:(float)rate;
@end
@interface PlaybackCoordinator : NSObject
@property(nonatomic,weak,readonly,nullable) id<PlaybackSession> currentSession;
+ (instancetype)shared;
- (void)acquireSession:(id<PlaybackSession>)session;
- (void)releaseSession:(id<PlaybackSession>)session;
- (void)refreshRemoteCommandAvailability;
- (MPRemoteCommandHandlerStatus)play;
- (MPRemoteCommandHandlerStatus)pause;
- (MPRemoteCommandHandlerStatus)togglePlayPause;
- (MPRemoteCommandHandlerStatus)step:(NSInteger)direction;
- (MPRemoteCommandHandlerStatus)skipByInterval:(NSTimeInterval)delta;
- (MPRemoteCommandHandlerStatus)seekToTime:(NSTimeInterval)time;
- (MPRemoteCommandHandlerStatus)setRate:(float)rate;
@end
NS_ASSUME_NONNULL_END
