#import "HostEmptyStateView.h"

// iOS 26 空状态规范（G04）：44pt 轻量 SF Symbol、Title3 粗体标题 + Body 次级说明、
// 44pt 高度强调色圆角胶囊主 CTA，完整保留 U01 VoiceOver 语义拆分与动态字号缩放。
static const CGFloat kHostEmptySymbolPointSize = 44.0;
static const CGFloat kHostEmptyStackSpacing = 12.0;
static const CGFloat kHostEmptyHorizontalInset = 32.0;
static const CGFloat kHostEmptySymbolTopInset = 8.0;

@interface HostEmptyStateView ()
- (void)_buildInterface;
- (void)_updateAccessibility;
- (void)_actionTapped;
@end

@implementation HostEmptyStateView {
    UIStackView *_stack;
    UIImageView *_symbolView;
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIButton *_actionButton;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self _buildInterface];
    }
    return self;
}

- (void)_buildInterface {
    self.backgroundColor = UIColor.clearColor;
    self.userInteractionEnabled = YES;

    _symbolView = [UIImageView new];
    _symbolView.contentMode = UIViewContentModeCenter;
    _symbolView.tintColor = [HostSecondaryText() colorWithAlphaComponent:0.85];
    _symbolView.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:kHostEmptySymbolPointSize
                                                                                               weight:UIImageSymbolWeightLight];
    _symbolView.translatesAutoresizingMaskIntoConstraints = NO;
    _symbolView.hidden = YES;

    _titleLabel = [UILabel new];
    _titleLabel.font = HostDesignRoundedFont(20.0, UIFontWeightBold, UIFontTextStyleTitle3);
    _titleLabel.adjustsFontForContentSizeCategory = YES;
    _titleLabel.textColor = HostText();
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 0;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.hidden = YES;

    _subtitleLabel = [UILabel new];
    _subtitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _subtitleLabel.adjustsFontForContentSizeCategory = YES;
    _subtitleLabel.textColor = HostSecondaryText();
    _subtitleLabel.textAlignment = NSTextAlignmentCenter;
    _subtitleLabel.numberOfLines = 0;
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _subtitleLabel.hidden = YES;

    _actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _actionButton.translatesAutoresizingMaskIntoConstraints = NO;
    _actionButton.hidden = YES;
    HostStylePillButton(_actionButton, YES);
    _actionButton.contentEdgeInsets = UIEdgeInsetsMake(11, 22, 11, 22);
    HostApplyContinuousCorners(_actionButton, 22.0);
    [_actionButton addTarget:self action:@selector(_actionTapped) forControlEvents:UIControlEventTouchUpInside];

    _stack = [UIStackView new];
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.alignment = UIStackViewAlignmentCenter;
    _stack.distribution = UIStackViewDistributionFill;
    _stack.spacing = kHostEmptyStackSpacing;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_stack];
    [_stack addArrangedSubview:_symbolView];
    [_stack addArrangedSubview:_titleLabel];
    [_stack addArrangedSubview:_subtitleLabel];
    [_stack addArrangedSubview:_actionButton];
    [_stack setCustomSpacing:18.0 afterView:_subtitleLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_stack.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [_stack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor
                                                         constant:kHostEmptyHorizontalInset],
        [_stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor
                                                        constant:-kHostEmptyHorizontalInset],
        [_symbolView.topAnchor constraintGreaterThanOrEqualToAnchor:_stack.topAnchor
                                                          constant:kHostEmptySymbolTopInset],
        [_actionButton.heightAnchor constraintGreaterThanOrEqualToConstant:kHostMinTouchTarget],
        [_stack.topAnchor constraintGreaterThanOrEqualToAnchor:self.layoutMarginsGuide.topAnchor],
    ]];
}

#pragma mark - Public setters

- (void)setTitle:(NSString *)title {
    _titleLabel.text = title;
    _titleLabel.hidden = !title.length;
    [self _updateAccessibility];
}

- (NSString *)title {
    return _titleLabel.text;
}

- (void)setSubtitle:(NSString *)subtitle {
    _subtitleLabel.text = subtitle;
    _subtitleLabel.hidden = !subtitle.length;
    [self _updateAccessibility];
}

- (NSString *)subtitle {
    return _subtitleLabel.text;
}

- (void)setSymbolName:(NSString *)symbolName {
    if (symbolName.length) {
        UIImage *image = [UIImage systemImageNamed:symbolName
                                     withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:kHostEmptySymbolPointSize
                                                                                                        weight:UIImageSymbolWeightLight]];
        _symbolView.image = image;
        _symbolView.accessibilityLabel = symbolName;
        _symbolView.hidden = NO;
    } else {
        _symbolView.image = nil;
        _symbolView.hidden = YES;
    }
}

- (NSString *)symbolName {
    return _symbolView.accessibilityLabel;
}

- (void)setActionTitle:(NSString *)actionTitle {
    [_actionButton setTitle:actionTitle forState:UIControlStateNormal];
    _actionButton.hidden = !actionTitle.length;
    [self _updateAccessibility];
}

- (NSString *)actionTitle {
    return [_actionButton titleForState:UIControlStateNormal];
}

- (void)setOnAction:(void (^)(void))onAction {
    _onAction = [onAction copy];
}

- (void)setAccessibilityIdentifier:(NSString *)accessibilityIdentifier {
    [super setAccessibilityIdentifier:accessibilityIdentifier];
    _actionButton.accessibilityIdentifier = accessibilityIdentifier.length ? [accessibilityIdentifier stringByAppendingString:@".action"] : nil;
}

#pragma mark - Factories

+ (instancetype)emptyStateViewWithTitle:(NSString *)title subtitle:(NSString *)subtitle symbol:(NSString *)symbol {
    return [self emptyStateViewWithTitle:title subtitle:subtitle symbol:symbol actionTitle:nil];
}

+ (instancetype)emptyStateViewWithTitle:(NSString *)title
                                 subtitle:(NSString *)subtitle
                                   symbol:(NSString *)symbol
                               actionTitle:(NSString *)actionTitle {
    HostEmptyStateView *view = [self new];
    view.title = title;
    view.subtitle = subtitle;
    view.symbolName = symbol;
    view.actionTitle = actionTitle;
    return view;
}

+ (UILabel *)placeholderLabelWithText:(NSString *)text {
    UILabel *label = [UILabel new];
    label.text = text ?: @"";
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = HostSecondaryText();
    label.isAccessibilityElement = YES;
    label.accessibilityLabel = text ?: @"";
    label.accessibilityTraits = UIAccessibilityTraitStaticText;
    return label;
}

#pragma mark - Actions / theme

- (void)_actionTapped {
    if (_actionButton.hidden || !_actionButton.enabled || !self.onAction) return;
    HostHapticImpactLight();
    self.onAction();
}

- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    _symbolView.tintColor = [HostSecondaryText() colorWithAlphaComponent:0.85];
    _titleLabel.textColor = HostText();
    _subtitleLabel.textColor = HostSecondaryText();
    HostStylePillButton(_actionButton, YES);
    _actionButton.contentEdgeInsets = UIEdgeInsetsMake(11, 22, 11, 22);
    HostApplyContinuousCorners(_actionButton, 22.0);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self reloadThemeAppearance];
    }
    if (previousTraitCollection && ![previousTraitCollection.preferredContentSizeCategory isEqualToString:self.traitCollection.preferredContentSizeCategory]) {
        [self setNeedsLayout];
    }
}

#pragma mark - Accessibility consolidation

- (void)_updateAccessibility {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (_titleLabel.text.length) [parts addObject:_titleLabel.text];
    if (_subtitleLabel.text.length) [parts addObject:_subtitleLabel.text];
    NSString *combined = [parts componentsJoinedByString:@"，"];
    self.isAccessibilityElement = NO;
    self.accessibilityTraits = UIAccessibilityTraitNone;
    self.accessibilityLabel = nil;
    self.accessibilityHint = nil;
    _symbolView.isAccessibilityElement = NO;
    _titleLabel.isAccessibilityElement = YES;
    _titleLabel.accessibilityLabel = combined.length ? combined : @"空状态";
    _titleLabel.accessibilityTraits = UIAccessibilityTraitStaticText;
    _subtitleLabel.isAccessibilityElement = NO;
    _actionButton.isAccessibilityElement = YES;
}

@end
