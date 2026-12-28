#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 统一 AVAudioSession 协调器：收拢全 App 播放音频会话配置、激活与释放，
/// 避免直播/点播/短剧/PiP/MPV 各自散落调用且忽略 NSError。
@interface HostAudioSessionCoordinator : NSObject

@property (nonatomic, copy, readonly, nullable) NSString *activeOwner;

+ (instancetype)shared;

/// 配置并激活电影播放音频会话（支持后台音频开关），失败时记录诊断日志并返回 NO。
- (BOOL)activatePlaybackSessionForOwner:(NSString *)owner
                   allowBackgroundAudio:(BOOL)allowBackgroundAudio
                                  error:(NSError * _Nullable * _Nullable)error;

/// 使用默认后台播放策略（allowBackgroundAudio = YES）配置并激活播放音频会话。
- (BOOL)activateMoviePlaybackSessionForOwner:(NSString *)owner
                                       error:(NSError * _Nullable * _Nullable)error;

/// 仅当 owner 为当前持有者（或无其他活跃持有者）时释放音频会话激活状态。
- (BOOL)deactivateSessionForOwner:(NSString *)owner
                            error:(NSError * _Nullable * _Nullable)error;

/// 当前音频路由是否包含 AirPlay 输出。
- (BOOL)isAirPlayRouteActive;
/// 当前 AirPlay 输出设备名称（未连接时返回 nil）。
- (nullable NSString *)activeAirPlayDeviceName;

@end

NS_ASSUME_NONNULL_END
