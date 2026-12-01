#import "HostLiquidGlass.h"
#import "HostDesignSystem.h"
#import "HostThemePalette.h"
#import <objc/runtime.h>

static const void *kHostVideoGlassBackdropKey = &kHostVideoGlassBackdropKey;
static const void *kHostSegmentGlassBackdropKey = &kHostSegmentGlassBackdropKey;

static UIColor *HostLiquidFallbackCardColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return [HostThemePalette effectivePaletteForDark:traits.userInterfaceStyle == UIUserInterfaceStyleDark].card;
    }];
}

static UIColor *HostLiquidBorderColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return [HostThemePalette effectivePaletteForDark:traits.userInterfaceStyle == UIUserInterfaceStyleDark].border;
    }];
}

static UIColor *HostLiquidGlassTintColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return [HostThemePalette effectivePaletteForDark:traits.userInterfaceStyle == UIUserInterfaceStyleDark].glassTint;
    }];
}

UIGlassEffect * _Nullable HostCreateLiquidGlassEffect(BOOL clearStyle,
                                                      BOOL interactive,
                                                      UIColor * _Nullable tintColor) {
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        return nil;
    }
    UIGlassEffect *effect = [UIGlassEffect effectWithStyle:clearStyle ? UIGlassEffectStyleClear : UIGlassEffectStyleRegular];
    effect.interactive = interactive;
    if (tintColor) {
        effect.tintColor = tintColor;
    }
    return effect;
}

UIGlassContainerEffect * _Nullable HostCreateLiquidGlassContainerEffect(CGFloat spacing) {
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        return nil;
    }
    UIGlassContainerEffect *container = [UIGlassContainerEffect new];
    container.spacing = MAX(0.0, spacing);
    return container;
}

UIVisualEffectView *HostMakeLiquidGlassView(BOOL clearStyle,
                                            BOOL interactive,
                                            UIColor * _Nullable tintColor,
                                            CGFloat cornerRadius) {
    UIGlassEffect *effect = HostCreateLiquidGlassEffect(clearStyle, interactive, tintColor);
    UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:effect];
    HostApplyContinuousCorners(view, cornerRadius);
    view.clipsToBounds = YES;
    view.contentView.backgroundColor = UIAccessibilityIsReduceTransparencyEnabled()
        ? HostLiquidFallbackCardColor()
        : UIColor.clearColor;
    return view;
}

void HostApplyLiquidGlassToEffectView(UIVisualEffectView * _Nullable effectView,
                                      BOOL clearStyle,
                                      BOOL interactive,
                                      UIColor * _Nullable tintColor) {
    if (!effectView) return;
    effectView.effect = HostCreateLiquidGlassEffect(clearStyle, interactive, tintColor);
    effectView.contentView.backgroundColor = UIAccessibilityIsReduceTransparencyEnabled()
        ? HostLiquidFallbackCardColor()
        : UIColor.clearColor;
}

void HostStyleVideoOverlayGlassButton(UIButton * _Nullable button, CGFloat cornerRadius) {
    if (!button) return;
    UIColor *videoTint = [UIColor colorWithWhite:0.08 alpha:0.42];
    UIVisualEffectView *glass = objc_getAssociatedObject(button, kHostVideoGlassBackdropKey);
    if (![glass isKindOfClass:UIVisualEffectView.class]) {
        glass = HostMakeLiquidGlassView(YES, YES, videoTint, cornerRadius);
        glass.frame = button.bounds;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.userInteractionEnabled = NO;
        [button insertSubview:glass atIndex:0];
        objc_setAssociatedObject(button, kHostVideoGlassBackdropKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        HostApplyLiquidGlassToEffectView(glass, YES, YES, videoTint);
    }
    glass.contentView.backgroundColor = UIAccessibilityIsReduceTransparencyEnabled()
        ? [UIColor colorWithWhite:0.08 alpha:0.86]
        : UIColor.clearColor;
    HostApplyContinuousCorners(glass, cornerRadius);
    HostApplyContinuousCorners(button, cornerRadius);
    button.backgroundColor = UIColor.clearColor;
    button.tintColor = UIColor.whiteColor;
    button.clipsToBounds = YES;
    button.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.25 : 0.65;
    button.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:UIAccessibilityDarkerSystemColorsEnabled() ? 0.45 : 0.22].CGColor;
    if (button.imageView) [button bringSubviewToFront:button.imageView];
    if (button.titleLabel) [button bringSubviewToFront:button.titleLabel];
}

void HostStyleVideoOverlayGlassContainerWithTint(UIView * _Nullable view,
                                                 CGFloat cornerRadius,
                                                 UIColor * _Nullable tintColor) {
    if (!view) return;
    UIColor *videoTint = tintColor ?: [UIColor colorWithWhite:0.06 alpha:0.52];
    if ([view isKindOfClass:UILabel.class]) {
        UIVisualEffectView *existingGlass = objc_getAssociatedObject(view, kHostVideoGlassBackdropKey);
        if ([existingGlass isKindOfClass:UIVisualEffectView.class]) {
            [existingGlass removeFromSuperview];
            objc_setAssociatedObject(view, kHostVideoGlassBackdropKey, nil, OBJC_ASSOCIATION_ASSIGN);
        }
        CGFloat baseAlpha = CGColorGetAlpha(videoTint.CGColor);
        CGFloat targetAlpha = UIAccessibilityIsReduceTransparencyEnabled() ? 0.90 : MAX(0.68, baseAlpha);
        view.backgroundColor = [videoTint colorWithAlphaComponent:targetAlpha];
        HostApplyContinuousCorners(view, cornerRadius);
        view.clipsToBounds = YES;
        view.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.25 : 0.65;
        view.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:UIAccessibilityDarkerSystemColorsEnabled() ? 0.42 : 0.24].CGColor;
        return;
    }
    UIVisualEffectView *glass = objc_getAssociatedObject(view, kHostVideoGlassBackdropKey);
    if (![glass isKindOfClass:UIVisualEffectView.class]) {
        glass = HostMakeLiquidGlassView(YES, [view isKindOfClass:UIControl.class], videoTint, cornerRadius);
        glass.frame = view.bounds;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.userInteractionEnabled = NO;
        [view insertSubview:glass atIndex:0];
        objc_setAssociatedObject(view, kHostVideoGlassBackdropKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        HostApplyLiquidGlassToEffectView(glass, YES, [view isKindOfClass:UIControl.class], videoTint);
    }
    glass.contentView.backgroundColor = UIAccessibilityIsReduceTransparencyEnabled()
        ? [videoTint colorWithAlphaComponent:0.90]
        : UIColor.clearColor;
    HostApplyContinuousCorners(glass, cornerRadius);
    HostApplyContinuousCorners(view, cornerRadius);
    view.backgroundColor = UIColor.clearColor;
    view.clipsToBounds = YES;
    view.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.25 : 0.65;
    view.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:UIAccessibilityDarkerSystemColorsEnabled() ? 0.42 : 0.22].CGColor;
    [view sendSubviewToBack:glass];
    if ([view isKindOfClass:UIButton.class]) {
        UIButton *btn = (UIButton *)view;
        if (btn.imageView) [btn bringSubviewToFront:btn.imageView];
        if (btn.titleLabel) [btn bringSubviewToFront:btn.titleLabel];
    }
}

void HostStyleVideoOverlayGlassContainer(UIView * _Nullable view, CGFloat cornerRadius) {
    HostStyleVideoOverlayGlassContainerWithTint(view, cornerRadius, nil);
}

void HostClearVideoOverlayGlassContainer(UIView * _Nullable view) {
    if (!view) return;
    UIVisualEffectView *existingGlass = objc_getAssociatedObject(view, kHostVideoGlassBackdropKey);
    if ([existingGlass isKindOfClass:UIVisualEffectView.class]) {
        [existingGlass removeFromSuperview];
        objc_setAssociatedObject(view, kHostVideoGlassBackdropKey, nil, OBJC_ASSOCIATION_ASSIGN);
    }
    view.backgroundColor = nil;
    view.layer.cornerRadius = 0;
    view.layer.borderWidth = 0;
    view.layer.borderColor = nil;
    view.clipsToBounds = NO;
}

void HostStyleGlassBadge(UIView * _Nullable view, UIColor *tintColor, CGFloat cornerRadius) {
    if (!view) return;
    HostApplyContinuousCorners(view, cornerRadius);
    view.backgroundColor = [tintColor colorWithAlphaComponent:0.16];
    view.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.0 : 0.6;
    view.layer.borderColor = [tintColor colorWithAlphaComponent:0.38].CGColor;
    view.clipsToBounds = YES;
}

void HostStyleSolidContentCard(UIView * _Nullable view, CGFloat cornerRadius) {
    if (!view) return;
    view.backgroundColor = HostLiquidFallbackCardColor();
    HostApplyContinuousCorners(view, cornerRadius);
    view.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.4 : 0.75;
    view.layer.borderColor = [HostLiquidBorderColor() resolvedColorWithTraitCollection:view.traitCollection].CGColor;
    view.clipsToBounds = YES;
}

void HostStyleGlassSegmentedControl(UISegmentedControl * _Nullable control, CGFloat cornerRadius) {
    if (!control) return;
    UIVisualEffectView *glass = objc_getAssociatedObject(control, kHostSegmentGlassBackdropKey);
    if (![glass isKindOfClass:UIVisualEffectView.class]) {
        glass = HostMakeLiquidGlassView(NO, YES, HostLiquidGlassTintColor(), cornerRadius);
        glass.frame = control.bounds;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.userInteractionEnabled = NO;
        [control insertSubview:glass atIndex:0];
        objc_setAssociatedObject(control, kHostSegmentGlassBackdropKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        HostApplyLiquidGlassToEffectView(glass, NO, YES, HostLiquidGlassTintColor());
    }
    HostApplyContinuousCorners(glass, cornerRadius);
    HostApplyContinuousCorners(control, cornerRadius);
    control.backgroundColor = UIColor.clearColor;
    control.layer.borderWidth = UIAccessibilityDarkerSystemColorsEnabled() ? 1.2 : 0.65;
    control.layer.borderColor = [HostLiquidBorderColor() resolvedColorWithTraitCollection:control.traitCollection].CGColor;
    control.clipsToBounds = YES;
    [control sendSubviewToBack:glass];
}
