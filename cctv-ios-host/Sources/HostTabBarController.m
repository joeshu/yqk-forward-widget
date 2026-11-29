#import "HostTabBarController.h"
#import "HostTheme.h"

@implementation HostTabBarController

- (void)loadView {
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.spacing = 3.0;
    stack.backgroundColor = UIColor.clearColor;
    HostApplyContinuousCorners(stack, kHostRadiusTabBar);
    stack.clipsToBounds = YES;
    self.view = stack;
}

- (UIStackView *)stackView {
    return (UIStackView *)self.view;
}

- (void)addTabButton:(UIButton *)button {
    HostInstallPressFeedback(button);
    HostApplyContinuousCorners(button, kHostRadiusTabBar - 4.0);
    [button addTarget:self action:@selector(selectTab:) forControlEvents:UIControlEventTouchUpInside];
    [self.stackView addArrangedSubview:button];
}

- (void)selectTab:(UIButton *)button {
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
