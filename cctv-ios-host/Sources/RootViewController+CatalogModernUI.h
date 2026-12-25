#import "RootViewController.h"

@class HostChannelGroupPillBar;
@class HostInlineChannelSearchBar;
@class HostLiveMiniPlayerBar;

NS_ASSUME_NONNULL_BEGIN

@interface RootViewController (CatalogModernUI)

- (void)installModernCatalogUI;
- (void)layoutModernCatalogChromeWithTop:(CGFloat)top
                                   width:(CGFloat)w
                                  height:(CGFloat)height
                                    safe:(UIEdgeInsets)safe
                                    tabY:(CGFloat)tabY
                                 catalog:(BOOL)catalog
                            expandedLive:(BOOL)expandedLive
                                contentY:(CGFloat *)ioContentY;
- (void)bringModernCatalogChromeToFront;
- (void)syncModernCatalogPillBarAndMiniPlayer;
- (void)reloadModernCatalogThemeAppearance;

- (void)presentInlineChannelSearch;
- (void)dismissInlineChannelSearch;

- (void)setCatalogGridColumns:(NSInteger)columns;
- (void)togglePinnedForChannelID:(NSString *)channelID;
- (BOOL)isHideUnreachableChannelsEnabled;
- (void)setHideUnreachableChannelsEnabled:(BOOL)enabled;
- (nullable NSString *)selectedDynamicGroupTitle;
- (void)clearSelectedDynamicGroupTitle;

- (void)startBatchSpeedTestForCurrentGroup;
- (void)cancelBatchSpeedTest;

- (UIMenu *)buildModernCatalogMenu;
- (void)captureLivePlaybackScreenshot;

@end

NS_ASSUME_NONNULL_END
