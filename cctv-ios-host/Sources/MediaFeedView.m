#import "HostLibraryStore.h"
#import "HostGlassBackdropView.h"
#import "MediaFeedView.h"
#import "HostTheme.h"
#import "HostImageLoader.h"
#import "RuntimeDiagnostics.h"
#import <QuartzCore/QuartzCore.h>
#import <math.h>

static NSString *MediaFeedString(id value) { return [value isKindOfClass:NSString.class]?value:@""; }
static NSArray *MediaFeedItems(NSDictionary *section) { return [section[@"items"] isKindOfClass:NSArray.class]?section[@"items"]:@[]; }
static void MediaFeedLoadPosterWithRetry(NSString *url, UIImageView *imageView, NSUInteger retriesRemaining) {
    if(!url.length||!imageView)return;
    __weak UIImageView *weakImageView=imageView;
    __block BOOL synchronous=YES;
    [HostImageLoader.shared loadPosterURL:url intoImageView:imageView completion:^(BOOL succeeded,NSTimeInterval retryAfter){
        if(succeeded && !synchronous && weakImageView.window && !UIAccessibilityIsReduceMotionEnabled()){
            CATransition *fade=[CATransition animation];fade.type=kCATransitionFade;fade.duration=.18;
            [weakImageView.layer addAnimation:fade forKey:@"posterFade"];
        }
        if(succeeded||!retriesRemaining||retryAfter<=0)return;
        NSTimeInterval delay=MIN(120.0,MAX(1.0,retryAfter+0.25));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
            UIImageView *current=weakImageView;
            if(!current||!current.window||![current.accessibilityIdentifier isEqualToString:url])return;
            MediaFeedLoadPosterWithRetry(url,current,retriesRemaining-1);
        });
    }];
    synchronous=NO;
}

static NSString *FeedLibraryKey(NSString *source,NSString *provider,NSString *item) {
    if(!source.length || !item.length)return @"";
    return [NSString stringWithFormat:@"%lu:%@%lu:%@%lu:%@",(unsigned long)source.length,source,
        (unsigned long)provider.length,provider?:@"",(unsigned long)item.length,item];
}
static NSString *FeedItemKey(NSDictionary *section,NSDictionary *item) {
    return FeedLibraryKey(MediaFeedString(section[@"sourceID"]),MediaFeedString(section[@"providerID"]),[item[@"id"] description]);
}

@interface MediaFeedPosterCell : UICollectionViewCell
@property(nonatomic,strong) UIImageView *poster;
@property(nonatomic,strong) UILabel *nameLabel;
@property(nonatomic,strong) UILabel *detailLabel;
@property(nonatomic,strong) UILabel *badgeLabel;
@property(nonatomic,strong) CAGradientLayer *posterScrim;
@property(nonatomic,strong) UIImageView *heart;
@property(nonatomic,strong) UIView *watchLine;
@property(nonatomic) CGFloat watched;
- (void)configureItem:(NSDictionary *)item;
@end
@implementation MediaFeedPosterCell
- (instancetype)initWithFrame:(CGRect)frame {
    if((self=[super initWithFrame:frame])){
        self.poster=[UIImageView new];self.poster.contentMode=UIViewContentModeScaleAspectFill;self.poster.clipsToBounds=YES;self.poster.backgroundColor=HostNeutralSurface();self.poster.layer.cornerRadius=14;self.poster.layer.cornerCurve=kCACornerCurveContinuous;self.poster.layer.borderWidth=0.6;HostSetLayerBorderColor(self.poster,HostBorder());self.poster.layer.drawsAsynchronously=YES;[self.contentView addSubview:self.poster];
        self.nameLabel=[UILabel new];self.nameLabel.font=HostRoundedFont(16,UIFontWeightSemibold,UIFontTextStyleSubheadline);self.nameLabel.adjustsFontForContentSizeCategory=YES;self.nameLabel.textColor=HostText();self.nameLabel.textAlignment=NSTextAlignmentCenter;self.nameLabel.numberOfLines=2;self.nameLabel.lineBreakMode=NSLineBreakByTruncatingTail;[self.contentView addSubview:self.nameLabel];
        self.detailLabel=[UILabel new];self.detailLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];self.detailLabel.adjustsFontForContentSizeCategory=YES;self.detailLabel.textColor=HostSecondaryText();self.detailLabel.lineBreakMode=NSLineBreakByTruncatingTail;[self.contentView addSubview:self.detailLabel];
        self.posterScrim=[CAGradientLayer layer];self.posterScrim.colors=@[(id)UIColor.clearColor.CGColor,(id)[UIColor colorWithWhite:0 alpha:0.42].CGColor,(id)[UIColor colorWithWhite:0 alpha:0.9].CGColor];self.posterScrim.locations=@[@0.0,@0.55,@1.0];[self.poster.layer addSublayer:self.posterScrim];
        self.badgeLabel=[UILabel new];self.badgeLabel.font=HostMonospacedDigitFont(12,UIFontWeightSemibold,UIFontTextStyleCaption2);self.badgeLabel.textColor=UIColor.whiteColor;self.badgeLabel.backgroundColor=UIAccessibilityIsReduceTransparencyEnabled()?UIColor.blackColor:UIColor.clearColor;self.badgeLabel.adjustsFontForContentSizeCategory=YES;self.badgeLabel.textAlignment=NSTextAlignmentCenter;self.badgeLabel.layer.cornerRadius=8;self.badgeLabel.layer.cornerCurve=kCACornerCurveContinuous;self.badgeLabel.layer.borderWidth=0;self.badgeLabel.layer.borderColor=[UIColor colorWithWhite:1 alpha:0.22].CGColor;self.badgeLabel.clipsToBounds=YES;[self.poster addSubview:self.badgeLabel];
        self.heart=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"heart.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold]]];
        self.heart.contentMode=UIViewContentModeCenter;
        self.heart.tintColor=UIColor.whiteColor;
        self.heart.backgroundColor=[UIColor.blackColor colorWithAlphaComponent:.55];
        self.heart.layer.cornerRadius=13;
        self.heart.clipsToBounds=YES;
        [self.poster addSubview:self.heart];
        self.watchLine=[UIView new];
        self.watchLine.backgroundColor=HostAccent();
        self.watchLine.layer.cornerRadius=1.5;
        [self.poster addSubview:self.watchLine];
        self.isAccessibilityElement=YES;self.accessibilityTraits=UIAccessibilityTraitButton;
    }return self;
}
- (void)prepareForReuse {[super prepareForReuse];self.transform=CGAffineTransformIdentity;self.poster.alpha=1.0;[self.poster.layer removeAnimationForKey:@"posterFade"];self.poster.accessibilityIdentifier=nil;self.poster.image=nil;self.heart.hidden=YES;self.watched=0;self.nameLabel.text=nil;self.detailLabel.text=nil;self.badgeLabel.text=nil;self.accessibilityLabel=nil;self.accessibilityIdentifier=nil;}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if(UIAccessibilityIsReduceMotionEnabled()){
        self.transform=CGAffineTransformIdentity;
        self.poster.alpha=highlighted?0.82:1.0;
        return;
    }
    [UIView animateWithDuration:highlighted?0.10:0.26 delay:0 usingSpringWithDamping:0.74 initialSpringVelocity:0.3 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{
        self.transform=highlighted?CGAffineTransformMakeScale(0.965,0.965):CGAffineTransformIdentity;
        self.poster.alpha=highlighted?0.92:1.0;
    } completion:nil];
}
- (void)configureItem:(NSDictionary *)item {
    self.poster.backgroundColor=HostNeutralSurface();HostSetLayerBorderColor(self.poster,HostBorder());
    self.nameLabel.textColor=HostText();self.detailLabel.textColor=HostSecondaryText();
    id dirVal=item[@"directory"];BOOL directory=[dirVal respondsToSelector:@selector(boolValue)]&&[dirVal boolValue];self.poster.accessibilityIdentifier=nil;self.poster.image=[UIImage systemImageNamed:directory?@"folder.fill":@"film"];self.poster.contentMode=UIViewContentModeCenter;self.poster.tintColor=HostSecondaryText();
    self.nameLabel.text=MediaFeedString(item[@"name"]).length?item[@"name"]:@"影片";
    NSString *remarks=MediaFeedString(item[@"remarks"]),*subtitle=MediaFeedString(item[@"feedSubtitle"]);
    NSString *badgeText=remarks;
    if([remarks containsString:@" · "]&&!subtitle.length){NSArray<NSString *> *parts=[remarks componentsSeparatedByString:@" · "];badgeText=parts.firstObject?:remarks;subtitle=[[parts subarrayWithRange:NSMakeRange(1,parts.count-1)] componentsJoinedByString:@" · "];}
    NSString *candidateDetail=subtitle.length?subtitle:(MediaFeedString(item[@"type"]).length?item[@"type"]:(MediaFeedString(item[@"year"]).length?item[@"year"]:MediaFeedString(item[@"area"])));
    if([candidateDetail isEqualToString:badgeText])candidateDetail=@"";
    self.detailLabel.textAlignment=NSTextAlignmentCenter;self.detailLabel.text=candidateDetail;self.detailLabel.hidden=!candidateDetail.length;
    self.badgeLabel.text=directory?@"文件夹":badgeText;self.badgeLabel.hidden=directory?NO:!badgeText.length;
    NSString *poster=MediaFeedString(item[@"poster"]);if(!directory&&poster.length)MediaFeedLoadPosterWithRetry(poster,self.poster,1);
    self.accessibilityLabel=[@[self.nameLabel.text?:@"",remarks,self.detailLabel.text?:@""] componentsJoinedByString:@"，"];self.accessibilityHint=directory?@"打开文件夹":@"打开影片详情";[self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];CGFloat width=CGRectGetWidth(self.contentView.bounds),height=CGRectGetHeight(self.contentView.bounds);CGFloat titleHeight=ceil(self.nameLabel.font.lineHeight)*2,detailHeight=ceil(self.detailLabel.font.lineHeight);CGFloat posterHeight=MIN(width*1.5,MAX(44,height-titleHeight-detailHeight-12));
    CGSize fittedName=[self.nameLabel sizeThatFits:CGSizeMake(MAX(0,width-2),titleHeight)];CGFloat actualTitleH=MIN(titleHeight,MAX(ceil(self.nameLabel.font.lineHeight),ceil(fittedName.height)));
    self.heart.frame=CGRectMake(MAX(0,width-33),7,26,26);
    self.watchLine.frame=CGRectMake(12,posterHeight-5,MAX(0,width-24)*self.watched,3);
    self.poster.frame=CGRectMake(0,0,width,posterHeight);[CATransaction begin];[CATransaction setDisableActions:YES];CGFloat scrimHeight=MIN(posterHeight,MAX(64,ceil(self.badgeLabel.font.lineHeight)*3));self.posterScrim.frame=CGRectMake(0,posterHeight-scrimHeight,width,scrimHeight);self.posterScrim.hidden=self.badgeLabel.hidden;[CATransaction commit];self.nameLabel.frame=CGRectMake(1,posterHeight+7,MAX(0,width-2),actualTitleH);self.detailLabel.frame=CGRectMake(1,posterHeight+9+actualTitleH,MAX(0,width-2),detailHeight);
    CGFloat badgeHeight=MIN(posterHeight-12,MAX(21,ceil(self.badgeLabel.font.lineHeight)+6));
    CGSize badge=[self.badgeLabel sizeThatFits:CGSizeMake(MAX(0,width-12),badgeHeight)];
    CGFloat badgeWidth=MIN(MAX(0,width-12),ceil(badge.width)+12);
    self.badgeLabel.layer.cornerRadius=MIN(11,badgeHeight/2);
    self.badgeLabel.frame=CGRectMake(floor((width-badgeWidth)/2),posterHeight-badgeHeight-(self.watched>0?10:5),badgeWidth,badgeHeight);
}
@end

@interface MediaFeedSkeletonCell : UICollectionViewCell
@property(nonatomic,strong) UIView *art;
@property(nonatomic,strong) UIView *line;
@property(nonatomic,strong) UIView *smallLine;
@end
@implementation MediaFeedSkeletonCell
- (instancetype)initWithFrame:(CGRect)frame {if((self=[super initWithFrame:frame])){self.art=[UIView new];self.line=[UIView new];self.smallLine=[UIView new];for(UIView *view in @[self.art,self.line,self.smallLine]){view.backgroundColor=HostNeutralSurface();view.layer.cornerRadius=view==self.art?14:4;view.layer.cornerCurve=kCACornerCurveContinuous;[self.contentView addSubview:view];}self.isAccessibilityElement=YES;self.accessibilityLabel=@"影片加载中";self.accessibilityIdentifier=@"media-feed-skeleton";}return self;}
- (void)updateSkeletonPulse {
    [self.contentView.layer removeAnimationForKey:@"media.skeleton.pulse"];
    if(!self.window||UIAccessibilityIsReduceMotionEnabled()){self.contentView.alpha=1.0;return;}
    CABasicAnimation *pulse=[CABasicAnimation animationWithKeyPath:@"opacity"];
    pulse.fromValue=@(1.0);pulse.toValue=@(0.55);pulse.duration=0.9;pulse.autoreverses=YES;pulse.repeatCount=HUGE_VALF;pulse.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.contentView.layer addAnimation:pulse forKey:@"media.skeleton.pulse"];
}
- (void)didMoveToWindow {[super didMoveToWindow];[self updateSkeletonPulse];}
- (void)prepareForReuse {[super prepareForReuse];[self.contentView.layer removeAnimationForKey:@"media.skeleton.pulse"];self.contentView.alpha=1.0;}
- (void)layoutSubviews {[super layoutSubviews];for(UIView *view in @[self.art,self.line,self.smallLine])view.backgroundColor=HostNeutralSurface();CGFloat width=CGRectGetWidth(self.bounds),art=MIN(width*1.5,MAX(0,CGRectGetHeight(self.bounds)-46));self.art.frame=CGRectMake(0,0,width,art);self.line.frame=CGRectMake(1,art+9,width*.84,12);self.smallLine.frame=CGRectMake(1,art+29,width*.55,8);}
@end

@interface MediaFeedStatusCell : UICollectionViewCell
@property(nonatomic,strong) UILabel *titleLabel;
@property(nonatomic,strong) UILabel *subtitleLabel;
@property(nonatomic,strong) UIButton *actionButton;
@property(nonatomic,strong) UIActivityIndicatorView *spinner;
@property(nonatomic,copy) dispatch_block_t onAction;
- (void)configureSection:(NSDictionary *)section;
@end
@implementation MediaFeedStatusCell
- (instancetype)initWithFrame:(CGRect)frame {if((self=[super initWithFrame:frame])){
    HostStyleGlassCard(self.contentView,18);self.contentView.layer.borderWidth=0.6;HostSetLayerBorderColor(self.contentView,HostBorder());
    self.titleLabel=[UILabel new];self.titleLabel.textColor=HostText();self.titleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];self.titleLabel.adjustsFontForContentSizeCategory=YES;self.titleLabel.numberOfLines=0;
    self.subtitleLabel=[UILabel new];self.subtitleLabel.textColor=HostSecondaryText();self.subtitleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];self.subtitleLabel.adjustsFontForContentSizeCategory=YES;self.subtitleLabel.numberOfLines=0;
    self.actionButton=[UIButton buttonWithType:UIButtonTypeSystem];HostStylePillButton(self.actionButton,NO);self.actionButton.titleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];self.actionButton.titleLabel.adjustsFontForContentSizeCategory=YES;[self.actionButton addTarget:self action:@selector(performAction) forControlEvents:UIControlEventTouchUpInside];HostInstallPressFeedback(self.actionButton);
    self.spinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];self.spinner.hidesWhenStopped=YES;
    UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:@[self.spinner,self.titleLabel,self.subtitleLabel,self.actionButton]];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=8;stack.translatesAutoresizingMaskIntoConstraints=NO;[self.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[[stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],[stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16],[stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:16],[stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-16],[self.actionButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]]];
}return self;}
- (void)prepareForReuse {[super prepareForReuse];self.onAction=nil;[self.spinner stopAnimating];}
- (void)configureSection:(NSDictionary *)section {HostStyleGlassCard(self.contentView,18);self.titleLabel.textColor=HostText();self.subtitleLabel.textColor=HostSecondaryText();HostStylePillButton(self.actionButton,NO);self.actionButton.titleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];self.actionButton.titleLabel.adjustsFontForContentSizeCategory=YES;self.titleLabel.text=MediaFeedString(section[@"title"]);self.subtitleLabel.text=MediaFeedString(section[@"subtitle"]);self.subtitleLabel.hidden=!self.subtitleLabel.text.length;NSString *action=MediaFeedString(section[@"actionTitle"]);[self.actionButton setTitle:action forState:UIControlStateNormal];self.actionButton.hidden=!action.length;if([section[@"loading"] boolValue])[self.spinner startAnimating];else[self.spinner stopAnimating];self.accessibilityIdentifier=MediaFeedString(section[@"id"]);}
- (void)performAction {if(self.onAction)self.onAction();}
@end

@interface MediaFeedHeader : UICollectionReusableView
@property(nonatomic,strong) UIView *accentBar;
@property(nonatomic,strong) UILabel *titleLabel;
@property(nonatomic,strong) UIButton *actionButton;
@property(nonatomic,copy) dispatch_block_t onAction;
@end


@implementation MediaFeedHeader
- (instancetype)initWithFrame:(CGRect)frame {
    if((self=[super initWithFrame:frame])){
        self.accentBar=[UIView new];
        self.accentBar.backgroundColor=HostAccent();
        self.accentBar.layer.cornerRadius=1.75;
        self.accentBar.translatesAutoresizingMaskIntoConstraints=NO;
        [self addSubview:self.accentBar];
        self.titleLabel=[UILabel new];
        self.titleLabel.textColor=HostText();
        self.titleLabel.font=[[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline] scaledFontForFont:[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold]];
        self.titleLabel.adjustsFontForContentSizeCategory=YES;
        self.titleLabel.numberOfLines=0;
        self.titleLabel.accessibilityTraits=UIAccessibilityTraitHeader;
        self.actionButton=[UIButton buttonWithType:UIButtonTypeSystem];
        self.actionButton.titleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        self.actionButton.titleLabel.adjustsFontForContentSizeCategory=YES;
        self.actionButton.tintColor=HostSecondaryText();
        [self.actionButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [self.actionButton addTarget:self action:@selector(performAction) forControlEvents:UIControlEventTouchUpInside];
        UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel,self.actionButton]];
        stack.axis=UILayoutConstraintAxisHorizontal;
        stack.alignment=UIStackViewAlignmentCenter;
        stack.spacing=10;
        stack.translatesAutoresizingMaskIntoConstraints=NO;
        [self addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [self.accentBar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [self.accentBar.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [self.accentBar.widthAnchor constraintEqualToConstant:3.5],
            [self.accentBar.heightAnchor constraintEqualToConstant:16],
            [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
            [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:6],
            [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-6],
            [self.actionButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]
        ]];
    }
    return self;
}
- (void)prepareForReuse {[super prepareForReuse];self.onAction=nil;self.titleLabel.text=nil;self.actionButton.hidden=YES;}
- (void)performAction {if(self.onAction)self.onAction();}
@end

@interface MediaFeedHeroCell : UICollectionViewCell <UIGestureRecognizerDelegate>
@property(nonatomic,strong) UIImageView *poster;
@property(nonatomic,strong) CAGradientLayer *fade;
@property(nonatomic,strong) UILabel *heroBadgeLabel;
@property(nonatomic,strong) UIVisualEffectView *playHintPillGlass;
@property(nonatomic,strong) UILabel *playHintPill;
@property(nonatomic,strong) UILabel *nameLabel;
@property(nonatomic,strong) UILabel *detailLabel;
@property(nonatomic,strong) UIPageControl *pages;
@property(nonatomic,copy) NSArray<NSDictionary *> *items;
@property(nonatomic) NSUInteger page;
@property(nonatomic) BOOL feedVisible;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic,copy) void (^onSelect)(NSDictionary *item);
- (void)configureItems:(NSArray *)items;
- (void)updateTimer;
- (BOOL)canAnimate;
@end
@interface MediaFeedHeroCell ()
- (void)displayCurrent:(BOOL)animated;
@end

@implementation MediaFeedHeroCell
- (instancetype)initWithFrame:(CGRect)frame {if((self=[super initWithFrame:frame])){
    self.clipsToBounds=YES;self.contentView.backgroundColor=HostBackground();self.poster=[HostCinemaArtworkView new];self.poster.clipsToBounds=YES;self.poster.contentMode=UIViewContentModeScaleAspectFill;[self.contentView addSubview:self.poster];
    self.fade=[CAGradientLayer layer];self.fade.colors=@[(id)UIColor.clearColor.CGColor,(id)[UIColor colorWithWhite:0 alpha:.55].CGColor,(id)[UIColor colorWithWhite:0 alpha:.9].CGColor];self.fade.locations=@[@0,@.54,@1];[self.contentView.layer addSublayer:self.fade];
    self.heroBadgeLabel=[UILabel new];self.heroBadgeLabel.font=HostRoundedFont(12,UIFontWeightBold,UIFontTextStyleCaption2);self.heroBadgeLabel.adjustsFontForContentSizeCategory=YES;self.heroBadgeLabel.textColor=HostOnAccent();self.heroBadgeLabel.backgroundColor=[HostAccent() colorWithAlphaComponent:0.94];self.heroBadgeLabel.textAlignment=NSTextAlignmentCenter;self.heroBadgeLabel.layer.cornerRadius=10;self.heroBadgeLabel.layer.cornerCurve=kCACornerCurveContinuous;self.heroBadgeLabel.clipsToBounds=YES;self.heroBadgeLabel.accessibilityIdentifier=@"media-hero-badge";[self.contentView addSubview:self.heroBadgeLabel];
    self.playHintPillGlass=HostMakeLiquidGlassView(YES,NO,[UIColor colorWithWhite:0.06 alpha:0.52],14.0);self.playHintPillGlass.userInteractionEnabled=NO;self.playHintPillGlass.layer.borderWidth=UIAccessibilityDarkerSystemColorsEnabled()?1.25:0.65;self.playHintPillGlass.layer.borderColor=[UIColor colorWithWhite:1.0 alpha:UIAccessibilityDarkerSystemColorsEnabled()?0.42:0.22].CGColor;[self.contentView addSubview:self.playHintPillGlass];self.playHintPill=[UILabel new];self.playHintPill.text=@"查看详情";self.playHintPill.font=HostRoundedFont(12,UIFontWeightSemibold,UIFontTextStyleCaption1);self.playHintPill.adjustsFontForContentSizeCategory=YES;self.playHintPill.textColor=UIColor.whiteColor;self.playHintPill.backgroundColor=UIColor.clearColor;self.playHintPill.textAlignment=NSTextAlignmentCenter;self.playHintPill.accessibilityIdentifier=@"media-hero-play-pill";[self.contentView addSubview:self.playHintPill];
    self.nameLabel=[UILabel new];self.nameLabel.font=[[UIFontMetrics metricsForTextStyle:UIFontTextStyleTitle1] scaledFontForFont:[UIFont systemFontOfSize:27 weight:UIFontWeightBold]];self.nameLabel.adjustsFontForContentSizeCategory=YES;self.nameLabel.textColor=UIColor.whiteColor;self.nameLabel.numberOfLines=2;self.nameLabel.layer.shadowColor=UIColor.blackColor.CGColor;self.nameLabel.layer.shadowOpacity=0.58;self.nameLabel.layer.shadowRadius=6.0;self.nameLabel.layer.shadowOffset=CGSizeMake(0,2);[self.contentView addSubview:self.nameLabel];
    self.detailLabel=[UILabel new];self.detailLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];self.detailLabel.adjustsFontForContentSizeCategory=YES;self.detailLabel.textColor=[UIColor.whiteColor colorWithAlphaComponent:.86];self.detailLabel.numberOfLines=1;self.detailLabel.lineBreakMode=NSLineBreakByTruncatingTail;self.detailLabel.layer.shadowColor=UIColor.blackColor.CGColor;self.detailLabel.layer.shadowOpacity=0.48;self.detailLabel.layer.shadowRadius=4.0;self.detailLabel.layer.shadowOffset=CGSizeMake(0,1);[self.contentView addSubview:self.detailLabel];
    self.pages=[UIPageControl new];self.pages.currentPageIndicatorTintColor=HostAccent();self.pages.pageIndicatorTintColor=[UIColor.whiteColor colorWithAlphaComponent:.48];self.pages.preferredCurrentPageIndicatorImage=[UIImage systemImageNamed:@"capsule.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold]];self.pages.hidesForSinglePage=YES;[self.pages addTarget:self action:@selector(pageChanged) forControlEvents:UIControlEventValueChanged];[self.contentView addSubview:self.pages];
    UITapGestureRecognizer *tap=[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(selectCurrent)];tap.delegate=self;tap.cancelsTouchesInView=NO;[self.contentView addGestureRecognizer:tap];for(NSNumber *direction in @[@(UISwipeGestureRecognizerDirectionLeft),@(UISwipeGestureRecognizerDirectionRight)]){UISwipeGestureRecognizer *swipe=[[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(swiped:)];swipe.direction=direction.unsignedIntegerValue;[self.contentView addGestureRecognizer:swipe];[tap requireGestureRecognizerToFail:swipe];}
    self.isAccessibilityElement=YES;self.accessibilityIdentifier=@"media-home-banner";self.accessibilityTraits=UIAccessibilityTraitButton;self.accessibilityCustomActions=@[[[UIAccessibilityCustomAction alloc] initWithName:@"下一部" target:self selector:@selector(accessibilityNext)],[[UIAccessibilityCustomAction alloc] initWithName:@"上一部" target:self selector:@selector(accessibilityPrevious)]];
    for(NSString *name in @[UIApplicationDidBecomeActiveNotification,UIApplicationWillResignActiveNotification,UIAccessibilityReduceMotionStatusDidChangeNotification,UIAccessibilityVoiceOverStatusDidChangeNotification])[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(environmentChanged:) name:name object:nil];
}return self;}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    (void)gestureRecognizer;
    if([touch.view isDescendantOfView:self.pages])return NO;
    return YES;
}
- (void)dealloc {[self.timer invalidate];[NSNotificationCenter.defaultCenter removeObserver:self];}
- (void)prepareForReuse {[super prepareForReuse];self.feedVisible=NO;[self.timer invalidate];self.timer=nil;self.poster.accessibilityIdentifier=nil;self.poster.image=nil;self.onSelect=nil;self.items=@[];self.page=0;}
- (void)configureItems:(NSArray *)items {BOOL changed=![self.items isEqual:items];self.items=items?:@[];if(changed||self.page>=items.count)self.page=0;self.pages.numberOfPages=self.items.count;self.pages.currentPage=(NSInteger)self.page;[self displayCurrent:NO];[self updateTimer];}
- (void)setFeedVisible:(BOOL)feedVisible {_feedVisible=feedVisible;[self updateTimer];}
- (void)environmentChanged:(NSNotification *)notification {[self updateTimer];}
- (BOOL)canAnimate {
    if(!self.feedVisible||!self.window||self.items.count<2||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive||UIAccessibilityIsReduceMotionEnabled()||UIAccessibilityIsVoiceOverRunning())return NO;
    for(UIView *view=self;view;view=view.superview)if(view.hidden||view.alpha<.01)return NO;
    return CGRectIntersectsRect([self convertRect:self.bounds toView:self.window],self.window.bounds);
}
- (void)updateTimer {
    BOOL active=[self canAnimate];
    if(!active){[self.timer invalidate];self.timer=nil;return;}if(self.timer)return;
    __weak typeof(self) weakSelf=self;self.timer=[NSTimer timerWithTimeInterval:5 repeats:YES block:^(NSTimer *timer){MediaFeedHeroCell *owner=weakSelf;if(!owner||owner.pages.tracking||owner.highlighted)return;if(![owner canAnimate]){[owner updateTimer];return;}owner.page=(owner.page+1)%owner.items.count;[owner displayCurrent:YES];}];[NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)didMoveToWindow {[super didMoveToWindow];[self updateTimer];}
- (void)restartAfterManualPaging {
    [self.timer invalidate];
    self.timer=nil;
    [self updateTimer];
}
- (void)pageChanged {self.page=(NSUInteger)MAX(0,MIN(self.pages.currentPage,(NSInteger)self.items.count-1));[self displayCurrent:YES];[self restartAfterManualPaging];}
- (void)swiped:(UISwipeGestureRecognizer *)swipe {if(self.items.count<2)return;self.page=(self.page+self.items.count+(swipe.direction==UISwipeGestureRecognizerDirectionLeft?1:-1))%self.items.count;[self displayCurrent:YES];[self restartAfterManualPaging];}
- (void)selectCurrent {if(self.items.count&&self.onSelect)self.onSelect(self.items[self.page]);}
- (BOOL)accessibilityActivate {[self selectCurrent];return YES;}
- (BOOL)accessibilityNext {if(self.items.count<2)return NO;self.page=(self.page+1)%self.items.count;[self displayCurrent:NO];UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,self.accessibilityLabel);return YES;}
- (BOOL)accessibilityPrevious {if(self.items.count<2)return NO;self.page=(self.page+self.items.count-1)%self.items.count;[self displayCurrent:NO];UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,self.accessibilityLabel);return YES;}
- (void)displayCurrent:(BOOL)animated {
    self.contentView.backgroundColor=HostBackground();
    self.fade.colors=@[(id)UIColor.clearColor.CGColor,(id)[UIColor colorWithWhite:0 alpha:.55].CGColor,(id)[UIColor colorWithWhite:0 alpha:.9].CGColor];
    self.heroBadgeLabel.textColor=HostOnAccent();
    self.heroBadgeLabel.backgroundColor=[HostAccent() colorWithAlphaComponent:0.94];
    self.pages.currentPageIndicatorTintColor=HostAccent();
    if(!self.items.count)return;NSDictionary *item=self.items[self.page];NSString *poster=MediaFeedString(item[@"banner"]);if(!poster.length)poster=MediaFeedString(item[@"poster"]);
    if(!poster.length||![self.poster.accessibilityIdentifier isEqualToString:poster]||!self.poster.image){
        self.poster.accessibilityIdentifier=nil;self.poster.image=nil;
        if(poster.length){self.poster.contentMode=UIViewContentModeScaleAspectFill;MediaFeedLoadPosterWithRetry(poster,self.poster,1);}else{self.poster.contentMode=UIViewContentModeCenter;self.poster.image=[UIImage systemImageNamed:@"film"];self.poster.tintColor=HostSecondaryText();}
    }
    void (^labels)(void)=^{self.nameLabel.text=MediaFeedString(item[@"name"]);NSString *remarks=MediaFeedString(item[@"remarks"]);NSString *heroSub=MediaFeedString(item[@"feedSubtitle"]);if(!heroSub.length||[heroSub isEqualToString:remarks]){NSMutableArray<NSString *> *meta=[NSMutableArray array];for(NSString *k in @[@"type",@"year",@"area"]){NSString *v=MediaFeedString(item[k]);if(v.length&&![v isEqualToString:remarks])[meta addObject:v];}heroSub=meta.count?[meta componentsJoinedByString:@" · "]:@"精选热播 · 点按查看详情";}self.detailLabel.text=heroSub;self.heroBadgeLabel.text=[NSString stringWithFormat:@"  %@  ",remarks.length?remarks:@"精选热播"];self.pages.currentPage=(NSInteger)self.page;self.accessibilityLabel=[NSString stringWithFormat:@"%@，%@，第 %lu 页，共 %lu 页",self.nameLabel.text,self.detailLabel.text,(unsigned long)self.page+1,(unsigned long)self.items.count];};
    if(animated&&!UIAccessibilityIsReduceMotionEnabled()){self.poster.transform=CGAffineTransformMakeScale(1.03,1.03);[UIView transitionWithView:self.contentView duration:.28 options:UIViewAnimationOptionTransitionCrossDissolve|UIViewAnimationOptionAllowAnimatedContent animations:^{labels();self.poster.transform=CGAffineTransformIdentity;} completion:nil];}else labels();[self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width=CGRectGetWidth(self.bounds),height=CGRectGetHeight(self.bounds);
    CGFloat available=MAX(0,width-36);
    self.contentView.layer.cornerCurve=kCACornerCurveContinuous;
    self.contentView.layer.cornerRadius=MIN(24,width*.055);
    self.contentView.clipsToBounds=YES;
    self.poster.frame=self.contentView.bounds;
    CGFloat bottom=self.items.count>1?48:22;
    self.pages.frame=CGRectMake(14,height-44,MAX(0,width-28),44);
    CGFloat detail=ceil(self.detailLabel.font.lineHeight);
    CGFloat row=MAX(28,detail);
    CGFloat y=height-bottom-row;
    BOOL compact=available<240 || UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    compact=compact || [self.detailLabel.text isEqual:@"精选热播 · 点按查看详情"];
    self.playHintPill.hidden=compact;
    self.playHintPillGlass.hidden=compact;
    CGRect pill=CGRectMake(width-102,y+(row-28)/2,84,28);
    self.playHintPillGlass.frame=pill;
    self.playHintPill.frame=pill;
    self.detailLabel.frame=CGRectMake(18,y+(row-detail)/2,compact?available:MAX(0,available-96),detail);
    CGFloat title=MIN(ceil([self.nameLabel sizeThatFits:CGSizeMake(available,CGFLOAT_MAX)].height),
                      MIN(ceil(self.nameLabel.font.lineHeight)*2,MAX(0,y-52)));
    self.nameLabel.frame=CGRectMake(18,y-8-title,available,title);
    CGFloat badgeHeight=MAX(21,ceil(self.heroBadgeLabel.font.lineHeight)+6);
    CGSize badge=[self.heroBadgeLabel sizeThatFits:CGSizeMake(available,badgeHeight)];
    self.heroBadgeLabel.layer.cornerRadius=badgeHeight/2;
    self.heroBadgeLabel.frame=CGRectMake(18,MAX(12,y-title-badgeHeight-16),MIN(available,MAX(54,ceil(badge.width)+6)),badgeHeight);
    CGFloat fadeTop=MAX(0,CGRectGetMinY(self.heroBadgeLabel.frame)-90);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.fade.frame=CGRectMake(0,fadeTop,width,MAX(0,height-fadeTop));
    [CATransaction commit];
}
@end

@interface MediaFeedView () <UICollectionViewDataSource,UICollectionViewDelegate>
@property(nonatomic,copy) NSDictionary *progressIndex;
@property(nonatomic,copy) NSDictionary *favoriteIndex;
@property(nonatomic,copy,readwrite) NSArray<NSDictionary *> *sections;
@property(nonatomic) CGFloat lastLayoutWidth;
@property(nonatomic,copy) NSArray<NSString *> *visibleCategoryIDs;
@property(nonatomic) BOOL categoryNotificationScheduled;
@property(nonatomic) CGFloat previousScrollOffset;
@property(nonatomic) NSUInteger renderSerial;
@property(nonatomic) NSUInteger configuredRenderSerial;
@property(nonatomic) NSUInteger visibleRenderSerial;
@property(nonatomic) BOOL hasPerformedInitialReload;
- (NSDictionary *)diagnosticFieldsForIndexPath:(NSIndexPath *)indexPath;
- (UICollectionViewCell *)configuredCellAtIndexPath:(NSIndexPath *)indexPath;
- (NSCollectionLayoutSection *)layoutForSection:(NSInteger)index environment:(id<NSCollectionLayoutEnvironment>)environment;
-  (instancetype)initWithFrame:(CGRect)frame collectionViewLayout:(UICollectionViewLayout *)layout;
-  (void)notifyVisibleCategories;
@end
@implementation MediaFeedView
- (instancetype)initWithFrame:(CGRect)frame {return [self initWithFrame:frame collectionViewLayout:[UICollectionViewFlowLayout new]];}
- (instancetype)initWithFrame:(CGRect)frame collectionViewLayout:(UICollectionViewLayout *)layout {
    if((self=[super initWithFrame:frame collectionViewLayout:layout])){
        self.sections=@[];self.backgroundColor=HostBackground();self.alwaysBounceVertical=YES;self.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;self.keyboardDismissMode=UIScrollViewKeyboardDismissModeOnDrag;self.dataSource=self;self.delegate=self;self.accessibilityIdentifier=@"media-feed";
        [self registerClass:MediaFeedPosterCell.class forCellWithReuseIdentifier:@"feed.poster"];[self registerClass:MediaFeedHeroCell.class forCellWithReuseIdentifier:@"feed.hero"];[self registerClass:MediaFeedStatusCell.class forCellWithReuseIdentifier:@"feed.status"];[self registerClass:MediaFeedSkeletonCell.class forCellWithReuseIdentifier:@"feed.skeleton"];[self registerClass:MediaFeedHeader.class forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"feed.header"];
        __weak typeof(self) weakSelf=self;self.collectionViewLayout=[[UICollectionViewCompositionalLayout alloc] initWithSectionProvider:^NSCollectionLayoutSection *(NSInteger index,id<NSCollectionLayoutEnvironment> environment){return [weakSelf layoutForSection:index environment:environment];}];
    }return self;
}
- (NSDictionary *)sectionAt:(NSInteger)section {return section>=0&&section<self.sections.count?self.sections[(NSUInteger)section]:@{};}
- (NSCollectionLayoutSection *)layoutForSection:(NSInteger)index environment:(id<NSCollectionLayoutEnvironment>)environment {
    NSDictionary *definition=[self sectionAt:index];NSString *kind=MediaFeedString(definition[@"kind"]);CGFloat width=environment.container.effectiveContentSize.width;BOOL large=UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);NSCollectionLayoutSection *section;
    if([kind isEqual:@"hero"]){CGFloat titleHeight=ceil([[[UIFontMetrics metricsForTextStyle:UIFontTextStyleTitle1] scaledFontForFont:[UIFont systemFontOfSize:27 weight:UIFontWeightBold]] lineHeight])*2;CGFloat detailHeight=ceil([UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline].lineHeight);CGFloat textTop=[definition[@"heroTopInset"] respondsToSelector:@selector(doubleValue)]?[definition[@"heroTopInset"] doubleValue]:HostStatusBarSafeTop(self,self.safeAreaInsets.top)+100;CGFloat height=MAX(MAX(300,MIN(460,CGRectGetHeight(self.bounds)*.5)),textTop+titleHeight+MAX(28,detailHeight)+70+MAX(21,ceil(HostRoundedFont(12,UIFontWeightBold,UIFontTextStyleCaption2).lineHeight)+6));NSCollectionLayoutSize *size=[NSCollectionLayoutSize sizeWithWidthDimension:[NSCollectionLayoutDimension fractionalWidthDimension:1] heightDimension:[NSCollectionLayoutDimension absoluteDimension:height]];NSCollectionLayoutItem *item=[NSCollectionLayoutItem itemWithLayoutSize:size];section=[NSCollectionLayoutSection sectionWithGroup:[NSCollectionLayoutGroup verticalGroupWithLayoutSize:size subitems:@[item]]];section.contentInsets=NSDirectionalEdgeInsetsMake(0,0,12,0);}
    else if([kind isEqual:@"status"]){NSCollectionLayoutSize *size=[NSCollectionLayoutSize sizeWithWidthDimension:[NSCollectionLayoutDimension fractionalWidthDimension:1] heightDimension:[NSCollectionLayoutDimension estimatedDimension:170]];NSCollectionLayoutItem *item=[NSCollectionLayoutItem itemWithLayoutSize:size];section=[NSCollectionLayoutSection sectionWithGroup:[NSCollectionLayoutGroup verticalGroupWithLayoutSize:size subitems:@[item]]];section.contentInsets=NSDirectionalEdgeInsetsMake(8,14,12,14);}
    else {
        BOOL grid=[kind isEqual:@"grid"];NSInteger preferred=[NSUserDefaults.standardUserDefaults integerForKey:@"cctv.mediaGridColumns.v1"];NSInteger columns=large?(width<500?1:2):(preferred>=2&&preferred<=4?preferred:MIN(6,MAX(3,(NSInteger)floor(width/155))));CGFloat cardWidth=grid?floor((width-28-(columns-1)*10)/columns):floor((width-28)/2.5);if(large&&!grid)cardWidth=floor((width-28)/1.6);cardWidth=MAX(44,cardWidth);
        CGFloat title=ceil(HostRoundedFont(16,UIFontWeightSemibold,UIFontTextStyleSubheadline).lineHeight)*2,detail=ceil([UIFont preferredFontForTextStyle:UIFontTextStyleCaption1].lineHeight);CGFloat height=ceil(cardWidth*1.5)+title+detail+12;
        NSCollectionLayoutSize *itemSize=[NSCollectionLayoutSize sizeWithWidthDimension:grid?[NSCollectionLayoutDimension fractionalWidthDimension:1.0/columns]:[NSCollectionLayoutDimension absoluteDimension:cardWidth] heightDimension:[NSCollectionLayoutDimension absoluteDimension:height]];NSCollectionLayoutItem *item=[NSCollectionLayoutItem itemWithLayoutSize:itemSize];
        NSCollectionLayoutSize *groupSize=[NSCollectionLayoutSize sizeWithWidthDimension:grid?[NSCollectionLayoutDimension fractionalWidthDimension:1]:[NSCollectionLayoutDimension absoluteDimension:cardWidth] heightDimension:[NSCollectionLayoutDimension absoluteDimension:height]];
        NSCollectionLayoutGroup *group=grid?[NSCollectionLayoutGroup horizontalGroupWithLayoutSize:groupSize subitem:item count:columns]:[NSCollectionLayoutGroup verticalGroupWithLayoutSize:groupSize subitems:@[item]];group.interItemSpacing=[NSCollectionLayoutSpacing fixedSpacing:10];section=[NSCollectionLayoutSection sectionWithGroup:group];section.interGroupSpacing=grid?16:10;section.contentInsets=NSDirectionalEdgeInsetsMake(0,14,22,14);if(!grid)section.orthogonalScrollingBehavior=UICollectionLayoutSectionOrthogonalScrollingBehaviorContinuous;
    }
    if(MediaFeedString(definition[@"title"]).length&&![kind isEqual:@"status"]&&![kind isEqual:@"hero"]){NSCollectionLayoutBoundarySupplementaryItem *header=[NSCollectionLayoutBoundarySupplementaryItem boundarySupplementaryItemWithLayoutSize:[NSCollectionLayoutSize sizeWithWidthDimension:[NSCollectionLayoutDimension fractionalWidthDimension:1] heightDimension:[NSCollectionLayoutDimension estimatedDimension:48]] elementKind:UICollectionElementKindSectionHeader alignment:NSRectAlignmentTop];section.boundarySupplementaryItems=@[header];}
    return section;
}
- (void)reloadData {
    [self applySectionsSnapshot:self.sectionsProvider?self.sectionsProvider():self.sections];
}
- (void)decoratePoster:(MediaFeedPosterCell *)cell key:(NSString *)key {
    cell.heart.hidden=!self.favoriteIndex[key];
    cell.watched=[self.progressIndex[key] doubleValue];
    cell.accessibilityValue=cell.watched>0?[NSString stringWithFormat:@"%@已看 %.0f%%",cell.heart.hidden?@"":@"已收藏，",cell.watched*100]:(cell.heart.hidden?nil:@"已收藏");
    [cell setNeedsLayout];
}
- (void)refreshLibraryIndicators {
    self.favoriteIndex=HostLibraryStore.shared.mediaFavorites;
    NSMutableDictionary *progress=[NSMutableDictionary dictionary];
    for(NSDictionary *entry in HostLibraryStore.shared.mediaWatchHistory){
        if(![entry isKindOfClass:NSDictionary.class])continue;
        NSString *key=FeedLibraryKey(MediaFeedString(entry[@"sourceID"]),MediaFeedString(entry[@"provider"]),MediaFeedString(entry[@"itemID"]));
        if(!key.length || progress[key])continue;
        if(![entry[@"duration"] respondsToSelector:@selector(doubleValue)] || ![entry[@"position"] respondsToSelector:@selector(doubleValue)])continue;
        double duration=[entry[@"duration"] doubleValue],position=[entry[@"position"] doubleValue];
        progress[key]=@(duration>0 && isfinite(position) ? MIN(1,MAX(0,position/duration)):0);
    }
    self.progressIndex=progress;
    for(NSIndexPath *path in self.indexPathsForVisibleItems){
        id cell=[self cellForItemAtIndexPath:path];
        if(![cell isKindOfClass:MediaFeedPosterCell.class])continue;
        NSDictionary *section=[self sectionAt:path.section];
        NSArray *items=MediaFeedItems(section);
        if(path.item<items.count && [items[path.item] isKindOfClass:NSDictionary.class])
            [self decoratePoster:cell key:FeedItemKey(section,items[path.item])];
    }
}
- (void)applySectionsSnapshot:(NSArray<NSDictionary *> *)sections {
    NSArray<NSDictionary *> *previous=self.sections;
    NSMutableArray *valid=[NSMutableArray array];
    for(id section in sections)if([section isKindOfClass:NSDictionary.class])[valid addObject:section];
    self.sections=valid.copy;
    self.renderSerial++;
    self.categoryNotificationScheduled=NO;
    self.visibleCategoryIDs=nil;
    // Querying UICollectionView.numberOfSections here asks its data source (self)
    // for the count. On a collection-view subclass that can reenter reloadData
    // while UIKit is resolving an update, so compare our last rendered snapshot.
    BOOL sameStructure=self.hasPerformedInitialReload&&previous.count==self.sections.count;
    NSMutableIndexSet *changed=[NSMutableIndexSet indexSet];
    for(NSUInteger index=0;sameStructure&&index<previous.count;index++){
        NSDictionary *before=previous[index],*after=self.sections[index];
        for(NSString *key in @[@"id",@"kind",@"sourceID",@"providerID"]){
            if(![MediaFeedString(before[key]) isEqual:MediaFeedString(after[key])]){sameStructure=NO;break;}
        }
        if(sameStructure&&(MediaFeedString(before[@"title"]).length>0)!=(MediaFeedString(after[@"title"]).length>0))sameStructure=NO;
        if(![before isEqual:after])[changed addIndex:index];
    }
    if(sameStructure&&!changed.count&&self.window&&!self.hasUncommittedUpdates){
        [self notifyVisibleCategories];return;
    }
    [self.collectionViewLayout invalidateLayout];
    if(sameStructure&&self.window&&!self.hasUncommittedUpdates){
        if(changed.count)[super reloadSections:changed];
        [self notifyVisibleCategories];
        return;
    }
    [super reloadData];
}
- (void)reloadAppearance {
    self.backgroundColor=self.backgroundView?UIColor.clearColor:HostBackground();
    [self.collectionViewLayout invalidateLayout];
    [super reloadData];
}
- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView {self.hasPerformedInitialReload=YES;return self.sections.count;}
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {NSDictionary *definition=[self sectionAt:section];NSString *kind=MediaFeedString(definition[@"kind"]);if([kind isEqual:@"hero"]||[kind isEqual:@"status"])return 1;if([kind isEqual:@"skeleton"])return 6;return MediaFeedItems(definition).count;}
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    BOOL first=self.configuredRenderSerial!=self.renderSerial;NSDictionary *fields=first?[self diagnosticFieldsForIndexPath:indexPath]:nil;
    if(first){self.configuredRenderSerial=self.renderSerial;[RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"media_grid_cell_configuration_started" fields:fields];}
    UICollectionViewCell *cell=[self configuredCellAtIndexPath:indexPath];
    if(first)[RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"media_grid_cell_configuration_completed" fields:fields];
    return cell;
}
- (NSDictionary *)diagnosticFieldsForIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *section=[self sectionAt:indexPath.section];NSString *kind=MediaFeedString(section[@"kind"]);
    if(![@[@"hero",@"posters",@"grid",@"status",@"skeleton"] containsObject:kind])kind=@"unknown";
    NSUInteger itemCount=0;for(NSDictionary *definition in self.sections)itemCount+=MediaFeedItems(definition).count;
    NSString *sourceID=MediaFeedString(section[@"sourceID"]);
    if(sourceID.length>80||[sourceID containsString:@"://"]||[sourceID containsString:@"?"])sourceID=@"";
    return @{@"content_kind":kind,@"section_count":@(self.sections.count),@"item_count":@(itemCount),@"render_serial":@(self.renderSerial),@"service_id":sourceID,@"item_index":@(indexPath.item),@"section_index":@(indexPath.section)};
}
- (UICollectionViewCell *)configuredCellAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *section=[self sectionAt:indexPath.section];NSString *kind=MediaFeedString(section[@"kind"]);__weak typeof(self) weakSelf=self;
    if([kind isEqual:@"hero"]){MediaFeedHeroCell *cell=[self dequeueReusableCellWithReuseIdentifier:@"feed.hero" forIndexPath:indexPath];((HostCinemaArtworkView *)cell.poster).cinemaBackdrop=(HostGlassBackdropView *)self.backgroundView;[cell configureItems:MediaFeedItems(section)];cell.onSelect=^(NSDictionary *item){MediaFeedView *owner=weakSelf;if(!owner||!owner.onSelectItem)return;NSDictionary *liveSection=section;for(NSDictionary *candidate in owner.sections){if([MediaFeedString(candidate[@"kind"]) isEqual:@"hero"]){liveSection=candidate;break;}}owner.onSelectItem(item,liveSection);};return cell;}
    if([kind isEqual:@"status"]){MediaFeedStatusCell *cell=[self dequeueReusableCellWithReuseIdentifier:@"feed.status" forIndexPath:indexPath];[cell configureSection:section];cell.onAction=^{MediaFeedView *owner=weakSelf;if(owner.onSelectSection)owner.onSelectSection(section);};return cell;}
    if([kind isEqual:@"skeleton"])return [self dequeueReusableCellWithReuseIdentifier:@"feed.skeleton" forIndexPath:indexPath];
    MediaFeedPosterCell *cell=[self dequeueReusableCellWithReuseIdentifier:@"feed.poster" forIndexPath:indexPath];NSArray *items=MediaFeedItems(section);NSDictionary *item=indexPath.item<items.count&&[items[indexPath.item] isKindOfClass:NSDictionary.class]?items[indexPath.item]:@{};[cell configureItem:item];[self decoratePoster:cell key:FeedItemKey(section,item)];cell.accessibilityIdentifier=[NSString stringWithFormat:@"media-feed-item-%@-%ld",MediaFeedString(section[@"id"]),(long)indexPath.item];return cell;
}
- (UICollectionReusableView *)collectionView:(UICollectionView *)collectionView viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)indexPath {MediaFeedHeader *header=[self dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"feed.header" forIndexPath:indexPath];NSDictionary *section=[self sectionAt:indexPath.section];header.accentBar.backgroundColor=HostAccent();header.titleLabel.textColor=HostText();header.actionButton.tintColor=HostSecondaryText();header.titleLabel.text=MediaFeedString(section[@"title"]);NSString *action=MediaFeedString(section[@"actionTitle"]);[header.actionButton setTitle:action forState:UIControlStateNormal];header.actionButton.hidden=!action.length;header.actionButton.accessibilityLabel=[NSString stringWithFormat:@"%@%@",action,header.titleLabel.text?:@""];__weak typeof(self) weakSelf=self;header.onAction=^{MediaFeedView *owner=weakSelf;if(owner.onSelectSection)owner.onSelectSection(section);};return header;}
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {NSDictionary *section=[self sectionAt:indexPath.section];NSString *kind=MediaFeedString(section[@"kind"]);if([@[@"hero",@"status",@"skeleton"] containsObject:kind])return;NSArray *items=MediaFeedItems(section);if(indexPath.item<items.count&&self.onSelectItem)self.onSelectItem(items[indexPath.item],section);}
- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)collectionView contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point {
    NSDictionary *section=[self sectionAt:indexPath.section];NSString *kind=MediaFeedString(section[@"kind"]);
    if([@[@"status",@"skeleton"] containsObject:kind])return nil;
    NSArray *items=MediaFeedItems(section);
    NSDictionary *item=nil;
    if([kind isEqual:@"hero"]){
        MediaFeedHeroCell *heroCell=(MediaFeedHeroCell *)[collectionView cellForItemAtIndexPath:indexPath];
        NSUInteger idx=([heroCell isKindOfClass:MediaFeedHeroCell.class]&&heroCell.page<items.count)?heroCell.page:0;
        item=idx<items.count&&[items[idx] isKindOfClass:NSDictionary.class]?items[idx]:nil;
    }else{
        if(indexPath.item<0||indexPath.item>=(NSInteger)items.count)return nil;
        item=[items[indexPath.item] isKindOfClass:NSDictionary.class]?items[indexPath.item]:nil;
    }
    if(!item)return nil;
    NSString *name=MediaFeedString(item[@"name"]).length?item[@"name"]:@"影片";
    NSString *remarks=MediaFeedString(item[@"remarks"]);
    __weak typeof(self) weakSelf=self;
    UICollectionViewCell *touched=[collectionView cellForItemAtIndexPath:indexPath];
    UIImage *art=nil;
    if([touched isKindOfClass:MediaFeedPosterCell.class])art=((MediaFeedPosterCell *)touched).poster.image;
    if([touched isKindOfClass:MediaFeedHeroCell.class])art=((MediaFeedHeroCell *)touched).poster.image;
    NSString *synopsis=MediaFeedString(item[@"description"]);
    if(!synopsis.length)synopsis=remarks;
    return [UIContextMenuConfiguration configurationWithIdentifier:indexPath previewProvider:^UIViewController *{
        if(!art || art.isSymbolImage)return nil;
        UIViewController *preview=[UIViewController new];
        preview.view.backgroundColor=HostCard();
        UIImageView *poster=[[UIImageView alloc] initWithImage:art];
        poster.contentMode=UIViewContentModeScaleAspectFill;
        poster.clipsToBounds=YES;
        poster.layer.cornerRadius=12;
        poster.layer.cornerCurve=kCACornerCurveContinuous;
        poster.frame=CGRectMake(14,14,84,126);
        [preview.view addSubview:poster];
        UILabel *heading=[UILabel new];
        heading.text=name;
        heading.font=[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        heading.numberOfLines=2;
        heading.textColor=HostText();
        UILabel *detail=[UILabel new];
        detail.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        detail.textColor=HostSecondaryText();
        detail.text=synopsis;
        detail.numberOfLines=4;
        CGFloat width=MIN(340,MAX(240,weakSelf.bounds.size.width-48));
        CGFloat textWidth=width-126;
        CGFloat headingHeight=ceil([heading sizeThatFits:CGSizeMake(textWidth,CGFLOAT_MAX)].height);
        CGFloat detailHeight=ceil([detail sizeThatFits:CGSizeMake(textWidth,CGFLOAT_MAX)].height);
        heading.frame=CGRectMake(112,14,textWidth,headingHeight);
        detail.frame=CGRectMake(112,22+headingHeight,textWidth,detailHeight);
        [preview.view addSubview:heading];
        [preview.view addSubview:detail];
        preview.preferredContentSize=CGSizeMake(width,MAX(154,36+headingHeight+detailHeight));
        return preview;
    } actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested){
        NSMutableArray<UIMenuElement *> *actions=[NSMutableArray array];
        id dirFlag=item[@"directory"];BOOL isDir=[dirFlag respondsToSelector:@selector(boolValue)]&&[dirFlag boolValue];
        [actions addObject:[UIAction actionWithTitle:isDir?@"打开文件夹":@"查看影片详情" image:[UIImage systemImageNamed:isDir?@"folder":@"play.rectangle"] identifier:nil handler:^(__unused UIAction *a){if(weakSelf.onSelectItem)weakSelf.onSelectItem(item,section);}]];
        NSString *key=FeedItemKey(section,item);
        if(!isDir && key.length){
            if(weakSelf.onQuickAction){
                [actions addObject:[UIAction actionWithTitle:@"播放或续播" image:[UIImage systemImageNamed:@"play.fill"] identifier:nil handler:^(__unused UIAction *a){
                    if(weakSelf.onQuickAction)weakSelf.onQuickAction(item,section,YES);
                }]];
                [actions addObject:[UIAction actionWithTitle:@"选集" image:[UIImage systemImageNamed:@"list.number"] identifier:nil handler:^(__unused UIAction *a){
                    if(weakSelf.onQuickAction)weakSelf.onQuickAction(item,section,NO);
                }]];
            }
            BOOL saved=weakSelf.favoriteIndex[key]!=nil;
            [actions addObject:[UIAction actionWithTitle:saved?@"取消收藏":@"收藏影片" image:[UIImage systemImageNamed:saved?@"heart.slash":@"heart"] identifier:nil handler:^(__unused UIAction *action){
                if(saved)[HostLibraryStore.shared removeMediaFavoriteWithKey:key];
                else [HostLibraryStore.shared upsertMediaFavoriteWithKey:key payload:@{@"sourceID":section[@"sourceID"],@"sourceName":section[@"source"][@"name"]?:@"",@"provider":section[@"providerID"]?:@"",@"item":item}];
                [weakSelf refreshLibraryIndicators];
                HostHapticSelection();
            }]];
        }
        [actions addObject:[UIAction actionWithTitle:@"复制影片名称" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(__unused UIAction *a){UIPasteboard.generalPasteboard.string=name;}]];
        if(remarks.length)[actions addObject:[UIAction actionWithTitle:@"复制名称与备注" image:[UIImage systemImageNamed:@"list.clipboard"] identifier:nil handler:^(__unused UIAction *a){UIPasteboard.generalPasteboard.string=[NSString stringWithFormat:@"%@ (%@)",name,remarks];}]];
        return [UIMenu menuWithTitle:name children:actions];
    }];
}
- (void)collectionView:(UICollectionView *)collectionView willDisplayCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)indexPath {if(self.visibleRenderSerial!=self.renderSerial){self.visibleRenderSerial=self.renderSerial;[RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"media_grid_first_cell_will_display" fields:[self diagnosticFieldsForIndexPath:indexPath]];}if([cell isKindOfClass:MediaFeedHeroCell.class])((MediaFeedHeroCell *)cell).feedVisible=YES;[self notifyVisibleCategories];}
- (void)collectionView:(UICollectionView *)collectionView didEndDisplayingCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)indexPath {if([cell isKindOfClass:MediaFeedHeroCell.class])((MediaFeedHeroCell *)cell).feedVisible=NO;}
- (void)notifyVisibleCategories {
    if(!self.onVisibleCategories)return;
    NSMutableOrderedSet<NSString *> *identifiers=[NSMutableOrderedSet orderedSet];
    NSArray<NSIndexPath *> *paths=[self.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)];
    for(NSIndexPath *path in paths){NSString *identifier=MediaFeedString([self sectionAt:path.section][@"categoryID"]);if(identifier.length)[identifiers addObject:identifier];}
    if([self.visibleCategoryIDs isEqual:identifiers.array])return;
    self.visibleCategoryIDs=identifiers.array;
    if(self.categoryNotificationScheduled)return;self.categoryNotificationScheduled=YES;
    NSUInteger renderSerial=self.renderSerial;__weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_main_queue(),^{MediaFeedView *owner=weakSelf;if(!owner||owner.renderSerial!=renderSerial)return;owner.categoryNotificationScheduled=NO;if(owner.onVisibleCategories)owner.onVisibleCategories(owner.visibleCategoryIDs?:@[]);});
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    BOOL movingDown=scrollView.contentOffset.y>self.previousScrollOffset+.1;self.previousScrollOffset=scrollView.contentOffset.y;
    if(self.onScroll)self.onScroll(scrollView);[self notifyVisibleCategories];
    if(!movingDown||!(scrollView.dragging||scrollView.decelerating)||!self.onNearEnd)return;BOOL hasGrid=NO;for(NSDictionary *section in self.sections)if([section[@"kind"] isEqual:@"grid"]){hasGrid=YES;break;}
    if(hasGrid&&scrollView.contentOffset.y+CGRectGetHeight(scrollView.bounds)>=scrollView.contentSize.height-MAX(360,CGRectGetHeight(scrollView.bounds)*.85))self.onNearEnd();
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if(self.onScrollEnd)self.onScrollEnd(scrollView);
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if(!decelerate&&self.onScrollEnd)self.onScrollEnd(scrollView);
}
- (void)layoutSubviews {[super layoutSubviews];CGFloat width=CGRectGetWidth(self.bounds);if(width>0&&fabs(width-self.lastLayoutWidth)>.5){self.lastLayoutWidth=width;[self.collectionViewLayout invalidateLayout];}for(UICollectionViewCell *cell in self.visibleCells)if([cell isKindOfClass:MediaFeedHeroCell.class])[(MediaFeedHeroCell *)cell updateTimer];}
- (void)traitCollectionDidChange:(UITraitCollection *)previous {[super traitCollectionDidChange:previous];if(![previous.preferredContentSizeCategory isEqual:self.traitCollection.preferredContentSizeCategory])[self.collectionViewLayout invalidateLayout];if([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previous]){self.backgroundColor=self.backgroundView?UIColor.clearColor:HostBackground();[super reloadData];}}
@end
