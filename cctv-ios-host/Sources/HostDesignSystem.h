#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - iOS 26 Liquid Glass Design System Tokens (CCTVHost 1.90)

// Corner radii (continuous squircle hierarchy)
extern const CGFloat kHostRadiusSheet;       // 32pt — Bottom Sheets & Modal Panels
extern const CGFloat kHostRadiusTabBar;      // 27pt — Floating 54pt Liquid Glass Tab Bar
extern const CGFloat kHostRadiusToolbar;     // 24pt — Floating 48pt Navigation Toolbar Capsule
extern const CGFloat kHostRadiusHero;        // 20pt — Hero Banner / Featured Spotlight
extern const CGFloat kHostRadiusStatusCard;  // 18pt — Status Summary / Telemetry Cards
extern const CGFloat kHostRadiusCard;        // 16pt — Standard Grouped Content Cards
extern const CGFloat kHostRadiusPoster;      // 14pt — Media Posters & Episode Thumbnails
extern const CGFloat kHostRadiusChip;        // 12pt — Filter Chips, Route Pills, Sleep Chips
extern const CGFloat kHostRadiusBadge;       // 6pt  — Micro Status Badges (LIVE / 4K / Engine)

// Spacing scale (4pt grid)
extern const CGFloat kHostSpaceXS;           // 4pt
extern const CGFloat kHostSpaceSM;           // 8pt
extern const CGFloat kHostSpaceMD;           // 12pt
extern const CGFloat kHostSpaceLG;           // 16pt
extern const CGFloat kHostSpaceXL;           // 20pt
extern const CGFloat kHostSpaceXXL;          // 24pt

// Touch targets & chrome geometry
extern const CGFloat kHostMinTouchTarget;    // 44pt — Apple HIG minimum hit target
extern const CGFloat kHostTabBarHeight;      // 54pt — Floating Liquid Glass Tab Bar
extern const CGFloat kHostToolbarHeight;     // 48pt — Floating Liquid Glass Toolbar
extern const CGFloat kHostToolbarButtonSize; // 44pt — Toolbar icon hit size

// MARK: - Typography (Dynamic Type + SF Pro Rounded + SF Mono)

/// Scaled SF Mono font for logs, code editor, ports, URLs, and technical diagnostics.
FOUNDATION_EXTERN UIFont *HostMonoCodeFont(CGFloat size, UIFontWeight weight);

/// Scaled tabular monospaced-digit font for timecodes, bitrates, FPS, EPG times, and counters.
FOUNDATION_EXTERN UIFont *HostTabularDigitFont(CGFloat size, UIFontWeight weight, _Nullable UIFontTextStyle textStyle);

/// Scaled SF Pro Rounded font for headings, pills, and sheet titles.
FOUNDATION_EXTERN UIFont *HostDesignRoundedFont(CGFloat size, UIFontWeight weight, _Nullable UIFontTextStyle textStyle);

// MARK: - Haptic Feedback Engine (iOS 26 Tactile Grammar)

/// Selection tick: tab switch, filter chip, route/speed/sleep/subtitle toggle.
FOUNDATION_EXTERN void HostHapticSelection(void);

/// Light impact: glass pill tap, quick-action tile, secondary button.
FOUNDATION_EXTERN void HostHapticImpactLight(void);

/// Medium impact: play/pause toggle, fullscreen transition, modal sheet trigger.
FOUNDATION_EXTERN void HostHapticImpactMedium(void);

/// Semantic notification haptics: import/save success, warning, error/destructive.
FOUNDATION_EXTERN void HostHapticNotifySuccess(void);
FOUNDATION_EXTERN void HostHapticNotifyWarning(void);
FOUNDATION_EXTERN void HostHapticNotifyError(void);

// MARK: - Spring Motion Helpers (Reduce Motion Aware)

FOUNDATION_EXTERN void HostAnimateSpring(NSTimeInterval duration,
                                         CGFloat damping,
                                         CGFloat velocity,
                                         dispatch_block_t animations,
                                         void (^ _Nullable completion)(BOOL finished));

/// Spring pop for tab bar selection and chip activation.
FOUNDATION_EXTERN void HostAnimateTabSelection(UIView * _Nullable view);

/// Smooth HUD fade + subtle scale for player controls and overlays.
FOUNDATION_EXTERN void HostAnimateHUDVisibility(NSArray<UIView *> *views, BOOL hidden);

// MARK: - iOS 26 Sheet & Container Geometry

/// Configures UISheetPresentationController with 32pt continuous radius, grabber, and smooth detent expansion.
FOUNDATION_EXTERN void HostConfigureLiquidSheet(UIViewController *controller,
                                                NSArray<UISheetPresentationControllerDetent *> * _Nullable detents,
                                                BOOL showGrabber);

/// Applies continuous squircle corner radius and optional high-contrast hairline border.
FOUNDATION_EXTERN void HostApplyContinuousCorners(UIView * _Nullable view, CGFloat radius);

// MARK: - Wave UI-0 Semantic Typography & Layout Helpers

FOUNDATION_EXTERN UIFont *HostFontDisplay(void);
FOUNDATION_EXTERN UIFont *HostFontSection(void);
FOUNDATION_EXTERN UIFont *HostFontBody(void);
FOUNDATION_EXTERN UIFont *HostFontCaption(void);
FOUNDATION_EXTERN UIFont *HostFontMetric(CGFloat size, UIFontWeight weight);
FOUNDATION_EXTERN CGFloat HostBottomFloatingInset(UIView * _Nullable view);
FOUNDATION_EXTERN void HostConfigureScaledLabel(UILabel * _Nullable label, UIFont *font, UIColor * _Nullable color);

NS_ASSUME_NONNULL_END
