#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 顶部内嵌液态玻璃实时搜索栏（120ms 防抖 + 最近搜索词胶囊 + 一键清空/收起）。
/// 替代旧版 UIAlertController 弹窗搜索，不占用 UINavigationBar。
@interface HostInlineChannelSearchBar : UIView

@property (nonatomic, copy, nullable) void (^onQueryChanged)(NSString *query);
@property (nonatomic, copy, nullable) dispatch_block_t onDismissRequested;
@property (nonatomic, copy, readonly) NSString *currentQuery;

- (void)setQueryText:(NSString *)query;
- (void)setPlaceholderText:(NSString *)placeholder;
- (void)focusInput;
- (void)dismissKeyboard;
- (CGFloat)preferredHeight;
- (void)reloadThemeAppearance;

@end

NS_ASSUME_NONNULL_END
