#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface HostSubtitleCue : NSObject
@property (nonatomic, assign) NSTimeInterval startTime;
@property (nonatomic, assign) NSTimeInterval endTime;
@property (nonatomic, assign) NSTimeInterval maxEndPrefix;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy, nullable) NSAttributedString *attributedText;
@end

/// 自动探测编码并解码字幕数据（UTF-8/16 BOM、UTF-8、GB18030、Big5、Shift-JIS、Latin-1）。
FOUNDATION_EXPORT NSString * _Nullable HostSubtitleDecodeData(NSData *data);

/// 轻量原生外挂字幕渲染层（支持 SRT / WebVTT / ASS-SSA、双字幕、富文本、O(log N+k) 查询）。
@interface HostSubtitleOverlayView : UIView

/// 字号缩放倍率（0.8 ~ 1.6，默认 1.0）。
@property (nonatomic, assign) CGFloat fontScale;
/// 字幕时间轴偏移（秒，支持 ±0.5s 微调，正值延后，负值提前）。
@property (nonatomic, assign) NSTimeInterval timeOffset;
/// 是否启用显示（默认 YES）。
@property (nonatomic, assign) BOOL subtitlesEnabled;
/// 样式定制：文字颜色、底色不透明度（0.0 ~ 0.95）、底部间距（pt）。
@property (nonatomic, strong) UIColor *textColor;
@property (nonatomic, assign) CGFloat backgroundOpacity;
@property (nonatomic, assign) CGFloat bottomMargin;
/// 已解析的主字幕条目数。
@property (nonatomic, readonly) NSUInteger cueCount;
/// 已解析的副字幕条目数。
@property (nonatomic, readonly) NSUInteger secondaryCueCount;

/// 同步解析 SRT / WebVTT / ASS 文本并按时间排序（含 maxEndPrefix 索引）。
+ (NSArray<HostSubtitleCue *> *)parseSubtitleText:(NSString *)rawText;

/// 异步拉取远端或本地主字幕文件并解析挂载（流式 2 MiB 上限）。
- (void)loadSubtitleURL:(NSURL *)url
                headers:(nullable NSDictionary<NSString *, NSString *> *)headers
             completion:(nullable void (^)(BOOL loaded, NSUInteger cueCount))completion;

/// 异步拉取远端或本地副字幕文件并解析挂载（双字幕）。
- (void)loadSecondarySubtitleURL:(NSURL *)url
                         headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                      completion:(nullable void (^)(BOOL loaded, NSUInteger cueCount))completion;

/// 直接加载主字幕文本。
- (void)loadSubtitleText:(NSString *)rawText;

/// 清空当前主/副字幕。
- (void)clearSubtitles;
- (void)clearSecondarySubtitles;

/// 按当前播放进度（秒）O(log N + k) 刷新主/副字幕文本。
- (void)updateForPlaybackTime:(NSTimeInterval)playbackTime;

@end

NS_ASSUME_NONNULL_END
