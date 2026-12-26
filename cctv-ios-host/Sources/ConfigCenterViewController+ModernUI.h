#import "ConfigCenterViewController.h"

NS_ASSUME_NONNULL_BEGIN

@interface ConfigCenterViewController (ModernUI)

- (void)installModernResourceHeaderAccessoriesInDashboard:(UIView *)dashboardCard
                                             actionsStack:(UIStackView *)actionsStack
                                            kindScrollView:(UIScrollView *)kindScroll;
- (void)syncModernResourceProbeProgressCompleted:(NSUInteger)completed
                                           total:(NSUInteger)total
                                         running:(BOOL)running
                                     failedCount:(NSUInteger)failedCount
                                  attentionCount:(NSUInteger)attentionCount;
- (void)syncModernResourceActiveFilterChipsWithFailuresOnly:(BOOL)failuresOnly
                                                   sortMode:(NSString *)sortMode
                                               selectedKind:(NSString *)selectedKind
                                                onClearChip:(void (^)(NSString *chipKey))onClearChip;
- (void)reloadModernResourceThemeAppearance;
- (nullable UIScrollView *)modernActiveChipScroll;

@end

NS_ASSUME_NONNULL_END
