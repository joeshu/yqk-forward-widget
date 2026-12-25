#import "HostLiveMiniPlayerBar.h"
#import "HostTheme.h"

@interface HostLiveMiniPlayerBar ()
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIImageView *logoView;
@property (nonatomic, strong) UIView *livePulseDot;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIButton *playPauseButton;
@property (nonatomic, strong) UIButton *muteButton;
@property (nonatomic, strong) UIButton *expandButton;
- (UIButton *)makeControlButton:(NSString *)symbol label:(NSString *)label action:(SEL)action;
@end

@implementation HostLiveMiniPlayerBar

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.accessibilityIdentifier = @"channel.live.mini-player";

        _cardView = [UIView new];
        HostStyleGlassCard(_cardView, 24.0);
        [self addSubview:_cardView];

        _logoView = [UIImageView new];
        _logoView.contentMode = UIViewContentModeScaleAspectFit;
        _logoView.layer.cornerRadius = 8.0;
        _logoView.layer.cornerCurve = kCACornerCurveContinuous;
        _logoView.clipsToBounds = YES;
        _logoView.backgroundColor = [HostRaisedSurface() colorWithAlphaComponent:0.6];
        [_cardView addSubview:_logoView];

        _livePulseDot = [UIView new];
        _livePulseDot.backgroundColor = UIColor.systemGreenColor;
        _livePulseDot.layer.cornerRadius = 3.5;
        [_cardView addSubview:_livePulseDot];

        _titleLabel = [UILabel new];
        _titleLabel.font = HostRoundedFont(13.5, UIFontWeightSemibold, UIFontTextStyleSubheadline);
        _titleLabel.adjustsFontForContentSizeCategory = YES;
        _titleLabel.textColor = HostText();
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [_cardView addSubview:_titleLabel];

        _subtitleLabel = [UILabel new];
        _subtitleLabel.font = HostRoundedFont(11.5, UIFontWeightRegular, UIFontTextStyleCaption1);
        _subtitleLabel.adjustsFontForContentSizeCategory = YES;
        _subtitleLabel.textColor = HostSecondaryText();
        _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [_cardView addSubview:_subtitleLabel];

        _playPauseButton = [self makeControlButton:@"pause.fill" label:@"暂停" action:@selector(handlePlayPause)];
        _muteButton = [self makeControlButton:@"speaker.wave.2.fill" label:@"静音" action:@selector(handleMute)];
        _expandButton = [self makeControlButton:@"arrow.up.left.and.arrow.down.right" label:@"展开播放器" action:@selector(handleExpand)];
        [_cardView addSubview:_playPauseButton];
        [_cardView addSubview:_muteButton];
        [_cardView addSubview:_expandButton];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleExpand)];
        [_cardView addGestureRecognizer:tap];

        UISwipeGestureRecognizer *swipeLeft = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipeLeft)];
        swipeLeft.direction = UISwipeGestureRecognizerDirectionLeft;
        [_cardView addGestureRecognizer:swipeLeft];

        UISwipeGestureRecognizer *swipeRight = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipeRight)];
        swipeRight.direction = UISwipeGestureRecognizerDirectionRight;
        [_cardView addGestureRecognizer:swipeRight];
    }
    return self;
}

- (UIButton *)makeControlButton:(NSString *)symbol label:(NSString *)label action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    [btn setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
    btn.tintColor = HostText();
    btn.accessibilityLabel = label;
    HostInstallPressFeedback(btn);
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)handlePlayPause {
    HostHapticSelection();
    if (self.onTogglePlayPause) self.onTogglePlayPause();
}

- (void)handleMute {
    HostHapticSelection();
    if (self.onToggleMute) self.onToggleMute();
}

- (void)handleExpand {
    HostHapticSelection();
    if (self.onExpandPlayer) self.onExpandPlayer();
}

- (void)handleSwipeLeft {
    HostHapticSelection();
    if (self.onSwipeChannelDelta) self.onSwipeChannelDelta(1);
}

- (void)handleSwipeRight {
    HostHapticSelection();
    if (self.onSwipeChannelDelta) self.onSwipeChannelDelta(-1);
}

- (void)updateChannelName:(NSString *)channelName
               nowProgram:(nullable NSString *)nowProgram
                logoImage:(nullable UIImage *)logoImage
                   paused:(BOOL)paused
                    muted:(BOOL)muted {
    self.titleLabel.text = channelName.length ? channelName : @"正在播放";
    self.subtitleLabel.text = nowProgram.length ? nowProgram : @"左/右轻扫切台 · 轻点展开";
    self.logoView.image = logoImage ?: [UIImage systemImageNamed:@"tv.fill"];
    self.logoView.tintColor = HostAccent();
    self.livePulseDot.backgroundColor = paused ? UIColor.systemOrangeColor : UIColor.systemGreenColor;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    [self.playPauseButton setImage:[UIImage systemImageNamed:(paused ? @"play.fill" : @"pause.fill") withConfiguration:cfg] forState:UIControlStateNormal];
    self.playPauseButton.accessibilityLabel = paused ? @"继续播放" : @"暂停";
    [self.muteButton setImage:[UIImage systemImageNamed:(muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill") withConfiguration:cfg] forState:UIControlStateNormal];
    self.muteButton.accessibilityLabel = muted ? @"取消静音" : @"静音";

    [self.livePulseDot.layer removeAnimationForKey:@"livePulse"];
    if (!paused && !UIAccessibilityIsReduceMotionEnabled()) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @(1.0);
        pulse.toValue = @(0.35);
        pulse.duration = 0.9;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        [self.livePulseDot.layer addAnimation:pulse forKey:@"livePulse"];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.cardView.frame = self.bounds;
    CGFloat w = CGRectGetWidth(self.bounds), h = CGRectGetHeight(self.bounds);
    CGFloat logoS = 36.0;
    self.logoView.frame = CGRectMake(10.0, (h - logoS) / 2.0, logoS, logoS);
    self.livePulseDot.frame = CGRectMake(CGRectGetMaxX(self.logoView.frame) - 6.0, CGRectGetMaxY(self.logoView.frame) - 6.0, 7.0, 7.0);

    CGFloat btnS = 36.0;
    self.expandButton.frame = CGRectMake(w - btnS - 8.0, (h - btnS) / 2.0, btnS, btnS);
    self.muteButton.frame = CGRectMake(CGRectGetMinX(self.expandButton.frame) - btnS - 2.0, (h - btnS) / 2.0, btnS, btnS);
    self.playPauseButton.frame = CGRectMake(CGRectGetMinX(self.muteButton.frame) - btnS - 2.0, (h - btnS) / 2.0, btnS, btnS);

    CGFloat textX = CGRectGetMaxX(self.logoView.frame) + 10.0;
    CGFloat textW = MAX(0, CGRectGetMinX(self.playPauseButton.frame) - textX - 6.0);
    self.titleLabel.frame = CGRectMake(textX, 9.0, textW, 19.0);
    self.subtitleLabel.frame = CGRectMake(textX, 29.0, textW, 16.0);
}

- (void)reloadThemeAppearance {
    HostStyleGlassCard(self.cardView, 24.0);
    self.logoView.backgroundColor = [HostRaisedSurface() colorWithAlphaComponent:0.6];
    self.titleLabel.textColor = HostText();
    self.subtitleLabel.textColor = HostSecondaryText();
    self.playPauseButton.tintColor = HostText();
    self.muteButton.tintColor = HostText();
    self.expandButton.tintColor = HostText();
}

@end
