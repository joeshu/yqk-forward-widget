#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 横向可滚动的液态玻璃频道分组胶囊栏 + 活跃筛选条件条。
/// 替代拥挤的定长分段控件，支持动态展示订阅源自带分组及每组频道计数，
/// 并在存在筛选/排序/搜索条件时展示可一键清除的活跃筛选标签。
@interface HostChannelGroupPillBar : UIView

@property (nonatomic, copy, nullable) void (^onSelectGroup)(NSString *groupTitle, NSInteger index);
@property (nonatomic, copy, nullable) dispatch_block_t onOpenAllGroups;
@property (nonatomic, copy, nullable) void (^onClearFilterTag)(NSString *filterKey);

/// 更新分组标题、每组数量字典（可选）及当前选中分组标题。
- (void)updateGroups:(NSArray<NSString *> *)groups
              counts:(nullable NSDictionary<NSString *, NSNumber *> *)counts
       selectedTitle:(NSString *)selectedTitle;

/// 更新活跃筛选标签数组：每项为 @{@"key": ..., @"title": ...}。
- (void)updateActiveFilters:(NSArray<NSDictionary<NSString *, NSString *> *> *)filters;

/// 当前推荐高度（无活跃筛选条约 40pt，有筛选条约 72pt）。
- (CGFloat)preferredHeightForWidth:(CGFloat)width;

- (void)reloadThemeAppearance;

@end

NS_ASSUME_NONNULL_END
