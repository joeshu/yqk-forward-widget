#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface HostToastHUD : UIView

+ (void)showText:(NSString *)text inView:(nullable UIView *)container;
+ (void)showText:(NSString *)text icon:(nullable NSString *)symbolName tint:(nullable UIColor *)tint inView:(nullable UIView *)container;
+ (void)showLoadingText:(NSString *)text inView:(nullable UIView *)container;
+ (void)dismissInView:(nullable UIView *)container;

@end

NS_ASSUME_NONNULL_END
