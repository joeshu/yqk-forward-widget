#import "HostTabBarController.h"
#import "HostTheme.h"

@interface HostTabBarController ()
@property(nonatomic, weak) UIView *selectionTrail;
@end

@implementation HostTabBarController

- (void)loadView {
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.spacing = 1.0;
    stack.backgroundColor = UIColor.clearColor;
    HostApplyContinuousCorners(stack, kHostRadiusTabBar);
    stack.clipsToBounds = YES;
    self.view = stack;
}

- (UIStackView *)stackView {
    return (UIStackView *)self.view;
}

- (void)addTabButton:(UIButton *)button {
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.7;
    HostInstallPressFeedback(button);
    HostApplyContinuousCorners(button, kHostRadiusTabBar - 4.0);
    [button addTarget:self action:@selector(selectTab:) forControlEvents:UIControlEventTouchUpInside];
    [self.stackView addArrangedSubview:button];
}

- (void)selectTab:(UIButton *)button {
    [self.selectionTrail removeFromSuperview];
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        for (UIView *item in self.stackView.arrangedSubviews) {
            if (item == button || !(item.accessibilityTraits & UIAccessibilityTraitSelected)) continue;
            CGRect start = CGRectInset(item.frame, 1, 3);
            CGRect end = CGRectInset(button.frame, 1, 3);
            UIView *trail = [[UIView alloc] initWithFrame:start];
            trail.userInteractionEnabled = NO;
            trail.backgroundColor = HostSelectedSurface();
            HostApplyContinuousCorners(trail, CGRectGetHeight(start) / 2);
            [self.stackView insertSubview:trail atIndex:0];
            self.selectionTrail = trail;
            [UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
                trail.frame = end;
                trail.alpha = 0;
            } completion:^(BOOL finished) {
                [trail removeFromSuperview];
            }];
            break;
        }
    }
    HostHapticSelection();
    HostAnimateTabSelection(button);
    if (self.onSelect) {
        self.onSelect(button);
    }
}

- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    self.view.tintColor = HostAccent();
    HostRefreshAppearanceLayers(self.view);
}

@end
