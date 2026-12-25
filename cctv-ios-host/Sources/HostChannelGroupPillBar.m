#import "HostChannelGroupPillBar.h"
#import "HostTheme.h"

@interface HostChannelGroupPillBar ()
@property (nonatomic, strong) UIScrollView *groupScroll;
@property (nonatomic, strong) UIStackView *groupStack;
@property (nonatomic, strong) UIButton *allGroupsButton;
@property (nonatomic, strong) UIScrollView *filterScroll;
@property (nonatomic, strong) UIStackView *filterStack;
@property (nonatomic, copy) NSArray<NSString *> *groups;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *counts;
@property (nonatomic, copy) NSString *selectedTitle;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *activeFilters;
- (void)refreshButtonStyles;
- (void)scrollSelectedIntoViewAnimated:(BOOL)animated;
@end

@implementation HostChannelGroupPillBar

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.clipsToBounds = YES;
        self.accessibilityIdentifier = @"channel.group.pillbar";

        _groupScroll = [UIScrollView new];
        _groupScroll.showsHorizontalScrollIndicator = NO;
        _groupScroll.showsVerticalScrollIndicator = NO;
        _groupScroll.alwaysBounceHorizontal = YES;
        _groupScroll.contentInset = UIEdgeInsetsMake(0, 4, 0, 8);
        [self addSubview:_groupScroll];

        _groupStack = [UIStackView new];
        _groupStack.axis = UILayoutConstraintAxisHorizontal;
        _groupStack.alignment = UIStackViewAlignmentCenter;
        _groupStack.spacing = 6.0;
        [_groupScroll addSubview:_groupStack];

        _allGroupsButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIFontWeightSemibold];
        [_allGroupsButton setImage:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle" withConfiguration:sym] forState:UIControlStateNormal];
        _allGroupsButton.accessibilityLabel = @"全部分组";
        _allGroupsButton.accessibilityIdentifier = @"channel.group.all-button";
        _allGroupsButton.tintColor = HostSecondaryText();
        HostInstallPressFeedback(_allGroupsButton);
        [_allGroupsButton addTarget:self action:@selector(handleAllGroupsTap) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_allGroupsButton];

        _filterScroll = [UIScrollView new];
        _filterScroll.showsHorizontalScrollIndicator = NO;
        _filterScroll.showsVerticalScrollIndicator = NO;
        _filterScroll.hidden = YES;
        _filterScroll.contentInset = UIEdgeInsetsMake(0, 4, 0, 8);
        _filterScroll.accessibilityIdentifier = @"channel.active-filters.strip";
        [self addSubview:_filterScroll];

        _filterStack = [UIStackView new];
        _filterStack.axis = UILayoutConstraintAxisHorizontal;
        _filterStack.alignment = UIStackViewAlignmentCenter;
        _filterStack.spacing = 6.0;
        [_filterScroll addSubview:_filterStack];

        _groups = @[];
        _activeFilters = @[];
    }
    return self;
}

- (void)handleAllGroupsTap {
    HostHapticSelection();
    if (self.onOpenAllGroups) self.onOpenAllGroups();
}

- (void)handleGroupButtonTap:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.groups.count) return;
    HostHapticSelection();
    NSString *title = self.groups[(NSUInteger)idx];
    self.selectedTitle = title;
    [self refreshButtonStyles];
    [self scrollSelectedIntoViewAnimated:YES];
    if (self.onSelectGroup) self.onSelectGroup(title, idx);
}

- (void)handleFilterClearTap:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.activeFilters.count) return;
    HostHapticSelection();
    NSString *key = self.activeFilters[(NSUInteger)idx][@"key"];
    if (key.length && self.onClearFilterTag) self.onClearFilterTag(key);
}

- (void)updateGroups:(NSArray<NSString *> *)groups
              counts:(nullable NSDictionary<NSString *, NSNumber *> *)counts
       selectedTitle:(NSString *)selectedTitle {
    NSArray<NSString *> *nextGroups = groups ?: @[];
    NSDictionary<NSString *, NSNumber *> *nextCounts = counts ?: @{};
    NSString *nextSel = selectedTitle ?: (nextGroups.firstObject ?: @"全部");

    BOOL structureChanged = ![self.groups isEqualToArray:nextGroups] || ![self.counts isEqualToDictionary:nextCounts];
    self.groups = nextGroups;
    self.counts = nextCounts;
    self.selectedTitle = nextSel;

    if (structureChanged) {
        for (UIView *v in self.groupStack.arrangedSubviews.copy) {
            [self.groupStack removeArrangedSubview:v];
            [v removeFromSuperview];
        }
        UIFont *font = HostRoundedFont(12.5, UIFontWeightSemibold, UIFontTextStyleFootnote);
        for (NSUInteger i = 0; i < nextGroups.count; i++) {
            NSString *g = nextGroups[i];
            NSNumber *cnt = nextCounts[g];
            NSString *label = (cnt && cnt.integerValue > 0) ? [NSString stringWithFormat:@"%@ %ld", g, (long)cnt.integerValue] : g;
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            btn.tag = (NSInteger)i;
            [btn setTitle:label forState:UIControlStateNormal];
            btn.titleLabel.font = font;
            btn.titleLabel.adjustsFontForContentSizeCategory = YES;
            btn.contentEdgeInsets = UIEdgeInsetsMake(5.0, 11.0, 5.0, 11.0);
            btn.layer.cornerRadius = 14.0;
            btn.layer.cornerCurve = kCACornerCurveContinuous;
            btn.accessibilityIdentifier = [@"channel.group.pill." stringByAppendingString:g];
            HostInstallPressFeedback(btn);
            [btn addTarget:self action:@selector(handleGroupButtonTap:) forControlEvents:UIControlEventTouchUpInside];
            [self.groupStack addArrangedSubview:btn];
        }
    }
    [self refreshButtonStyles];
    [self setNeedsLayout];
    [self scrollSelectedIntoViewAnimated:NO];
}

- (void)refreshButtonStyles {
    for (UIView *v in self.groupStack.arrangedSubviews) {
        if (![v isKindOfClass:UIButton.class]) continue;
        UIButton *btn = (UIButton *)v;
        NSInteger idx = btn.tag;
        NSString *g = (idx >= 0 && idx < (NSInteger)self.groups.count) ? self.groups[(NSUInteger)idx] : @"";
        BOOL selected = [g isEqualToString:self.selectedTitle];
        btn.backgroundColor = selected ? HostAccentFill() : [HostRaisedSurface() colorWithAlphaComponent:0.55];
        [btn setTitleColor:(selected ? HostOnAccent() : HostText()) forState:UIControlStateNormal];
        btn.layer.borderWidth = selected ? 0.0 : 0.5;
        HostSetLayerBorderColor(btn, HostHairline());
    }
}

- (void)updateActiveFilters:(NSArray<NSDictionary<NSString *, NSString *> *> *)filters {
    NSArray<NSDictionary<NSString *, NSString *> *> *next = filters ?: @[];
    if ([self.activeFilters isEqualToArray:next]) return;
    self.activeFilters = next;
    for (UIView *v in self.filterStack.arrangedSubviews.copy) {
        [self.filterStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    self.filterScroll.hidden = (next.count == 0);
    UIFont *font = HostRoundedFont(11.5, UIFontWeightSemibold, UIFontTextStyleCaption1);
    UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration configurationWithPointSize:10 weight:UIFontWeightBold];
    for (NSUInteger i = 0; i < next.count; i++) {
        NSDictionary<NSString *, NSString *> *item = next[i];
        NSString *title = item[@"title"] ?: @"";
        if (!title.length) continue;
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeSystem];
        chip.tag = (NSInteger)i;
        [chip setTitle:[title stringByAppendingString:@" "] forState:UIControlStateNormal];
        [chip setImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:sym] forState:UIControlStateNormal];
        chip.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
        chip.titleLabel.font = font;
        chip.titleLabel.adjustsFontForContentSizeCategory = YES;
        chip.tintColor = HostAccent();
        [chip setTitleColor:HostAccent() forState:UIControlStateNormal];
        chip.backgroundColor = [HostAccent() colorWithAlphaComponent:0.13];
        chip.layer.cornerRadius = 11.0;
        chip.layer.cornerCurve = kCACornerCurveContinuous;
        chip.contentEdgeInsets = UIEdgeInsetsMake(3.0, 9.0, 3.0, 8.0);
        chip.accessibilityIdentifier = [@"channel.filter.chip." stringByAppendingString:(item[@"key"] ?: @"")];
        HostInstallPressFeedback(chip);
        [chip addTarget:self action:@selector(handleFilterClearTap:) forControlEvents:UIControlEventTouchUpInside];
        [self.filterStack addArrangedSubview:chip];
    }
    [self setNeedsLayout];
}

- (CGFloat)preferredHeightForWidth:(CGFloat)width {
    UIFont *font = HostRoundedFont(12.5, UIFontWeightSemibold, UIFontTextStyleFootnote);
    CGFloat rowH = MAX(34.0, ceil(font.lineHeight) + 14.0);
    if (self.activeFilters.count > 0) {
        return rowH + 28.0;
    }
    return rowH;
}

- (void)scrollSelectedIntoViewAnimated:(BOOL)animated {
    for (UIView *v in self.groupStack.arrangedSubviews) {
        if (![v isKindOfClass:UIButton.class]) continue;
        NSInteger idx = v.tag;
        if (idx >= 0 && idx < (NSInteger)self.groups.count && [self.groups[(NSUInteger)idx] isEqualToString:self.selectedTitle]) {
            CGRect r = [self.groupStack convertRect:v.frame toView:self.groupScroll];
            if (CGRectGetWidth(r) > 0 && CGRectGetWidth(self.groupScroll.bounds) > 0) {
                [self.groupScroll scrollRectToVisible:CGRectInset(r, -16, 0) animated:animated];
            }
            break;
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds);
    UIFont *font = HostRoundedFont(12.5, UIFontWeightSemibold, UIFontTextStyleFootnote);
    CGFloat rowH = MAX(34.0, ceil(font.lineHeight) + 14.0);
    CGFloat btnW = 34.0;

    self.allGroupsButton.frame = CGRectMake(MAX(0, w - btnW - 2.0), 0, btnW, rowH);
    self.groupScroll.frame = CGRectMake(0, 0, MAX(0, w - btnW - 4.0), rowH);
    CGSize groupSize = [self.groupStack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    CGFloat gsW = MAX(groupSize.width, 1.0);
    self.groupStack.frame = CGRectMake(0, 0, gsW, rowH);
    self.groupScroll.contentSize = CGSizeMake(gsW, rowH);

    if (!self.filterScroll.hidden) {
        CGFloat fy = rowH + 2.0;
        CGFloat fh = 24.0;
        self.filterScroll.frame = CGRectMake(0, fy, w, fh);
        CGSize filterSize = [self.filterStack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
        CGFloat fsW = MAX(filterSize.width, 1.0);
        self.filterStack.frame = CGRectMake(0, 0, fsW, fh);
        self.filterScroll.contentSize = CGSizeMake(fsW, fh);
    }
}

- (void)reloadThemeAppearance {
    self.allGroupsButton.tintColor = HostSecondaryText();
    [self refreshButtonStyles];
    for (UIView *v in self.filterStack.arrangedSubviews) {
        if (![v isKindOfClass:UIButton.class]) continue;
        UIButton *chip = (UIButton *)v;
        chip.tintColor = HostAccent();
        [chip setTitleColor:HostAccent() forState:UIControlStateNormal];
        chip.backgroundColor = [HostAccent() colorWithAlphaComponent:0.13];
    }
}

@end
