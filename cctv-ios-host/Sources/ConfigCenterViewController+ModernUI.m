#import "ConfigCenterViewController+ModernUI.h"
#import "HostTheme.h"
#import <objc/runtime.h>

static const void *kResProbeProgressViewKey = &kResProbeProgressViewKey;
static const void *kResRetryFailedButtonKey = &kResRetryFailedButtonKey;
static const void *kResActiveChipScrollKey = &kResActiveChipScrollKey;
static const void *kResActiveChipStackKey = &kResActiveChipStackKey;
static const void *kResActiveChipHeightKey = &kResActiveChipHeightKey;
static const void *kResClearChipCallbackKey = &kResClearChipCallbackKey;

@interface ConfigCenterViewController (ModernUIPrivate)
- (void)modern_retryFailedTapped;
- (void)modern_activeChipTapped:(UIButton *)sender;
@end

@implementation ConfigCenterViewController (ModernUI)

- (UIProgressView *)modernProbeProgressView {
    return objc_getAssociatedObject(self, kResProbeProgressViewKey);
}

- (UIButton *)modernRetryFailedButton {
    return objc_getAssociatedObject(self, kResRetryFailedButtonKey);
}

- (UIScrollView *)modernActiveChipScroll {
    return objc_getAssociatedObject(self, kResActiveChipScrollKey);
}

- (UIStackView *)modernActiveChipStack {
    return objc_getAssociatedObject(self, kResActiveChipStackKey);
}

- (NSLayoutConstraint *)modernActiveChipHeight {
    return objc_getAssociatedObject(self, kResActiveChipHeightKey);
}

- (void)installModernResourceHeaderAccessoriesInDashboard:(UIView *)dashboardCard
                                             actionsStack:(UIStackView *)actionsStack
                                            kindScrollView:(UIScrollView *)kindScroll {
    if (!dashboardCard || !actionsStack) return;
    if (![self modernProbeProgressView]) {
        UIProgressView *progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        progress.translatesAutoresizingMaskIntoConstraints = NO;
        progress.progressTintColor = HostAccent();
        progress.trackTintColor = [HostBorder() colorWithAlphaComponent:0.5];
        progress.layer.cornerRadius = 1.5;
        progress.clipsToBounds = YES;
        progress.hidden = YES;
        progress.accessibilityIdentifier = @"resource.probe.progress";
        [dashboardCard addSubview:progress];
        [NSLayoutConstraint activateConstraints:@[
            [progress.leadingAnchor constraintEqualToAnchor:dashboardCard.leadingAnchor constant:13.0],
            [progress.trailingAnchor constraintEqualToAnchor:dashboardCard.trailingAnchor constant:-13.0],
            [progress.bottomAnchor constraintEqualToAnchor:dashboardCard.bottomAnchor constant:-3.0],
            [progress.heightAnchor constraintEqualToConstant:3.0]
        ]];
        objc_setAssociatedObject(self, kResProbeProgressViewKey, progress, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (![self modernRetryFailedButton]) {
        UIButton *retryBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        retryBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [retryBtn setTitle:@"重试异常" forState:UIControlStateNormal];
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:12.0 weight:UIImageSymbolWeightSemibold];
        [retryBtn setImage:[UIImage systemImageNamed:@"arrow.clockwise.circle.fill" withConfiguration:cfg] forState:UIControlStateNormal];
        retryBtn.imageEdgeInsets = UIEdgeInsetsMake(0, -3, 0, 3);
        retryBtn.titleLabel.font = HostRoundedFont(12.5, UIFontWeightSemibold, UIFontTextStyleFootnote);
        retryBtn.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        retryBtn.tintColor = UIColor.systemOrangeColor;
        [retryBtn setTitleColor:UIColor.systemOrangeColor forState:UIControlStateNormal];
        retryBtn.backgroundColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.14];
        HostApplyContinuousCorners(retryBtn, 12.0);
        retryBtn.layer.borderWidth = 0.6;
        HostSetLayerBorderColor(retryBtn, [UIColor.systemOrangeColor colorWithAlphaComponent:0.35]);
        retryBtn.accessibilityIdentifier = @"resource-quick.retry-failed";
        retryBtn.hidden = YES;
        HostInstallPressFeedback(retryBtn);
        [retryBtn addTarget:self action:@selector(modern_retryFailedTapped) forControlEvents:UIControlEventTouchUpInside];
        [retryBtn.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        [actionsStack addArrangedSubview:retryBtn];
        objc_setAssociatedObject(self, kResRetryFailedButtonKey, retryBtn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (kindScroll && kindScroll.superview && ![self modernActiveChipScroll]) {
        UIScrollView *chipScroll = [UIScrollView new];
        chipScroll.translatesAutoresizingMaskIntoConstraints = NO;
        chipScroll.showsHorizontalScrollIndicator = NO;
        chipScroll.showsVerticalScrollIndicator = NO;
        chipScroll.hidden = YES;
        chipScroll.accessibilityIdentifier = @"resource.active.filters";

        UIStackView *chipStack = [UIStackView new];
        chipStack.translatesAutoresizingMaskIntoConstraints = NO;
        chipStack.axis = UILayoutConstraintAxisHorizontal;
        chipStack.spacing = 6.0;
        chipStack.alignment = UIStackViewAlignmentCenter;
        [chipScroll addSubview:chipStack];
        [kindScroll.superview addSubview:chipScroll];

        NSLayoutConstraint *hCon = [chipScroll.heightAnchor constraintEqualToConstant:0.0];
        [NSLayoutConstraint activateConstraints:@[
            [chipScroll.leadingAnchor constraintEqualToAnchor:kindScroll.leadingAnchor],
            [chipScroll.trailingAnchor constraintEqualToAnchor:kindScroll.trailingAnchor],
            [chipScroll.topAnchor constraintEqualToAnchor:kindScroll.bottomAnchor constant:2.0],
            hCon,
            [chipStack.leadingAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.leadingAnchor],
            [chipStack.trailingAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.trailingAnchor constant:-20.0],
            [chipStack.topAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.topAnchor],
            [chipStack.bottomAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.bottomAnchor],
            [chipStack.heightAnchor constraintEqualToAnchor:chipScroll.frameLayoutGuide.heightAnchor]
        ]];
        objc_setAssociatedObject(self, kResActiveChipScrollKey, chipScroll, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, kResActiveChipStackKey, chipStack, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, kResActiveChipHeightKey, hCon, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

- (void)modern_retryFailedTapped {
    SEL sel = NSSelectorFromString(@"retryFailedResources");
    if ([self respondsToSelector:sel]) {
        ((void (*)(id, SEL))[self methodForSelector:sel])(self, sel);
    }
}

- (void)syncModernResourceProbeProgressCompleted:(NSUInteger)completed
                                           total:(NSUInteger)total
                                         running:(BOOL)running
                                     failedCount:(NSUInteger)failedCount
                                  attentionCount:(NSUInteger)attentionCount {
    UIProgressView *progress = [self modernProbeProgressView];
    if (progress) {
        progress.hidden = !running;
        if (running && total > 0) {
            float frac = (float)completed / (float)total;
            [progress setProgress:MIN(1.0f, MAX(0.05f, frac)) animated:YES];
        } else {
            progress.progress = 0.0f;
        }
    }
    UIButton *retryBtn = [self modernRetryFailedButton];
    if (retryBtn) {
        NSUInteger issueCount = MAX(failedCount, attentionCount);
        BOOL shouldShow = (!running && issueCount > 0);
        retryBtn.hidden = !shouldShow;
        if (shouldShow) {
            [retryBtn setTitle:[NSString stringWithFormat:@"重试(%lu)", (unsigned long)issueCount] forState:UIControlStateNormal];
        }
    }
}

- (void)syncModernResourceActiveFilterChipsWithFailuresOnly:(BOOL)failuresOnly
                                                   sortMode:(NSString *)sortMode
                                               selectedKind:(NSString *)selectedKind
                                                onClearChip:(void (^)(NSString *chipKey))onClearChip {
    objc_setAssociatedObject(self, kResClearChipCallbackKey, onClearChip, OBJC_ASSOCIATION_COPY_NONATOMIC);
    UIScrollView *scroll = [self modernActiveChipScroll];
    UIStackView *stack = [self modernActiveChipStack];
    NSLayoutConstraint *hCon = [self modernActiveChipHeight];
    if (!scroll || !stack || !hCon) return;

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *chips = [NSMutableArray array];
    if (failuresOnly) {
        [chips addObject:@{@"key": @"failuresOnly", @"title": @"仅异常 ×"}];
    }
    if (sortMode.length && ![sortMode isEqualToString:@"manual"]) {
        NSDictionary *sortNames = @{@"name": @"按名称", @"recent": @"最近更新", @"attention": @"异常优先", @"latency": @"测速最快"};
        NSString *sTitle = sortNames[sortMode] ?: sortMode;
        [chips addObject:@{@"key": @"sortMode", @"title": [NSString stringWithFormat:@"排序:%@ ×", sTitle]}];
    }
    if ([selectedKind hasPrefix:@"domain:"]) {
        NSString *host = [[selectedKind substringFromIndex:7] componentsSeparatedByString:@"|"].firstObject ?: @"域名";
        [chips addObject:@{@"key": @"selectedKind", @"title": [NSString stringWithFormat:@"%@ ×", host]}];
    } else if ([selectedKind isEqualToString:@"enabled"]) {
        [chips addObject:@{@"key": @"selectedKind", @"title": @"仅已启用 ×"}];
    } else if ([selectedKind isEqualToString:@"script"]) {
        [chips addObject:@{@"key": @"selectedKind", @"title": @"仅脚本 ×"}];
    }

    for (UIView *v in stack.arrangedSubviews.copy) {
        [stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    BOOL hasChips = chips.count > 0;
    scroll.hidden = !hasChips;
    hCon.constant = hasChips ? 30.0 : 0.0;
    for (NSDictionary<NSString *, NSString *> *chip in chips) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.accessibilityIdentifier = chip[@"key"];
        [btn setTitle:chip[@"title"] forState:UIControlStateNormal];
        btn.titleLabel.font = HostRoundedFont(11.5, UIFontWeightSemibold, UIFontTextStyleCaption2);
        [btn setTitleColor:HostAccent() forState:UIControlStateNormal];
        btn.backgroundColor = [HostAccent() colorWithAlphaComponent:0.12];
        HostApplyContinuousCorners(btn, 12.0);
        btn.layer.borderWidth = 0.5;
        HostSetLayerBorderColor(btn, [HostAccent() colorWithAlphaComponent:0.32]);
        btn.contentEdgeInsets = UIEdgeInsetsMake(3.0, 10.0, 3.0, 10.0);
        [btn addTarget:self action:@selector(modern_activeChipTapped:) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:btn];
    }
}

- (void)modern_activeChipTapped:(UIButton *)sender {
    void (^cb)(NSString *) = objc_getAssociatedObject(self, kResClearChipCallbackKey);
    if (cb && sender.accessibilityIdentifier.length) {
        HostHapticSelection();
        cb(sender.accessibilityIdentifier);
    }
}

- (void)reloadModernResourceThemeAppearance {
    UIProgressView *progress = [self modernProbeProgressView];
    if (progress) {
        progress.progressTintColor = HostAccent();
        progress.trackTintColor = [HostBorder() colorWithAlphaComponent:0.5];
    }
    UIButton *retryBtn = [self modernRetryFailedButton];
    if (retryBtn) {
        retryBtn.backgroundColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.14];
        HostSetLayerBorderColor(retryBtn, [UIColor.systemOrangeColor colorWithAlphaComponent:0.35]);
    }
}

@end
