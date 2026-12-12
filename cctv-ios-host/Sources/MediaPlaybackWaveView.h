#import <UIKit/UIKit.h>

@interface MediaPlaybackWaveView : UIImageView
+ (instancetype)attachToTitle:(UILabel *)title;
- (void)pulse;
@end
