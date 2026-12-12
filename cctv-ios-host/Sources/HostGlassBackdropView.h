#import <UIKit/UIKit.h>

@interface HostGlassBackdropView : UIView
- (void)refreshAppearance;
@end

@interface HostCinemaBackdropView : HostGlassBackdropView
@end

// Only hero and detail artwork participate in page color sampling.
@interface HostCinemaArtworkView : UIImageView
@property(nonatomic,weak) HostGlassBackdropView *cinemaBackdrop;
@end
