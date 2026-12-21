#import "HostDesignSystem.h"

const CGFloat kHostRadiusSheet = 32.0;
const CGFloat kHostRadiusTabBar = 27.0;
const CGFloat kHostRadiusToolbar = 24.0;
const CGFloat kHostRadiusHero = 20.0;
const CGFloat kHostRadiusStatusCard = 18.0;
const CGFloat kHostRadiusCard = 16.0;
const CGFloat kHostRadiusPoster = 14.0;
const CGFloat kHostRadiusChip = 12.0;
const CGFloat kHostRadiusBadge = 6.0;

const CGFloat kHostSpaceXS = 4.0;
const CGFloat kHostSpaceSM = 8.0;
const CGFloat kHostSpaceMD = 12.0;
const CGFloat kHostSpaceLG = 16.0;
const CGFloat kHostSpaceXL = 20.0;
const CGFloat kHostSpaceXXL = 24.0;

const CGFloat kHostMinTouchTarget = 44.0;
const CGFloat kHostTabBarHeight = 54.0;
const CGFloat kHostToolbarHeight = 48.0;
const CGFloat kHostToolbarButtonSize = 44.0;

#pragma mark - Typography

UIFont *HostMonoCodeFont(CGFloat size, UIFontWeight weight) {
    UIFont *base = [UIFont monospacedSystemFontOfSize:MAX(10.0, size) weight:weight];
    return [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:base];
}

UIFont *HostTabularDigitFont(CGFloat size, UIFontWeight weight, _Nullable UIFontTextStyle textStyle) {
    UIFont *base = [UIFont monospacedDigitSystemFontOfSize:MAX(9.5, size) weight:weight];
    return textStyle ? [[UIFontMetrics metricsForTextStyle:textStyle] scaledFontForFont:base] : base;
}

UIFont *HostDesignRoundedFont(CGFloat size, UIFontWeight weight, _Nullable UIFontTextStyle textStyle) {
    CGFloat refined = MAX(9.5, size);
    UIFont *base = [UIFont systemFontOfSize:refined weight:weight];
    UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignRounded];
    UIFont *rounded = desc ? [UIFont fontWithDescriptor:desc size:refined] : base;
    return textStyle ? [[UIFontMetrics metricsForTextStyle:textStyle] scaledFontForFont:rounded] : rounded;
}

#pragma mark - Haptics

static UISelectionFeedbackGenerator *HostSharedSelectionHaptic(void) {
    static UISelectionFeedbackGenerator *gen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gen = [UISelectionFeedbackGenerator new]; });
    return gen;
}

static UIImpactFeedbackGenerator *HostSharedLightImpactHaptic(void) {
    static UIImpactFeedbackGenerator *gen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight]; });
    return gen;
}

static UIImpactFeedbackGenerator *HostSharedMediumImpactHaptic(void) {
    static UIImpactFeedbackGenerator *gen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium]; });
    return gen;
}

static UINotificationFeedbackGenerator *HostSharedNotificationHaptic(void) {
    static UINotificationFeedbackGenerator *gen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gen = [UINotificationFeedbackGenerator new]; });
    return gen;
}

void HostHapticSelection(void) {
    UISelectionFeedbackGenerator *gen = HostSharedSelectionHaptic();
    [gen selectionChanged];
    [gen prepare];
}

void HostHapticImpactLight(void) {
    UIImpactFeedbackGenerator *gen = HostSharedLightImpactHaptic();
    [gen impactOccurred];
    [gen prepare];
}

void HostHapticImpactMedium(void) {
    UIImpactFeedbackGenerator *gen = HostSharedMediumImpactHaptic();
    [gen impactOccurred];
    [gen prepare];
}

void HostHapticNotifySuccess(void) {
    UINotificationFeedbackGenerator *gen = HostSharedNotificationHaptic();
    [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
    [gen prepare];
}

void HostHapticNotifyWarning(void) {
    UINotificationFeedbackGenerator *gen = HostSharedNotificationHaptic();
    [gen notificationOccurred:UINotificationFeedbackTypeWarning];
    [gen prepare];
}

void HostHapticNotifyError(void) {
    UINotificationFeedbackGenerator *gen = HostSharedNotificationHaptic();
    [gen notificationOccurred:UINotificationFeedbackTypeError];
    [gen prepare];
}

#pragma mark - Motion

void HostAnimateSpring(NSTimeInterval duration,
                       CGFloat damping,
                       CGFloat velocity,
                       dispatch_block_t animations,
                       void (^ _Nullable completion)(BOOL finished)) {
    if (!animations) return;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        animations();
        if (completion) completion(YES);
        return;
    }
    [UIView animateWithDuration:duration
                          delay:0.0
         usingSpringWithDamping:damping
          initialSpringVelocity:velocity
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:animations
                     completion:completion];
}

void HostAnimateTabSelection(UIView * _Nullable view) {
    if (!view || UIAccessibilityIsReduceMotionEnabled()) return;
    view.transform = CGAffineTransformMakeScale(0.94, 0.94);
    HostAnimateSpring(0.34, 0.72, 0.30, ^{
        view.transform = CGAffineTransformIdentity;
    }, nil);
}

void HostAnimateHUDVisibility(NSArray<UIView *> *views, BOOL hidden) {
    if (!views.count) return;
    CGFloat alpha = hidden ? 0.0 : 1.0;
    CGAffineTransform transform = hidden ? CGAffineTransformMakeScale(0.96, 0.96) : CGAffineTransformIdentity;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        for (UIView *v in views) {
            v.alpha = alpha;
            v.transform = CGAffineTransformIdentity;
        }
        return;
    }
    [UIView animateWithDuration:hidden ? 0.22 : 0.26
                          delay:0.0
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        for (UIView *v in views) {
            v.alpha = alpha;
            v.transform = transform;
        }
    } completion:nil];
}

#pragma mark - Sheets & Geometry

void HostConfigureLiquidSheet(UIViewController *controller,
                              NSArray<UISheetPresentationControllerDetent *> * _Nullable detents,
                              BOOL showGrabber) {
    UISheetPresentationController *sp = controller.sheetPresentationController;
    if (!sp) return;
    sp.detents = detents.count ? detents : @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
    sp.prefersGrabberVisible = showGrabber;
    sp.preferredCornerRadius = kHostRadiusSheet;
    sp.prefersScrollingExpandsWhenScrolledToEdge = YES;
    sp.prefersEdgeAttachedInCompactHeight = YES;
}

void HostApplyContinuousCorners(UIView * _Nullable view, CGFloat radius) {
    if (!view) return;
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
}

#pragma mark - Wave UI-0 Semantic Typography & Layout Helpers

UIFont *HostFontDisplay(void) {
    return HostDesignRoundedFont(20.0, UIFontWeightBold, UIFontTextStyleTitle3);
}

UIFont *HostFontSection(void) {
    return HostDesignRoundedFont(15.0, UIFontWeightSemibold, UIFontTextStyleHeadline);
}

UIFont *HostFontBody(void) {
    return [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
}

UIFont *HostFontCaption(void) {
    return HostDesignRoundedFont(12.5, UIFontWeightMedium, UIFontTextStyleCaption1);
}

UIFont *HostFontMetric(CGFloat size, UIFontWeight weight) {
    return HostTabularDigitFont(size, weight, UIFontTextStyleCaption1);
}

CGFloat HostBottomFloatingInset(UIView * _Nullable view) {
    CGFloat bottomSafe = view ? view.safeAreaInsets.bottom : 0.0;
    return kHostTabBarHeight + kHostSpaceMD + bottomSafe;
}

void HostConfigureScaledLabel(UILabel * _Nullable label, UIFont *font, UIColor * _Nullable color) {
    if (!label) return;
    if (font) label.font = font;
    label.adjustsFontForContentSizeCategory = YES;
    if (color) label.textColor = color;
}
