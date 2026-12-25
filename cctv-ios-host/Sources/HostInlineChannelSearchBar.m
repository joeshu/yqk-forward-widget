#import "HostInlineChannelSearchBar.h"
#import "HostTheme.h"

static NSString *const kHostChannelSearchHistoryKey = @"cctv.channelInlineSearchHistory.v1";

@interface HostInlineChannelSearchBar () <UITextFieldDelegate>
@property (nonatomic, strong) UIView *glassContainer;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UITextField *textField;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIScrollView *historyScroll;
@property (nonatomic, strong) UIStackView *historyStack;
@property (nonatomic, strong) NSTimer *debounceTimer;
@property (nonatomic, copy) NSArray<NSString *> *historyTerms;
- (void)reloadHistoryChips;
@end

@implementation HostInlineChannelSearchBar

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.clipsToBounds = YES;
        self.accessibilityIdentifier = @"channel.inline.searchbar";

        _glassContainer = [UIView new];
        HostStyleGlassCard(_glassContainer, 18.0);
        [self addSubview:_glassContainer];

        UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
        _iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass" withConfiguration:sym]];
        _iconView.tintColor = HostSecondaryText();
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        [_glassContainer addSubview:_iconView];

        _textField = [UITextField new];
        _textField.font = HostRoundedFont(14.5, UIFontWeightRegular, UIFontTextStyleSubheadline);
        _textField.adjustsFontForContentSizeCategory = YES;
        _textField.textColor = HostText();
        _textField.tintColor = HostAccent();
        _textField.placeholder = @"搜索频道名、台号或正在播的节目…";
        _textField.clearButtonMode = UITextFieldViewModeWhileEditing;
        _textField.returnKeyType = UIReturnKeySearch;
        _textField.autocorrectionType = UITextAutocorrectionTypeNo;
        _textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        _textField.delegate = self;
        _textField.accessibilityIdentifier = @"channel.inline.searchbar.field";
        [_textField addTarget:self action:@selector(handleTextChanged) forControlEvents:UIControlEventEditingChanged];
        [_glassContainer addSubview:_textField];

        _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_closeButton setTitle:@"完成" forState:UIControlStateNormal];
        _closeButton.titleLabel.font = HostRoundedFont(13.5, UIFontWeightSemibold, UIFontTextStyleFootnote);
        [_closeButton setTitleColor:HostAccent() forState:UIControlStateNormal];
        _closeButton.accessibilityIdentifier = @"channel.inline.searchbar.done";
        HostInstallPressFeedback(_closeButton);
        [_closeButton addTarget:self action:@selector(handleCloseTap) forControlEvents:UIControlEventTouchUpInside];
        [_glassContainer addSubview:_closeButton];

        _historyScroll = [UIScrollView new];
        _historyScroll.showsHorizontalScrollIndicator = NO;
        _historyScroll.showsVerticalScrollIndicator = NO;
        _historyScroll.contentInset = UIEdgeInsetsMake(0, 4, 0, 8);
        [self addSubview:_historyScroll];

        _historyStack = [UIStackView new];
        _historyStack.axis = UILayoutConstraintAxisHorizontal;
        _historyStack.alignment = UIStackViewAlignmentCenter;
        _historyStack.spacing = 6.0;
        [_historyScroll addSubview:_historyStack];

        [self reloadHistoryChips];
    }
    return self;
}

- (void)dealloc {
    [self.debounceTimer invalidate];
}

- (NSString *)currentQuery {
    return [self.textField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

- (void)setQueryText:(NSString *)query {
    self.textField.text = query ?: @"";
}

- (void)setPlaceholderText:(NSString *)placeholder {
    self.textField.placeholder = placeholder ?: @"搜索频道名、台号或正在播的节目…";
}

- (void)focusInput {
    [self reloadHistoryChips];
    [self.textField becomeFirstResponder];
}

- (void)dismissKeyboard {
    [self.textField resignFirstResponder];
}

- (void)handleTextChanged {
    [self.debounceTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.debounceTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:NO block:^(__unused NSTimer *t) {
        HostInlineChannelSearchBar *s = weakSelf;
        if (!s) return;
        if (s.onQueryChanged) s.onQueryChanged(s.currentQuery);
    }];
}

- (void)rememberQuery:(NSString *)query {
    NSString *trimmed = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length || trimmed.length > 64) return;
    NSArray *saved = [NSUserDefaults.standardUserDefaults arrayForKey:kHostChannelSearchHistoryKey];
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    [list addObject:trimmed];
    for (id item in saved) {
        if ([item isKindOfClass:NSString.class] && [item length] && ![list containsObject:item]) {
            [list addObject:item];
            if (list.count >= 6) break;
        }
    }
    [NSUserDefaults.standardUserDefaults setObject:list forKey:kHostChannelSearchHistoryKey];
    [self reloadHistoryChips];
}

- (void)reloadHistoryChips {
    NSArray *saved = [NSUserDefaults.standardUserDefaults arrayForKey:kHostChannelSearchHistoryKey];
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (id item in saved) {
        if ([item isKindOfClass:NSString.class] && [item length]) [clean addObject:item];
        if (clean.count >= 6) break;
    }
    self.historyTerms = clean.copy;
    for (UIView *v in self.historyStack.arrangedSubviews.copy) {
        [self.historyStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    self.historyScroll.hidden = (clean.count == 0);
    UIFont *font = HostRoundedFont(11.5, UIFontWeightMedium, UIFontTextStyleCaption1);
    for (NSUInteger i = 0; i < clean.count; i++) {
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeSystem];
        chip.tag = (NSInteger)i;
        [chip setTitle:clean[i] forState:UIControlStateNormal];
        chip.titleLabel.font = font;
        [chip setTitleColor:HostSecondaryText() forState:UIControlStateNormal];
        chip.backgroundColor = [HostRaisedSurface() colorWithAlphaComponent:0.7];
        chip.layer.cornerRadius = 11.0;
        chip.layer.cornerCurve = kCACornerCurveContinuous;
        chip.contentEdgeInsets = UIEdgeInsetsMake(3.0, 9.0, 3.0, 9.0);
        HostInstallPressFeedback(chip);
        [chip addTarget:self action:@selector(handleHistoryChipTap:) forControlEvents:UIControlEventTouchUpInside];
        [self.historyStack addArrangedSubview:chip];
    }
    [self setNeedsLayout];
}

- (void)handleHistoryChipTap:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.historyTerms.count) return;
    HostHapticSelection();
    NSString *term = self.historyTerms[(NSUInteger)idx];
    self.textField.text = term;
    [self.debounceTimer invalidate];
    if (self.onQueryChanged) self.onQueryChanged(term);
}

- (void)handleCloseTap {
    [self.debounceTimer invalidate];
    NSString *q = self.currentQuery;
    if (q.length) [self rememberQuery:q];
    [self dismissKeyboard];
    if (self.onQueryChanged) self.onQueryChanged(q);
    if (self.onDismissRequested) self.onDismissRequested();
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self.debounceTimer invalidate];
    NSString *q = self.currentQuery;
    if (q.length) [self rememberQuery:q];
    if (self.onQueryChanged) self.onQueryChanged(q);
    [textField resignFirstResponder];
    return YES;
}

- (CGFloat)preferredHeight {
    return self.historyTerms.count > 0 ? 72.0 : 44.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat boxH = 40.0;
    self.glassContainer.frame = CGRectMake(0, 2.0, w, boxH);
    self.iconView.frame = CGRectMake(12.0, (boxH - 18.0) / 2.0, 18.0, 18.0);
    CGFloat doneW = 48.0;
    self.closeButton.frame = CGRectMake(MAX(0, w - doneW - 6.0), 0, doneW, boxH);
    self.textField.frame = CGRectMake(36.0, 0, MAX(0, w - 36.0 - doneW - 10.0), boxH);
    if (!self.historyScroll.hidden) {
        CGFloat hy = boxH + 6.0;
        CGFloat hh = 24.0;
        self.historyScroll.frame = CGRectMake(0, hy, w, hh);
        CGSize hs = [self.historyStack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
        CGFloat hsw = MAX(hs.width, 1.0);
        self.historyStack.frame = CGRectMake(0, 0, hsw, hh);
        self.historyScroll.contentSize = CGSizeMake(hsw, hh);
    }
}

- (void)reloadThemeAppearance {
    HostStyleGlassCard(self.glassContainer, 18.0);
    self.iconView.tintColor = HostSecondaryText();
    self.textField.textColor = HostText();
    self.textField.tintColor = HostAccent();
    [self.closeButton setTitleColor:HostAccent() forState:UIControlStateNormal];
    [self reloadHistoryChips];
}

@end
