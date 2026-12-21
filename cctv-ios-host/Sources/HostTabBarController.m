#import "HostTabBarController.h"
#import "HostTheme.h"

@interface HostTabBarController ()
@property(nonatomic, strong) UIView *activePillView;
@property(nonatomic, weak) UIButton *selectedButton;
- (void)positionActivePillAnimated:(BOOL)animated;
- (void)selectTab:(UIButton *)button;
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

    UIView *pill = [UIView new];
    pill.userInteractionEnabled = NO;
    pill.backgroundColor = HostSelectedSurface();
    pill.alpha = 0.0;
    pill.accessibilityIdentifier = @"host.tabbar.activePill";
    HostApplyContinuousCorners(pill, kHostRadiusTabBar - 4.0);
    [stack insertSubview:pill atIndex:0];
    self.activePillView = pill;
}

- (UIStackView *)stackView {
    return (UIStackView *)self.view;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self positionActivePillAnimated:NO];
}

- (void)positionActivePillAnimated:(BOOL)animated {
    UIButton *target = self.selectedButton;
    if (!target) {
        for (UIView *item in self.stackView.arrangedSubviews) {
            if ([item isKindOfClass:UIButton.class] && (item.accessibilityTraits & UIAccessibilityTraitSelected)) {
                target = (UIButton *)item;
                self.selectedButton = target;
                break;
            }
        }
    }
    if (!target || CGRectIsEmpty(target.frame)) return;
    CGRect pillFrame = CGRectInset(target.frame, 2.0, 3.0);
    CGFloat radius = CGRectGetHeight(pillFrame) / 2.0;
    [self.stackView sendSubviewToBack:self.activePillView];
    dispatch_block_t apply = ^{
        self.activePillView.frame = pillFrame;
        self.activePillView.alpha = 1.0;
        HostApplyContinuousCorners(self.activePillView, radius);
    };
    if (animated) {
        HostAnimateSpring(0.32, 0.78, 0.25, apply, nil);
    } else {
        apply();
    }
}

- (void)addTabButton:(UIButton *)button {
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.7;
    button.titleLabel.adjustsFontForContentSizeCategory = YES;
    HostInstallPressFeedback(button);
    HostApplyContinuousCorners(button, kHostRadiusTabBar - 4.0);
    [button addTarget:self action:@selector(selectTab:) forControlEvents:UIControlEventTouchUpInside];
    [self.stackView addArrangedSubview:button];
}

- (void)selectTab:(UIButton *)button {
    BOOL wasSelected = (button == self.selectedButton) || ((button.accessibilityTraits & UIAccessibilityTraitSelected) != 0);
    self.selectedButton = button;
    [self positionActivePillAnimated:YES];
    if (wasSelected) {
        HostHapticImpactLight();
        HostAnimateTabSelection(button);
        if (self.onReselectCurrentTab) {
            self.onReselectCurrentTab(button);
            return;
        }
    } else {
        HostHapticSelection();
        HostAnimateTabSelection(button);
    }
    if (self.onSelect) {
        self.onSelect(button);
    }
}

- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    self.view.tintColor = HostAccent();
    self.activePillView.backgroundColor = HostSelectedSurface();
    HostRefreshAppearanceLayers(self.view);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self reloadThemeAppearance];
    }
}

@end
