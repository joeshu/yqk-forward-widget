#import <UIKit/UIKit.h>

// Keep the existing stack's five equal hit targets. The backdrop is not an
// arranged subview, so it follows safe-area changes without taking a slot.
static inline void CCTVStyleLiveToolbar(UIStackView *bar) {
    if (!bar || !bar.arrangedSubviews.count) return;
    const NSInteger backdropTag = 73821;
    UIVisualEffectView *backdrop = (UIVisualEffectView *)[bar viewWithTag:backdropTag];
    if (!backdrop) {
        backdrop = [[UIVisualEffectView alloc] initWithEffect:nil];
        backdrop.tag = backdropTag;
        backdrop.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1];
        backdrop.frame = bar.bounds;
        backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        backdrop.userInteractionEnabled = NO;
        backdrop.layer.cornerRadius = 22;
        backdrop.layer.cornerCurve = kCACornerCurveContinuous;
        backdrop.clipsToBounds = YES;
        backdrop.layer.borderWidth = 0.5;
        backdrop.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
        [bar insertSubview:backdrop atIndex:0];
        bar.spacing = 0;
        for (UIView *item in bar.arrangedSubviews) {
            item.backgroundColor = UIColor.clearColor;
            item.layer.borderWidth = 0;
        }
    }
    BOOL opaque = UIAccessibilityIsReduceTransparencyEnabled();
    if (opaque && (backdrop.effect || !backdrop.backgroundColor)) {
        backdrop.effect = nil;
        backdrop.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1];
    } else if (!opaque && !backdrop.effect) {
        backdrop.backgroundColor = UIColor.clearColor;
        backdrop.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark];
    }
}
