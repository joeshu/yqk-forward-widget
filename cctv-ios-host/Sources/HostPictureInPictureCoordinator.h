#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import "CCTVPlaybackEngineProtocol.h"

NS_ASSUME_NONNULL_BEGIN

/// 外部播放引擎（MPV）画中画开始通知（object 为引擎适配器实例），供宿主 VC 同步 PiP 状态与控件。
FOUNDATION_EXPORT NSNotificationName const HostEnginePictureInPictureDidStartNotification;
/// F2：外部播放引擎（MPV）画中画停止通知（object 为引擎适配器实例），供宿主 VC 执行挂起清理。
FOUNDATION_EXPORT NSNotificationName const HostEnginePictureInPictureDidStopNotification;

/// 统一画中画（PiP）与锁屏封面（Now Playing Artwork）协调器。
/// 集中承载点播/直播/短剧的 PiP 触发、自动 PiP 偏好、Cicada→AVPlayer 切引擎兜底判定
/// 以及复用 HostImageLoader 缓存的异步封面回填，避免膨胀超大视图控制器。
@interface HostPictureInPictureCoordinator : NSObject

/// 后台音频播放偏好（键：allowBackgroundAudio，默认 YES）。
+ (BOOL)allowBackgroundAudioEnabled;

/// 退回主屏幕自动画中画偏好（键：autoPiP，默认 NO）。
+ (BOOL)autoPictureInPictureEnabled;

/// 画中画省电优先：对兼容 AVPlayer 的点播流，允许从 MPV 切系统硬件画中画（键：cctv.preferLowPowerAVPlayerPiP.v1，默认 NO）。
+ (BOOL)preferLowPowerAVPlayerPiPEnabled;

/// 将 autoPiP 偏好同步到 AVPlayerViewController。
+ (void)configureAutoPictureInPictureForPlayerController:(nullable AVPlayerViewController *)playerController;
/// F6g：同步 autoPiP 最新设置到 playerController 与辅助 AVPictureInPictureController。
+ (void)syncAutoPictureInPictureForOwner:(id)owner playerController:(nullable AVPlayerViewController *)playerController;

/// 记录 AVPlayerViewController 原生 PiP 活跃状态。
+ (void)setPlayerControllerPiPActive:(BOOL)active forOwner:(id)owner;

/// 判断当前点播会话是否处于 PiP 活跃态。
+ (BOOL)isPictureInPictureActiveForOwner:(id)owner
                        playerController:(nullable AVPlayerViewController *)playerController
                                  engine:(nullable id<CCTVPlaybackEngine>)engine;

/// 判断当前点播会话是否可启动 PiP（AVPlayer / MPV / 可回退 AVPlayer 的 Cicada）。
+ (BOOL)canStartPictureInPictureForPlayerController:(nullable AVPlayerViewController *)playerController
                                             engine:(nullable id<CCTVPlaybackEngine>)engine
                                      currentResult:(nullable NSDictionary *)result;

/// 点播显式触发/退出 PiP（A1 / A4 / A5）：
/// - 若已处于 PiP，则停止 PiP；
/// - 若为 MPV 且支持 T24 帧供给，调用引擎 startPictureInPicture；
/// - 若为 Cicada，检测同线路是否兼容 AVPlayer：兼容则调用 onCicadaFallbackToAVPlayer，
///   不兼容则回调 onUnsupported(@"该线路不支持画中画")；
/// - 若为 AVPlayer，通过 AVPlayerLayer 绑定 AVPictureInPictureController 启动 PiP。
+ (BOOL)togglePictureInPictureForOwner:(id)owner
                      playerController:(nullable AVPlayerViewController *)playerController
                         avPlayerLayer:(nullable AVPlayerLayer *)playerLayer
                                engine:(nullable id<CCTVPlaybackEngine>)engine
                         currentResult:(nullable NSDictionary *)result
                         delegateOwner:(nullable id<AVPictureInPictureControllerDelegate>)delegateOwner
             onCicadaFallbackToAVPlayer:(nullable dispatch_block_t)onCicadaFallback
                  onUnsupportedMessage:(nullable void (^)(NSString *message))onUnsupported;

/// 停止指定 owner 通过本协调器创建的自定义 AVPictureInPictureController（若有）。
+ (void)stopAuxiliaryPictureInPictureForOwner:(id)owner;

/// 标记/消费 Cicada→AVPlayer 切引擎后的自动启动 PiP 令牌（无须在宿主新增属性）。
+ (void)markPendingPiPAfterSwitchForOwner:(id)owner;
+ (BOOL)consumePendingPiPAfterSwitchForOwner:(id)owner;
+ (void)clearPendingPiPAfterSwitchForOwner:(id)owner;

/// 判断点播解析结果是否兼容 AVPlayer（供 A4 Cicada PiP 切换判定复用）。
+ (BOOL)resultSupportsAVPlayerForPiP:(nullable NSDictionary *)result;

/// 从点播/短剧 context 中提取封面图 URL（detail.pic / detail.poster / item.pic / item.poster）。
+ (nullable NSString *)posterURLFromContext:(nullable NSDictionary *)context;

/// 立即写入 Now Playing 信息，并复用 HostImageLoader 缓存异步回填 MPMediaItemPropertyArtwork（B4）。
/// 绝不阻塞主线程，且不新建独立下载器。
+ (void)applyNowPlayingInfo:(NSDictionary<NSString *, id> *)baseInfo
                 artworkURL:(nullable NSString *)artworkURL;

/// 在画中画期间由协调器单槽位强持有活跃播放器宿主，避免页面退栈立即 dealloc 掐断 PiP；
/// 新宿主接管时会先调用旧宿主的 teardown 回调以防泄漏或残留 retain cycle。
+ (void)retainActivePiPOwner:(id)owner teardownPrevious:(nullable dispatch_block_t)teardown;
+ (void)releaseActivePiPOwner:(nullable id)owner;

@end

NS_ASSUME_NONNULL_END
