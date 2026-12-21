#import "HostSkeletonView.h"
#import "HostTheme.h"

@interface HostSkeletonView ()
@property (nonatomic, assign, readwrite) HostSkeletonStyle style;
@property (nonatomic, strong) NSMutableArray<UIView *> *shimmerBlocks;
@property (nonatomic, assign) BOOL animating;
- (void)buildPosterGridLayout;
- (void)buildListRowsLayout;
- (UIView *)makePlaceholderBarWithRadius:(CGFloat)radius;
@end

@implementation HostSkeletonView

- (instancetype)initWithStyle:(HostSkeletonStyle)style {
    if ((self = [super initWithFrame:CGRectZero])) {
        _style = style;
        _shimmerBlocks = [NSMutableArray array];
        self.userInteractionEnabled = NO;
        self.accessibilityIdentifier = @"host.skeleton.view";
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = @"正在加载内容";
        self.backgroundColor = HostBackground();
        if (style == HostSkeletonStylePosterGrid) [self buildPosterGridLayout];
        else [self buildListRowsLayout];
    }
    return self;
}

- (UIView *)makePlaceholderBarWithRadius:(CGFloat)radius {
    UIView *bar = [UIView new];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = HostRaisedSurface();
    HostApplyContinuousCorners(bar, radius);
    [self.shimmerBlocks addObject:bar];
    return bar;
}

- (void)buildPosterGridLayout {
    UIStackView *outer = [UIStackView new];
    outer.translatesAutoresizingMaskIntoConstraints = NO;
    outer.axis = UILayoutConstraintAxisVertical;
    outer.spacing = kHostSpaceLG;
    outer.alignment = UIStackViewAlignmentFill;
    [self addSubview:outer];

    [NSLayoutConstraint activateConstraints:@[
        [outer.topAnchor constraintEqualToAnchor:self.topAnchor constant:kHostSpaceMD],
        [outer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:kHostSpaceLG],
        [outer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-kHostSpaceLG],
    ]];

    for (NSInteger r = 0; r < 3; r++) {
        UIStackView *row = [UIStackView new];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.distribution = UIStackViewDistributionFillEqually;
        row.spacing = kHostSpaceMD;
        for (NSInteger c = 0; c < 3; c++) {
            UIStackView *card = [UIStackView new];
            card.axis = UILayoutConstraintAxisVertical;
            card.spacing = 6.0;
            UIView *poster = [self makePlaceholderBarWithRadius:kHostRadiusPoster];
            [poster.heightAnchor constraintEqualToAnchor:poster.widthAnchor multiplier:1.48].active = YES;
            UIView *line1 = [self makePlaceholderBarWithRadius:5.0];
            [line1.heightAnchor constraintEqualToConstant:11.0].active = YES;
            UIView *line2 = [self makePlaceholderBarWithRadius:4.0];
            [line2.heightAnchor constraintEqualToConstant:9.0].active = YES;
            [card addArrangedSubview:poster];
            [card addArrangedSubview:line1];
            [card addArrangedSubview:line2];
            [row addArrangedSubview:card];
        }
        [outer addArrangedSubview:row];
    }
}

- (void)buildListRowsLayout {
    UIStackView *outer = [UIStackView new];
    outer.translatesAutoresizingMaskIntoConstraints = NO;
    outer.axis = UILayoutConstraintAxisVertical;
    outer.spacing = kHostSpaceMD;
    outer.alignment = UIStackViewAlignmentFill;
    [self addSubview:outer];

    [NSLayoutConstraint activateConstraints:@[
        [outer.topAnchor constraintEqualToAnchor:self.topAnchor constant:kHostSpaceMD],
        [outer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:kHostSpaceLG],
        [outer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-kHostSpaceLG],
    ]];

    for (NSInteger r = 0; r < 6; r++) {
        UIStackView *row = [UIStackView new];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = kHostSpaceMD;
        UIView *thumb = [self makePlaceholderBarWithRadius:kHostRadiusChip];
        [NSLayoutConstraint activateConstraints:@[
            [thumb.widthAnchor constraintEqualToConstant:48.0],
            [thumb.heightAnchor constraintEqualToConstant:48.0],
        ]];
        UIStackView *texts = [UIStackView new];
        texts.axis = UILayoutConstraintAxisVertical;
        texts.spacing = 7.0;
        UIView *line1 = [self makePlaceholderBarWithRadius:5.0];
        [line1.heightAnchor constraintEqualToConstant:13.0].active = YES;
        UIView *line2 = [self makePlaceholderBarWithRadius:4.0];
        [line2.heightAnchor constraintEqualToConstant:10.0].active = YES;
        [texts addArrangedSubview:line1];
        [texts addArrangedSubview:line2];
        [row addArrangedSubview:thumb];
        [row addArrangedSubview:texts];
        [outer addArrangedSubview:row];
    }
}

- (void)startAnimating {
    if (self.animating) return;
    self.animating = YES;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        for (UIView *block in self.shimmerBlocks) block.alpha = 0.7;
        return;
    }
    for (UIView *block in self.shimmerBlocks) {
        block.alpha = 0.45;
    }
    [UIView animateWithDuration:1.1
                          delay:0.0
                        options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        for (UIView *block in self.shimmerBlocks) {
            block.alpha = 0.92;
        }
    } completion:nil];
}

- (void)stopAnimating {
    self.animating = NO;
    for (UIView *block in self.shimmerBlocks) {
        [block.layer removeAllAnimations];
        block.alpha = 1.0;
    }
}

- (void)reloadThemeAppearance {
    self.backgroundColor = HostBackground();
    UIColor *fill = HostRaisedSurface();
    for (UIView *block in self.shimmerBlocks) {
        block.backgroundColor = fill;
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self reloadThemeAppearance];
    }
}

@end
