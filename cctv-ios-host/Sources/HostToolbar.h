#import <UIKit/UIKit.h>
#import "HostTheme.h"

// iOS 26 Liquid Glass floating toolbar capsule shared by catalog, configuration, and service pages.
static inline UIBarButtonItem *HostToolbar(NSArray<NSDictionary *> *actions) {
    if (!actions.count) return nil;
    CGFloat stackWidth = actions.count * kHostToolbarButtonSize + MAX(0, (actions.count - 1) * kHostSpaceXS);
    CGFloat width = stackWidth + kHostSpaceSM;

    // Outer UIGlassContainerEffect enables native iOS 26 liquid morphing across adjacent controls.
    UIVisualEffectView *container = [[UIVisualEffectView alloc] initWithEffect:HostCreateLiquidGlassContainerEffect(kHostSpaceXS)];
    container.frame = CGRectMake(0, 0, width, kHostToolbarHeight);
    HostApplyContinuousCorners(container, kHostRadiusToolbar);
    container.clipsToBounds = YES;
    // R13: Reduce Transparency solid fallback so the toolbar never turns fully transparent.
    container.contentView.backgroundColor = UIAccessibilityIsReduceTransparencyEnabled() ? HostCard() : UIColor.clearColor;

    UIVisualEffectView *glass = HostMakeLiquidGlassView(NO, YES, HostGlassTint(), kHostRadiusToolbar);
    glass.frame = container.bounds;
    glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    HostRegisterGlassEffectView(glass);
    HostApplyLiquidGlassToEffectView(glass, NO, YES, HostGlassTint());
    [container.contentView addSubview:glass];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.spacing = kHostSpaceXS;
    stack.layoutMarginsRelativeArrangement = YES;
    stack.layoutMargins = UIEdgeInsetsMake(2, 4, 2, 4);
    stack.frame = glass.contentView.bounds;
    stack.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    stack.backgroundColor = UIColor.clearColor;
    [glass.contentView addSubview:stack];

    for (NSDictionary *a in actions) {
        UIView *custom = a[@"customView"];
        if ([custom isKindOfClass:UIView.class]) {
            custom.translatesAutoresizingMaskIntoConstraints = NO;
            custom.accessibilityLabel = a[@"title"];
            custom.accessibilityIdentifier = a[@"identifier"] ?: a[@"title"];
            [custom.widthAnchor constraintEqualToConstant:kHostToolbarButtonSize].active = YES;
            [custom.heightAnchor constraintEqualToConstant:kHostToolbarButtonSize].active = YES;
            [stack addArrangedSubview:custom];
            continue;
        }
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        HostInstallPressFeedback(b);
        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:15.5 weight:UIImageSymbolWeightSemibold];
        [b setImage:[UIImage systemImageNamed:a[@"icon"] withConfiguration:symCfg] ?: [UIImage systemImageNamed:a[@"icon"]] forState:UIControlStateNormal];
        b.tintColor = HostText();
        b.accessibilityLabel = a[@"title"];
        b.accessibilityIdentifier = a[@"identifier"] ?: a[@"title"];
        b.frame = CGRectMake(0, 0, kHostToolbarButtonSize, kHostToolbarButtonSize);
        HostApplyContinuousCorners(b, kHostRadiusCard);
        b.imageView.contentMode = UIViewContentModeScaleAspectFit;
        [b addAction:[UIAction actionWithHandler:^(__unused UIAction *act) {
            HostHapticImpactLight();
        }] forControlEvents:UIControlEventTouchUpInside];
        if (a[@"menu"]) {
            b.menu = a[@"menu"];
            b.showsMenuAsPrimaryAction = YES;
        } else if (a[@"action"]) {
            [b addAction:a[@"action"] forControlEvents:UIControlEventTouchUpInside];
        }
        [b.widthAnchor constraintEqualToConstant:kHostToolbarButtonSize].active = YES;
        [b.heightAnchor constraintEqualToConstant:kHostToolbarButtonSize].active = YES;
        [stack addArrangedSubview:b];
    }

    container.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.3 : 0.7;
    HostSetLayerBorderColor(container, HostBorder());
    return [[UIBarButtonItem alloc] initWithCustomView:container];
}
