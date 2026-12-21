#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, HostSkeletonStyle) {
    HostSkeletonStylePosterGrid = 0,
    HostSkeletonStyleListRows = 1,
};

@interface HostSkeletonView : UIView

@property (nonatomic, readonly) HostSkeletonStyle style;
- (instancetype)initWithStyle:(HostSkeletonStyle)style;
- (void)startAnimating;
- (void)stopAnimating;
- (void)reloadThemeAppearance;

@end

NS_ASSUME_NONNULL_END
