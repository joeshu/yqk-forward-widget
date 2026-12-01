#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// iOS 26+ Native Liquid Glass Material Layer (UIGlassEffect / UIGlassContainerEffect).
/// Strictly targets iOS 26.0+ with zero iOS 17/18 UIBlurEffect fallbacks.
/// Honors UIAccessibilityIsReduceTransparencyEnabled() and UIAccessibilityDarkerSystemColorsEnabled().

/// Creates an iOS 26 UIGlassEffect configured with regular or clear style, interactivity, and optional tint.
/// Returns nil only when Reduce Transparency is enabled by the user.
FOUNDATION_EXTERN UIGlassEffect * _Nullable HostCreateLiquidGlassEffect(BOOL clearStyle,
                                                                        BOOL interactive,
                                                                        UIColor * _Nullable tintColor);

/// Creates an iOS 26 UIGlassContainerEffect for morphing/merging adjacent floating glass controls.
/// Returns nil only when Reduce Transparency is enabled by the user.
FOUNDATION_EXTERN UIGlassContainerEffect * _Nullable HostCreateLiquidGlassContainerEffect(CGFloat spacing);

/// Creates a continuous-corner UIVisualEffectView backed by UIGlassEffect.
FOUNDATION_EXTERN UIVisualEffectView *HostMakeLiquidGlassView(BOOL clearStyle,
                                                              BOOL interactive,
                                                              UIColor * _Nullable tintColor,
                                                              CGFloat cornerRadius);

/// Applies or refreshes an iOS 26 UIGlassEffect on an existing UIVisualEffectView (with Reduce Transparency solid fallback).
FOUNDATION_EXTERN void HostApplyLiquidGlassToEffectView(UIVisualEffectView * _Nullable effectView,
                                                        BOOL clearStyle,
                                                        BOOL interactive,
                                                        UIColor * _Nullable tintColor);

/// Styles a floating button placed directly over live or VOD video (clear interactive Liquid Glass + dark adaptive tint).
FOUNDATION_EXTERN void HostStyleVideoOverlayGlassButton(UIButton * _Nullable button, CGFloat cornerRadius);

/// Styles a floating HUD capsule or control bar placed directly over video (clear Liquid Glass + dark adaptive tint).
FOUNDATION_EXTERN void HostStyleVideoOverlayGlassContainer(UIView * _Nullable view, CGFloat cornerRadius);

/// Styles a floating HUD capsule over video with a custom semantic tint (e.g. amber timeshift capsule or active lock state).
FOUNDATION_EXTERN void HostStyleVideoOverlayGlassContainerWithTint(UIView * _Nullable view,
                                                                   CGFloat cornerRadius,
                                                                   UIColor * _Nullable tintColor);

/// Clears any background tint, corner radius, border, or glass backdrop applied by HostStyleVideoOverlayGlassContainerWithTint.
FOUNDATION_EXTERN void HostClearVideoOverlayGlassContainer(UIView * _Nullable view);

/// Styles a micro status badge / pill (LIVE, 4K, route health, engine tag) with continuous corners and crisp border.
FOUNDATION_EXTERN void HostStyleGlassBadge(UIView * _Nullable view, UIColor *tintColor, CGFloat cornerRadius);

/// Styles an L0 solid content card (enforcing restrained Liquid Glass: never stack glass on top of glass).
FOUNDATION_EXTERN void HostStyleSolidContentCard(UIView * _Nullable view, CGFloat cornerRadius);

/// Applies a restrained Liquid Glass backdrop behind a UISegmentedControl (using HostMakeLiquidGlassView).
FOUNDATION_EXTERN void HostStyleGlassSegmentedControl(UISegmentedControl * _Nullable control, CGFloat cornerRadius);

NS_ASSUME_NONNULL_END
