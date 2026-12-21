#import "HostToastHUD.h"
#import "HostDesignSystem.h"
#import "HostLiquidGlass.h"
#import <objc/runtime.h>

static const void *kHostToastHUDAssocKey = &kHostToastHUDAssocKey;

@interface HostToastHUD ()
@property (nonatomic, strong) UIVisualEffectView *glassView;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, assign) NSUInteger generation;
+ (nullable UIView *)resolveContainer:(nullable UIView *)container;
+ (HostToastHUD *)obtainToastForContainer:(UIView *)container;
- (void)configureWithText:(NSString *)text icon:(nullable NSString *)symbolName tint:(nullable UIColor *)tint loading:(BOOL)loading;
- (void)animateShowWithAutoDismiss:(BOOL)autoDismiss;
- (void)animateDismissForGeneration:(NSUInteger)gen;
@end

@implementation HostToastHUD

+ (nullable UIView *)resolveContainer:(nullable UIView *)container {
    if (container) return container;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ws.windows) {
            if (window.isKeyWindow) return window;
        }
        if (ws.windows.firstObject) return ws.windows.firstObject;
    }
    return nil;
}

+ (HostToastHUD *)obtainToastForContainer:(UIView *)container {
    HostToastHUD *toast = objc_getAssociatedObject(container, kHostToastHUDAssocKey);
    if (!toast) {
        toast = [[HostToastHUD alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(container, kHostToastHUDAssocKey, toast, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (toast.superview != container) {
        [toast removeFromSuperview];
        [container addSubview:toast];
        [NSLayoutConstraint activateConstraints:@[
            [toast.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
            [toast.topAnchor constraintEqualToAnchor:container.safeAreaLayoutGuide.topAnchor constant:14.0],
            [toast.leadingAnchor constraintGreaterThanOrEqualToAnchor:container.leadingAnchor constant:20.0],
            [toast.trailingAnchor constraintLessThanOrEqualToAnchor:container.trailingAnchor constant:-20.0],
        ]];
    }
    [container bringSubviewToFront:toast];
    return toast;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.userInteractionEnabled = NO;
        self.accessibilityIdentifier = @"host.toast.hud";
        self.alpha = 0.0;
        self.hidden = YES;

        UIVisualEffectView *glass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.66], kHostRadiusCard);
        glass.translatesAutoresizingMaskIntoConstraints = NO;
        glass.userInteractionEnabled = NO;
        [self addSubview:glass];
        _glassView = glass;

        _iconView = [UIImageView new];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.hidden = YES;
        [_iconView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spinner.translatesAutoresizingMaskIntoConstraints = NO;
        _spinner.color = [UIColor colorWithWhite:1.0 alpha:0.95];
        _spinner.hidden = YES;
        [_spinner setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

        _messageLabel = [UILabel new];
        _messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _messageLabel.numberOfLines = 2;
        _messageLabel.textAlignment = NSTextAlignmentCenter;
        HostConfigureScaledLabel(_messageLabel, HostFontCaption(), [UIColor colorWithWhite:1.0 alpha:0.98]);

        _contentStack = [[UIStackView alloc] initWithArrangedSubviews:@[_spinner, _iconView, _messageLabel]];
        _contentStack.translatesAutoresizingMaskIntoConstraints = NO;
        _contentStack.axis = UILayoutConstraintAxisHorizontal;
        _contentStack.alignment = UIStackViewAlignmentCenter;
        _contentStack.spacing = 8.0;

        [glass.contentView addSubview:_contentStack];
        [NSLayoutConstraint activateConstraints:@[
            [glass.topAnchor constraintEqualToAnchor:self.topAnchor],
            [glass.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [glass.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [glass.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_contentStack.topAnchor constraintEqualToAnchor:glass.contentView.topAnchor constant:9.0],
            [_contentStack.bottomAnchor constraintEqualToAnchor:glass.contentView.bottomAnchor constant:-9.0],
            [_contentStack.leadingAnchor constraintEqualToAnchor:glass.contentView.leadingAnchor constant:16.0],
            [_contentStack.trailingAnchor constraintEqualToAnchor:glass.contentView.trailingAnchor constant:-16.0],
            [_iconView.widthAnchor constraintEqualToConstant:16.0],
            [_iconView.heightAnchor constraintEqualToConstant:16.0],
        ]];
    }
    return self;
}

- (void)configureWithText:(NSString *)text icon:(nullable NSString *)symbolName tint:(nullable UIColor *)tint loading:(BOOL)loading {
    self.messageLabel.text = text;
    self.accessibilityLabel = text;
    if (loading) {
        self.iconView.hidden = YES;
        self.spinner.hidden = NO;
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
        self.spinner.hidden = YES;
        if (symbolName.length) {
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold];
            UIImage *img = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
            self.iconView.image = img;
            self.iconView.tintColor = tint ?: [UIColor colorWithWhite:1.0 alpha:0.95];
            self.iconView.hidden = (img == nil);
        } else {
            self.iconView.hidden = YES;
        }
    }
}

- (void)animateShowWithAutoDismiss:(BOOL)autoDismiss {
    NSUInteger gen = ++self.generation;
    self.hidden = NO;
    if (self.alpha < 0.1 && !UIAccessibilityIsReduceMotionEnabled()) {
        self.transform = CGAffineTransformMakeTranslation(0.0, -8.0);
    }
    HostAnimateSpring(0.28, 0.80, 0.25, ^{
        self.alpha = 1.0;
        self.transform = CGAffineTransformIdentity;
    }, nil);
    if (autoDismiss) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1600 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [weakSelf animateDismissForGeneration:gen];
        });
    }
}

- (void)animateDismissForGeneration:(NSUInteger)gen {
    if (gen != self.generation) return;
    __weak typeof(self) weakSelf = self;
    HostAnimateSpring(0.22, 0.90, 0.1, ^{
        self.alpha = 0.0;
        if (!UIAccessibilityIsReduceMotionEnabled()) {
            self.transform = CGAffineTransformMakeTranslation(0.0, -6.0);
        }
    }, ^(BOOL finished) {
        HostToastHUD *owner = weakSelf;
        if (!owner || gen != owner.generation) return;
        [owner.spinner stopAnimating];
        owner.hidden = YES;
        owner.transform = CGAffineTransformIdentity;
    });
}

+ (void)showText:(NSString *)text inView:(nullable UIView *)container {
    [self showText:text icon:nil tint:nil inView:container];
}

+ (void)showText:(NSString *)text icon:(nullable NSString *)symbolName tint:(nullable UIColor *)tint inView:(nullable UIView *)container {
    if (!text.length) return;
    dispatch_block_t work = ^{
        UIView *host = [self resolveContainer:container];
        if (!host) return;
        HostToastHUD *toast = [self obtainToastForContainer:host];
        [toast configureWithText:text icon:symbolName tint:tint loading:NO];
        [toast animateShowWithAutoDismiss:YES];
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

+ (void)showLoadingText:(NSString *)text inView:(nullable UIView *)container {
    if (!text.length) return;
    dispatch_block_t work = ^{
        UIView *host = [self resolveContainer:container];
        if (!host) return;
        HostToastHUD *toast = [self obtainToastForContainer:host];
        [toast configureWithText:text icon:nil tint:nil loading:YES];
        [toast animateShowWithAutoDismiss:NO];
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

+ (void)dismissInView:(nullable UIView *)container {
    dispatch_block_t work = ^{
        UIView *host = [self resolveContainer:container];
        if (!host) return;
        HostToastHUD *toast = objc_getAssociatedObject(host, kHostToastHUDAssocKey);
        if (!toast) return;
        NSUInteger gen = ++toast.generation;
        [toast animateDismissForGeneration:gen];
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

@end
