#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Liquid Glass Nerd Stats HUD（实时内核/分辨率/编解码/硬软解/FPS/丢帧/码率波形/缓冲/HDR/A-V 同步）。
@interface HostPlayerStatsHUDView : UIView

@property (nonatomic, assign) BOOL compactMode;
@property (nonatomic, copy, nullable) void (^onExportDiagnostics)(NSDictionary<NSString *, id> *latestSnapshot);
@property (nonatomic, copy, nullable) void (^onDismiss)(void);

- (void)updateWithSnapshot:(NSDictionary<NSString *, id> *)snapshot;
- (void)resetSparkline;
- (void)reloadThemeAppearance;

@end

NS_ASSUME_NONNULL_END
