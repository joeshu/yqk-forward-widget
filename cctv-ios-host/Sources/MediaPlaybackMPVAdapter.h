// MediaPlaybackMPVAdapter.h
//
// 全能解码内核适配器（方案 A）：基于符号隔离的 CCTVMPVCore.framework
// （MPVKit：mpv v0.41 + FFmpeg 8.x + VideoToolbox 硬解 + libass 字幕 +
// libplacebo/MoltenVK Metal 渲染 + avfoundation 音频输出）。
//
// 关键约束：
//   1) 本文件不 import、不静态链接任何 libmpv / FFmpeg 符号；运行时通过
//      dlopen(..., RTLD_NOW | RTLD_LOCAL) + dlsym 按需加载，彻底隔离 C 符号，
//      与 CNPlayerSDK（内置旧版 IJK FFmpeg）、alivcffmpeg、Python OpenSSL 零冲突。
//   2) ui-smoke / jar-smoke / 无 MPV 构建中 +isAvailable 返回 NO，绝不崩溃。
//   3) 复用 MediaPlaybackCicadaAdapterDelegate 协议与控制接口，可与
//      MediaPlaybackCicadaAdapter 无缝互换，同时额外提供外挂字幕（libass）能力。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "MediaPlaybackCicadaAdapter.h"
#import "CCTVPlaybackEngineProtocol.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const MediaPlaybackMPVAdapterErrorDomain;

@interface MediaPlaybackMPVAdapter : NSObject <CCTVPlaybackEngine>
+ (void)prewarmSymbolsAsync;
- (void)syncRenderSurfaceGeometry;
- (NSDictionary *)diagnosticVideoGeometrySnapshot;
- (NSDictionary *)diagnosticLoadTimingSnapshot;

/// 运行时检测 CCTVMPVCore.framework 是否存在并成功通过 RTLD_LOCAL 加载。
+ (BOOL)isAvailable;
+ (nullable NSString *)unavailableReason;

/// 供设置页与播放信息面板展示的内核名称。
+ (NSString *)engineDisplayName;

- (instancetype)initWithURL:(NSURL *)url
                    headers:(nullable NSDictionary<NSString *, NSString *> *)headers
             networkTimeout:(NSTimeInterval)timeoutSeconds NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, weak, nullable) id<MediaPlaybackCicadaAdapterDelegate> delegate;
@property (nonatomic, readonly) UIView *playerView;
@property (nonatomic, readonly) MediaPlaybackCicadaAdapterState state;
@property (nonatomic, readonly) NSTimeInterval currentPosition;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, readonly) NSTimeInterval bufferedPosition;
@property (nonatomic, readonly) BOOL loading;
@property (nonatomic, readonly) BOOL hasVideoTrack;
@property (nonatomic, readonly) NSInteger lastErrorCode;
@property (nonatomic, readonly) NSTimeInterval firstFrameTimeout;
@property (nonatomic) float rate;
/// 显式直播提示：点播为 NO（默认），直播为 YES。
@property (nonatomic) BOOL liveStreamHint;
@property (nonatomic) BOOL hlsHint;
@property (nonatomic) NSUInteger transportRetry; // Set before prepare, scoped to the selected live source.
/// Called on main once per load when a playing VOD has received no media.
@property (nonatomic, copy, nullable) void (^onSlowStartup)(void);

- (void)prepare;
- (void)prepareWithHardwareDecoder:(BOOL)enableHardwareDecoder;
- (void)start;
- (void)pause;
- (void)stop;
- (void)destroy;
- (void)seekToTime:(NSTimeInterval)time completion:(nullable void (^)(BOOL finished))completion;
- (void)setRate:(float)rate;
- (void)setMuted:(BOOL)muted;
- (NSArray<NSDictionary *> *)availableTracks;
- (BOOL)canSelectTracks;
- (BOOL)selectTrackWithIndex:(NSInteger)index;
- (void)applyVideoGravity:(NSString *)gravity;

/// 挂载外挂字幕（.ass / .ssa / .srt / .vtt），由 libass 原生渲染。
- (BOOL)addExternalSubtitleURL:(NSURL *)subtitleURL;
/// F6: MPV 外挂/内置字幕字号缩放（sub-scale）与时间轴偏移（sub-delay，秒）。
@property (nonatomic, readonly) double subtitleScale;
@property (nonatomic, readonly) double subtitleDelay;
- (void)setSubtitleScale:(double)scale;
- (void)setSubtitleDelay:(double)delay;
/// F8: 只读播放统计快照（分辨率/FPS/码率/硬软解/丢帧/缓冲秒数），不新增 mpv 观测。
- (NSDictionary<NSString *, id> *)playbackStatsSnapshot;

/// 基于 AVSampleBufferDisplayLayer + AVPictureInPictureController 的全格式画中画桥接。
- (BOOL)isPictureInPictureSupported;
- (BOOL)isPictureInPictureActive;
- (void)startPictureInPicture;
- (void)stopPictureInPicture;

/// Wave 1: 高级音画控制、章节、A-B 复读、双字幕、截图、录制与码率上限。
@property (nonatomic, readonly) double audioDelay;
@property (nonatomic, readonly) double volumeGain;
@property (nonatomic, readonly) BOOL audioNormalizeEnabled;
@property (nonatomic, copy, readonly) NSString *audioChannelsMode;
@property (nonatomic, readonly) BOOL pitchCorrectionEnabled;
@property (nonatomic, readonly) double videoZoom;
@property (nonatomic, readonly) NSInteger videoRotate;
@property (nonatomic, readonly) BOOL mirrorHorizontal;
@property (nonatomic, readonly) BOOL mirrorVertical;
@property (nonatomic, copy, readonly) NSString *deinterlaceMode;
@property (nonatomic, readonly) BOOL debandEnabled;
@property (nonatomic, copy, readonly) NSString *videoAspectOverride;
@property (nonatomic, readonly) double abLoopA;
@property (nonatomic, readonly) double abLoopB;
@property (nonatomic, readonly) BOOL isRecording;

- (void)setAudioDelay:(double)delay;
- (void)setVolumeGain:(double)gain;
- (void)setAudioNormalizeEnabled:(BOOL)enabled;
- (void)setAudioChannelsMode:(NSString *)mode;
- (void)setPitchCorrectionEnabled:(BOOL)enabled;
- (void)setVideoAspectOverride:(nullable NSString *)aspect;
- (void)setVideoZoom:(double)zoom;
- (void)setVideoRotate:(NSInteger)degrees;
- (void)setMirrorHorizontal:(BOOL)mirrorH vertical:(BOOL)mirrorV;
- (void)setDeinterlaceMode:(NSString *)mode;
- (void)setVideoEqualizerBrightness:(double)brightness contrast:(double)contrast saturation:(double)saturation gamma:(double)gamma;
- (void)setDebandEnabled:(BOOL)enabled;
- (NSArray<NSDictionary *> *)availableChapters;
- (void)selectChapterAtIndex:(NSInteger)index;
- (void)setABLoopA:(NSTimeInterval)seconds;
- (void)setABLoopB:(NSTimeInterval)seconds;
- (void)clearABLoop;
- (BOOL)selectSecondarySubtitleTrackWithIndex:(NSInteger)index;
- (void)seekToTime:(NSTimeInterval)time exact:(BOOL)exact completion:(nullable void (^)(BOOL finished))completion;
- (void)captureScreenshotWithCompletion:(void (^)(UIImage * _Nullable image, NSError * _Nullable error))completion;
- (void)setPreferredPeakBitrate:(double)bitsPerSecond;
- (BOOL)startRecordingToPath:(NSString *)path;
- (void)stopRecording;

@end

NS_ASSUME_NONNULL_END
