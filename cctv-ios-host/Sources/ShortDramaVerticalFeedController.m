#import "MediaPlaybackBackdrop.h"
#import "HostAudioSessionCoordinator.h"
#import "ShortDramaVerticalFeedController.h"
#import "PyHost.h"
#import "HostGlassActionSheetViewController.h"
#import "HostTheme.h"
#import "MediaPlaybackStateStore.h"
#import "PlaybackCoordinator.h"
#import "HostMemoryBudgetCoordinator.h"
#import "HostPictureInPictureCoordinator.h"
#import "HostDLNACastManager.h"
#import "MediaPlaybackMPVAdapter.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <MediaPlayer/MediaPlayer.h>

static NSString * const ShortDramaRatePreferenceKey = @"cctv.mediaPlaybackRate";
static NSString * const ShortDramaFavoritesPreferenceKey = @"cctv.shortDramaFavorites.v1";
static NSString * const ShortDramaLoopPreferenceKey = @"cctv.shortDramaLoopEnabled.v1";
static const CGFloat ShortDramaControlInset = 16.0;
static const CGFloat ShortDramaProgressBottomInset = 2.0;
static const CGFloat ShortDramaFooterSpacing = 6.0;

/// 短剧槽位解析状态（M01）
typedef NS_ENUM(NSInteger, ShortDramaSlotState) {
    ShortDramaSlotStateIdle = 0,
    ShortDramaSlotStateResolving,
    ShortDramaSlotStateReady,
    ShortDramaSlotStateFailed,
    ShortDramaSlotStateCancelled
};

@interface ShortDramaPlayerSlot : NSObject
@property (nonatomic, assign) NSInteger episodeIndex;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong, nullable) MediaPlaybackMPVAdapter *mpvAdapter;
@property (nonatomic, assign) BOOL mpvTried;
@property (nonatomic, assign) ShortDramaSlotState state;
@property (nonatomic, copy, nullable) ShortDramaResolveCancel resolveCancel;
@property (nonatomic, copy, nullable) NSString *failureReason;
@property (nonatomic, copy, nullable) NSURL *resolvedURL;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *resolvedHeaders;
@property (nonatomic, assign) BOOL evidenceReady;
@property (nonatomic, assign) NSTimeInterval lastPersistedPosition;
@property (nonatomic, assign) BOOL resumeSeekDone;
@property (nonatomic, assign) BOOL completedPersisted;
@end

@implementation ShortDramaPlayerSlot
@end

@interface ShortDramaFeedCell : UICollectionViewCell <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *videoHost;
@property (nonatomic, strong) UIPanGestureRecognizer *seekPan;
@property (nonatomic, assign) BOOL seekPanLinkedToScrollView;
@property (nonatomic, copy) NSString *(^previewTime)(float ratio);
@property (nonatomic) float progressBeforeDrag;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *episodeBadge;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong, nullable) AVPlayerLayer *attachedLayer;
@property (nonatomic, strong) UIView *failureView;
@property (nonatomic, strong) UILabel *failureLabel;
@property (nonatomic, strong) UIButton *failureRetryButton;
@property (nonatomic, strong) UIButton *failureStandardButton;
// D1: Per-episode bottom progress bar + buffer + tap-to-seek + transient time pill
@property (nonatomic, strong) UIControl *seekHitArea;
@property (nonatomic, strong) UIProgressView *bufferProgressView;
@property (nonatomic, strong) UIProgressView *playedProgressView;
@property (nonatomic, strong) UIVisualEffectView *timePillGlass;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, assign) NSUInteger timeHideGeneration;
// D4: End-of-last-episode completion card
@property (nonatomic, strong) UIView *completedView;
@property (nonatomic, strong) UIButton *replayCurrentButton;
@property (nonatomic, strong) UIButton *replayFirstButton;
@property (nonatomic, strong) UIButton *completedCloseButton;
@property (nonatomic, copy, nullable) void (^onTapSeekRatio)(float ratio);
- (void)attachPlayerLayer:(nullable AVPlayerLayer *)layer;
- (void)showFailureWithReason:(NSString *)reason canOpenInStandardPlayer:(BOOL)canOpen;
- (void)hideFailure;
- (void)showCompletedCard:(BOOL)show;
- (void)updateProgress:(float)played buffered:(float)buffered elapsedText:(NSString *)elapsed durationText:(NSString *)duration showTimeBriefly:(BOOL)showTime;
@end

@implementation ShortDramaFeedCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.contentView.clipsToBounds = YES;
        _videoHost = [UIView new];
        _videoHost.translatesAutoresizingMaskIntoConstraints = NO;
        _videoHost.backgroundColor = UIColor.clearColor;
        _videoHost.clipsToBounds = YES;
        [self.contentView addSubview:_videoHost];
        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        _spinner.translatesAutoresizingMaskIntoConstraints = NO;
        _spinner.color = UIColor.whiteColor;
        [self.contentView addSubview:_spinner];

        // Keep _episodeBadge styling intact (UILabel guard in HostLiquidGlass.m prevents glass ghosting)
        _episodeBadge = [UILabel new];
        _episodeBadge.translatesAutoresizingMaskIntoConstraints = NO;
        _episodeBadge.font = HostRoundedFont(13.0, UIFontWeightSemibold, UIFontTextStyleCaption1);
        _episodeBadge.adjustsFontForContentSizeCategory = YES;
        _episodeBadge.textColor = UIColor.whiteColor;
        HostStyleVideoOverlayGlassContainer(_episodeBadge, kHostRadiusChip);
        [self.contentView addSubview:_episodeBadge];

        _titleLabel = [UILabel new];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.font = HostRoundedFont(17.0, UIFontWeightBold, UIFontTextStyleHeadline);
        _titleLabel.adjustsFontForContentSizeCategory = YES;
        _titleLabel.textColor = UIColor.whiteColor;
        _titleLabel.numberOfLines = 2;
        _titleLabel.shadowColor = [UIColor colorWithWhite:0 alpha:0.8];
        _titleLabel.shadowOffset = CGSizeMake(0, 1);
        [self.contentView addSubview:_titleLabel];

        // D1: Bottom progress bar + buffer track + tap-to-seek control
        _seekHitArea = [UIControl new];
        _seekHitArea.translatesAutoresizingMaskIntoConstraints = NO;
        _seekHitArea.backgroundColor = UIColor.clearColor;
        _seekHitArea.accessibilityIdentifier = @"media-drama-seek-bar";
        _seekHitArea.accessibilityLabel = @"短剧播放进度条";
        _seekHitArea.accessibilityHint = @"点按跳转，左右拖动预览，松手播放";
        UITapGestureRecognizer *seekTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSeekBarTap:)];
        [_seekHitArea addGestureRecognizer:seekTap];
        _seekPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragProgress:)];
        _seekPan.maximumNumberOfTouches = 1;
        _seekPan.delegate = self;
        [_seekHitArea addGestureRecognizer:_seekPan];
        [self.contentView addSubview:_seekHitArea];

        _bufferProgressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bufferProgressView.translatesAutoresizingMaskIntoConstraints = NO;
        _bufferProgressView.progressTintColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        _bufferProgressView.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        _bufferProgressView.userInteractionEnabled = NO;
        _bufferProgressView.accessibilityIdentifier = @"media-drama-buffer-progress";
        [_seekHitArea addSubview:_bufferProgressView];

        _playedProgressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _playedProgressView.translatesAutoresizingMaskIntoConstraints = NO;
        _playedProgressView.progressTintColor = HostAccent();
        _playedProgressView.trackTintColor = UIColor.clearColor;
        _playedProgressView.userInteractionEnabled = NO;
        _playedProgressView.accessibilityIdentifier = @"media-drama-progress";
        [_seekHitArea addSubview:_playedProgressView];

        // D1: Transient time pill (sibling glass behind UILabel — never inside UILabel)
        _timePillGlass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.54], 10.0);
        _timePillGlass.translatesAutoresizingMaskIntoConstraints = NO;
        _timePillGlass.userInteractionEnabled = NO;
        _timePillGlass.hidden = YES;
        _timePillGlass.layer.borderWidth = 0.6;
        _timePillGlass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
        [self.contentView addSubview:_timePillGlass];

        _timeLabel = [UILabel new];
        _timeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _timeLabel.font = HostTabularDigitFont(11.5, UIFontWeightSemibold, UIFontTextStyleCaption2);
        _timeLabel.textColor = UIColor.whiteColor;
        _timeLabel.backgroundColor = UIColor.clearColor;
        _timeLabel.hidden = YES;
        _timeLabel.accessibilityIdentifier = @"media-drama-time-label";
        [self.contentView addSubview:_timeLabel];

        // Keep the video above the metadata, progress and collapsed action rail.
        UILayoutGuide *metadataRow = [UILayoutGuide new];
        [self.contentView addLayoutGuide:metadataRow];
        NSLayoutConstraint *compactMetadata = [_episodeBadge.topAnchor constraintEqualToAnchor:metadataRow.topAnchor];
        compactMetadata.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[
            [_videoHost.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_videoHost.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [_videoHost.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [_videoHost.bottomAnchor constraintEqualToAnchor:metadataRow.topAnchor constant:-8],
            [_spinner.centerXAnchor constraintEqualToAnchor:_videoHost.centerXAnchor],
            [_spinner.centerYAnchor constraintEqualToAnchor:_videoHost.centerYAnchor],

            [metadataRow.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:ShortDramaControlInset],
            [metadataRow.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-(ShortDramaControlInset + kHostMinTouchTarget + 12)],
            [metadataRow.bottomAnchor constraintEqualToAnchor:_seekHitArea.topAnchor constant:-ShortDramaFooterSpacing],
            [metadataRow.heightAnchor constraintGreaterThanOrEqualToConstant:kHostMinTouchTarget],
            [_episodeBadge.topAnchor constraintGreaterThanOrEqualToAnchor:metadataRow.topAnchor],
            compactMetadata,
            [_episodeBadge.leadingAnchor constraintEqualToAnchor:metadataRow.leadingAnchor],
            [_episodeBadge.trailingAnchor constraintLessThanOrEqualToAnchor:_timePillGlass.leadingAnchor constant:-8],
            [_episodeBadge.bottomAnchor constraintEqualToAnchor:_titleLabel.topAnchor constant:-8],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:metadataRow.leadingAnchor],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:metadataRow.trailingAnchor],
            [_titleLabel.bottomAnchor constraintEqualToAnchor:metadataRow.bottomAnchor],

            [_seekHitArea.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:ShortDramaControlInset],
            [_seekHitArea.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-ShortDramaControlInset],
            [_seekHitArea.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-ShortDramaProgressBottomInset],
            [_seekHitArea.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_bufferProgressView.leadingAnchor constraintEqualToAnchor:_seekHitArea.leadingAnchor],
            [_bufferProgressView.trailingAnchor constraintEqualToAnchor:_seekHitArea.trailingAnchor],
            [_bufferProgressView.centerYAnchor constraintEqualToAnchor:_seekHitArea.centerYAnchor],
            [_bufferProgressView.heightAnchor constraintEqualToConstant:3],
            [_playedProgressView.leadingAnchor constraintEqualToAnchor:_seekHitArea.leadingAnchor],
            [_playedProgressView.trailingAnchor constraintEqualToAnchor:_seekHitArea.trailingAnchor],
            [_playedProgressView.centerYAnchor constraintEqualToAnchor:_seekHitArea.centerYAnchor],
            [_playedProgressView.heightAnchor constraintEqualToConstant:3],

            [_timeLabel.centerYAnchor constraintEqualToAnchor:_episodeBadge.centerYAnchor],
            [_timePillGlass.trailingAnchor constraintEqualToAnchor:metadataRow.trailingAnchor],
            [_timePillGlass.leadingAnchor constraintEqualToAnchor:_timeLabel.leadingAnchor constant:-10],
            [_timePillGlass.trailingAnchor constraintEqualToAnchor:_timeLabel.trailingAnchor constant:10],
            [_timePillGlass.topAnchor constraintEqualToAnchor:_timeLabel.topAnchor constant:-4],
            [_timePillGlass.bottomAnchor constraintEqualToAnchor:_timeLabel.bottomAnchor constant:4],
        ]];

        // Failure card
        _failureView = [UIView new];
        _failureView.translatesAutoresizingMaskIntoConstraints = NO;
        HostStyleVideoOverlayGlassContainer(_failureView, kHostRadiusCard);
        _failureView.hidden = YES;
        [self.contentView addSubview:_failureView];

        _failureLabel = [UILabel new];
        _failureLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _failureLabel.font = HostRoundedFont(15.0, UIFontWeightSemibold, UIFontTextStyleSubheadline);
        _failureLabel.adjustsFontForContentSizeCategory = YES;
        _failureLabel.textColor = UIColor.whiteColor;
        _failureLabel.numberOfLines = 0;
        _failureLabel.textAlignment = NSTextAlignmentCenter;
        [_failureView addSubview:_failureLabel];

        _failureRetryButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _failureRetryButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_failureRetryButton setTitle:@"重试播放" forState:UIControlStateNormal];
        _failureRetryButton.titleLabel.font = HostRoundedFont(16.0, UIFontWeightSemibold, UIFontTextStyleCallout);
        _failureRetryButton.titleLabel.adjustsFontForContentSizeCategory = YES;
        [_failureRetryButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _failureRetryButton.backgroundColor = HostAccent();
        HostApplyContinuousCorners(_failureRetryButton, kHostRadiusChip);
        HostInstallPressFeedback(_failureRetryButton);
        _failureRetryButton.accessibilityLabel = @"重试播放此集";
        _failureRetryButton.accessibilityIdentifier = @"media-drama-retry";
        [_failureView addSubview:_failureRetryButton];

        _failureStandardButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _failureStandardButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_failureStandardButton setTitle:@"用标准播放器打开" forState:UIControlStateNormal];
        _failureStandardButton.titleLabel.font = HostRoundedFont(16.0, UIFontWeightSemibold, UIFontTextStyleCallout);
        _failureStandardButton.titleLabel.adjustsFontForContentSizeCategory = YES;
        [_failureStandardButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _failureStandardButton.backgroundColor = [UIColor colorWithWhite:1 alpha:0.16];
        HostApplyContinuousCorners(_failureStandardButton, kHostRadiusChip);
        HostInstallPressFeedback(_failureStandardButton);
        _failureStandardButton.accessibilityLabel = @"用标准播放器打开此集";
        _failureStandardButton.accessibilityIdentifier = @"media-drama-open-standard";
        [_failureView addSubview:_failureStandardButton];

        [NSLayoutConstraint activateConstraints:@[
            [_failureView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [_failureView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_failureView.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.leadingAnchor constant:28],
            [_failureView.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-28],
            [_failureLabel.topAnchor constraintEqualToAnchor:_failureView.topAnchor constant:20],
            [_failureLabel.leadingAnchor constraintEqualToAnchor:_failureView.leadingAnchor constant:20],
            [_failureLabel.trailingAnchor constraintEqualToAnchor:_failureView.trailingAnchor constant:-20],
            [_failureRetryButton.topAnchor constraintEqualToAnchor:_failureLabel.bottomAnchor constant:16],
            [_failureRetryButton.leadingAnchor constraintEqualToAnchor:_failureView.leadingAnchor constant:20],
            [_failureRetryButton.trailingAnchor constraintEqualToAnchor:_failureView.trailingAnchor constant:-20],
            [_failureRetryButton.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_failureStandardButton.topAnchor constraintEqualToAnchor:_failureRetryButton.bottomAnchor constant:10],
            [_failureStandardButton.leadingAnchor constraintEqualToAnchor:_failureView.leadingAnchor constant:20],
            [_failureStandardButton.trailingAnchor constraintEqualToAnchor:_failureView.trailingAnchor constant:-20],
            [_failureStandardButton.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_failureStandardButton.bottomAnchor constraintEqualToAnchor:_failureView.bottomAnchor constant:-20],
        ]];

        // D4: End-of-last-episode completion card
        _completedView = [UIView new];
        _completedView.translatesAutoresizingMaskIntoConstraints = NO;
        HostStyleVideoOverlayGlassContainer(_completedView, kHostRadiusCard);
        _completedView.hidden = YES;
        _completedView.accessibilityIdentifier = @"media-drama-completed-card";
        [self.contentView addSubview:_completedView];

        UILabel *doneTitle = [UILabel new];
        doneTitle.translatesAutoresizingMaskIntoConstraints = NO;
        doneTitle.text = @"已播完";
        doneTitle.font = HostDesignRoundedFont(18.0, UIFontWeightBold, UIFontTextStyleHeadline);
        doneTitle.textColor = UIColor.whiteColor;
        doneTitle.textAlignment = NSTextAlignmentCenter;
        [_completedView addSubview:doneTitle];

        _completedCloseButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _completedCloseButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_completedCloseButton setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
        _completedCloseButton.tintColor = [UIColor colorWithWhite:1.0 alpha:0.8];
        _completedCloseButton.accessibilityLabel = @"关闭播完提示";
        _completedCloseButton.accessibilityIdentifier = @"media-drama-completed-close";
        [_completedView addSubview:_completedCloseButton];

        _replayCurrentButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _replayCurrentButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_replayCurrentButton setTitle:@"重播本集" forState:UIControlStateNormal];
        _replayCurrentButton.titleLabel.font = HostRoundedFont(15.0, UIFontWeightSemibold, UIFontTextStyleSubheadline);
        _replayCurrentButton.titleLabel.adjustsFontForContentSizeCategory = YES;
        [_replayCurrentButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _replayCurrentButton.backgroundColor = HostAccent();
        HostApplyContinuousCorners(_replayCurrentButton, kHostRadiusChip);
        HostInstallPressFeedback(_replayCurrentButton);
        _replayCurrentButton.accessibilityIdentifier = @"media-drama-replay-current";
        [_completedView addSubview:_replayCurrentButton];

        _replayFirstButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _replayFirstButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_replayFirstButton setTitle:@"从第 1 集重播" forState:UIControlStateNormal];
        _replayFirstButton.titleLabel.font = HostRoundedFont(15.0, UIFontWeightSemibold, UIFontTextStyleSubheadline);
        _replayFirstButton.titleLabel.adjustsFontForContentSizeCategory = YES;
        [_replayFirstButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _replayFirstButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        HostApplyContinuousCorners(_replayFirstButton, kHostRadiusChip);
        HostInstallPressFeedback(_replayFirstButton);
        _replayFirstButton.accessibilityIdentifier = @"media-drama-replay-first";
        [_completedView addSubview:_replayFirstButton];

        [NSLayoutConstraint activateConstraints:@[
            [_completedView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [_completedView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_completedView.widthAnchor constraintEqualToConstant:248],
            [doneTitle.topAnchor constraintEqualToAnchor:_completedView.topAnchor constant:18],
            [doneTitle.centerXAnchor constraintEqualToAnchor:_completedView.centerXAnchor],
            [_completedCloseButton.topAnchor constraintEqualToAnchor:_completedView.topAnchor constant:6],
            [_completedCloseButton.trailingAnchor constraintEqualToAnchor:_completedView.trailingAnchor constant:-6],
            [_completedCloseButton.widthAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_completedCloseButton.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_replayCurrentButton.topAnchor constraintEqualToAnchor:doneTitle.bottomAnchor constant:16],
            [_replayCurrentButton.leadingAnchor constraintEqualToAnchor:_completedView.leadingAnchor constant:18],
            [_replayCurrentButton.trailingAnchor constraintEqualToAnchor:_completedView.trailingAnchor constant:-18],
            [_replayCurrentButton.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_replayFirstButton.topAnchor constraintEqualToAnchor:_replayCurrentButton.bottomAnchor constant:10],
            [_replayFirstButton.leadingAnchor constraintEqualToAnchor:_completedView.leadingAnchor constant:18],
            [_replayFirstButton.trailingAnchor constraintEqualToAnchor:_completedView.trailingAnchor constant:-18],
            [_replayFirstButton.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],
            [_replayFirstButton.bottomAnchor constraintEqualToAnchor:_completedView.bottomAnchor constant:-18],
        ]];
    }
    return self;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != self.seekPan) return [super gestureRecognizerShouldBegin:gesture];
    CGPoint velocity = [self.seekPan velocityInView:self.seekHitArea];
    return fabs(velocity.x) > fabs(velocity.y) && self.previewTime && self.previewTime(0).length > 0;
}

- (void)dragProgress:(UIPanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateBegan) self.progressBeforeDrag = self.playedProgressView.progress;
    CGFloat width = MAX(1, CGRectGetWidth(self.seekHitArea.bounds));
    float ratio = MIN(1, MAX(0, [pan locationInView:self.seekHitArea].x / width));
    NSString *time = self.previewTime ? self.previewTime(ratio) : nil;
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        if (!time.length) return;
        self.timeHideGeneration++;
        self.timeLabel.text = time;
        self.timeLabel.hidden = self.timePillGlass.hidden = NO;
        self.timeLabel.alpha = self.timePillGlass.alpha = 1;
        self.playedProgressView.progress = ratio;
        return;
    }
    self.timeLabel.hidden = self.timePillGlass.hidden = YES;
    BOOL commit = pan.state == UIGestureRecognizerStateEnded && time.length && self.onTapSeekRatio;
    self.playedProgressView.progress = commit ? ratio : self.progressBeforeDrag;
    if (commit) self.onTapSeekRatio(ratio);
}

- (void)handleSeekBarTap:(UITapGestureRecognizer *)tap {
    CGFloat w = CGRectGetWidth(self.seekHitArea.bounds);
    if (w <= 1) return;
    float ratio = (float)MIN(1.0, MAX(0.0, [tap locationInView:self.seekHitArea].x / w));
    if (self.onTapSeekRatio) self.onTapSeekRatio(ratio);
}

- (void)updateProgress:(float)played buffered:(float)buffered elapsedText:(NSString *)elapsed durationText:(NSString *)duration showTimeBriefly:(BOOL)showTime {
    if (self.seekPan.state == UIGestureRecognizerStateBegan || self.seekPan.state == UIGestureRecognizerStateChanged) return;
    [self.playedProgressView setProgress:isfinite(played) ? MIN(1.0f, MAX(0.0f, played)) : 0.0f animated:NO];
    [self.bufferProgressView setProgress:isfinite(buffered) ? MIN(1.0f, MAX(0.0f, buffered)) : 0.0f animated:NO];
    if (showTime && elapsed.length && duration.length) {
        self.timeHideGeneration++;
        NSUInteger gen = self.timeHideGeneration;
        self.timeLabel.text = [NSString stringWithFormat:@"%@ / %@", elapsed, duration];
        self.timeLabel.hidden = NO;
        self.timePillGlass.hidden = NO;
        self.timeLabel.alpha = 1.0;
        self.timePillGlass.alpha = 1.0;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2000 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            ShortDramaFeedCell *owner = weakSelf;
            if (!owner || owner.timeHideGeneration != gen) return;
            [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0.0 : 0.2 animations:^{
                owner.timeLabel.alpha = 0.0;
                owner.timePillGlass.alpha = 0.0;
            } completion:^(__unused BOOL finished) {
                if (owner.timeHideGeneration == gen) {
                    owner.timeLabel.hidden = YES;
                    owner.timePillGlass.hidden = YES;
                }
            }];
        });
    }
}

- (void)showFailureWithReason:(NSString *)reason canOpenInStandardPlayer:(BOOL)canOpen {
    self.failureLabel.text = reason.length ? reason : @"无法播放此集";
    self.failureStandardButton.hidden = !canOpen;
    self.failureView.hidden = NO;
    self.completedView.hidden = YES;
}

- (void)hideFailure {
    self.failureView.hidden = YES;
}

- (void)showCompletedCard:(BOOL)show {
    self.completedView.hidden = !show;
    if (show) {
        [self.contentView bringSubviewToFront:self.completedView];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.attachedLayer && self.attachedLayer.superlayer == self.videoHost.layer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.attachedLayer.frame = self.videoHost.bounds;
        [CATransaction commit];
    }
}

- (void)attachPlayerLayer:(AVPlayerLayer *)layer {
    if (self.attachedLayer == layer && (!layer || layer.superlayer == self.videoHost.layer)) {
        [self setNeedsLayout];
        return;
    }
    // A prepared/reused cell may still remember a layer that has already moved
    // to the visible cell. It must not detach the new owner's video.
    if (self.attachedLayer.superlayer == self.videoHost.layer) [self.attachedLayer removeFromSuperlayer];
    self.attachedLayer = layer;
    if (layer) {
        [self.contentView layoutIfNeeded];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.frame = self.videoHost.bounds;
        [self.videoHost.layer addSublayer:layer];
        [CATransaction commit];
    }
    [self setNeedsLayout];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    [self attachPlayerLayer:nil];
    [self.spinner stopAnimating];
    [self hideFailure];
    [self showCompletedCard:NO];
    self.timeLabel.hidden = YES;
    self.timePillGlass.hidden = YES;
    self.seekPan.enabled = NO;
    self.seekPan.enabled = YES;
    self.timeHideGeneration++;
    [self.playedProgressView setProgress:0 animated:NO];
    [self.bufferProgressView setProgress:0 animated:NO];
    self.previewTime = nil;
    self.onTapSeekRatio = nil;
}
@end

@interface ShortDramaVerticalFeedController () <UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout, UIGestureRecognizerDelegate, AVPictureInPictureControllerDelegate, PlaybackSession, MediaPlaybackCicadaAdapterDelegate>
@property (nonatomic, copy) NSString *dramaTitle;
@property (nonatomic, copy) NSArray<NSDictionary *> *episodes;
@property (nonatomic, assign) NSInteger activeIndex;
@property (nonatomic, assign) NSInteger entryIndex;
@property (nonatomic, copy, nullable) ShortDramaEpisodeResolver episodeResolver;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, ShortDramaPlayerSlot *> *playerPool;
@property (nonatomic, strong) NSMutableArray<AVPlayer *> *reusablePlayerPool;
@property (nonatomic, strong) MPVolumeView *hiddenVolumeView;
@property (nonatomic, strong) UIButton *dlnaButton;
@property (nonatomic, assign) CGFloat verticalPanStartBrightness;
@property (nonatomic, assign) float verticalPanStartVolume;
@property (nonatomic, assign) NSInteger verticalPanMode; // 0=none, 1=brightness, 2=volume
@property (nonatomic, assign) BOOL previousIdleTimerDisabled;
@property (nonatomic, assign) BOOL idleTimerSaved;
@property (nonatomic, assign) BOOL fillScreenGravity;
@property (nonatomic, assign) CGSize lastLayoutSize;
@property (nonatomic, assign) BOOL feedActive;
@property (nonatomic, strong, nullable) id progressObserver;
@property (nonatomic, weak, nullable) AVPlayer *observedPlayer;
// Overlay controls
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIButton *gravityButton;
@property (nonatomic, strong) UIButton *lockButton;
@property (nonatomic, strong) UIButton *rateButton;
@property (nonatomic, strong) UIButton *favoriteButton;
@property (nonatomic, strong) UIButton *shareButton;
@property (nonatomic, strong) UIButton *subtitleButton;
@property (nonatomic, strong) UIButton *drawerButton;
// D2/D7 state & feedback (sibling glass behind UILabel/UIImageView)
@property (nonatomic, assign) BOOL screenLocked;
@property (nonatomic, assign) float currentPlaybackRate;
@property (nonatomic, assign) BOOL longPressActive;
@property (nonatomic, strong) UIVisualEffectView *pauseBadgeGlass;
@property (nonatomic, strong) UIImageView *pauseBadgeIcon;
@property (nonatomic, assign) NSUInteger pauseBadgeGeneration;
@property (nonatomic, strong) UIVisualEffectView *feedbackGlass;
@property (nonatomic, strong) UILabel *feedbackLabel;
@property (nonatomic, assign) NSUInteger feedbackGeneration;
@property (nonatomic, strong, nullable) UIButton *pipButton;
@property (nonatomic, strong) UIButton *rightRailToggleButton;
@property (nonatomic, assign) BOOL rightRailExpanded;
- (void)applyRightRailExpanded:(BOOL)expanded animated:(BOOL)animated;
@property (nonatomic, strong, nullable) AVPictureInPictureController *pipController;
@property (nonatomic, assign) BOOL pictureInPictureActive;
@property (nonatomic, assign) BOOL pictureInPictureExitPending;
@property (nonatomic, weak, nullable) id<CCTVPlaybackEngine> pipOwnerMPVAdapter;
@property (nonatomic, assign) BOOL backgroundAudioSuspendedVideo;
@property (nonatomic, assign) BOOL pausedForBackground;
- (void)attachPiPControllerToSlot:(nullable ShortDramaPlayerSlot *)slot;
- (void)updateNowPlayingInfo;
- (void)teardownFeed;
- (void)persistSlotProgress:(ShortDramaPlayerSlot *)slot completed:(BOOL)completed;
- (void)installProgressObserverForSlot:(ShortDramaPlayerSlot *)slot;
- (void)removeProgressObserver;
- (void)refreshSubtitleButtonVisibilityForSlot:(nullable ShortDramaPlayerSlot *)slot;
- (void)updateGravityButtonAppearance;
- (void)refreshProgressUIForSlot:(nullable ShortDramaPlayerSlot *)slot showTimeBriefly:(BOOL)showTimeBriefly;
- (void)updateSlidingPoolAroundIndex:(NSInteger)centerIndex;
- (void)prepareSlotForIndex:(NSInteger)index autoPlay:(BOOL)autoPlay;
- (void)startResolveForSlot:(ShortDramaPlayerSlot *)slot index:(NSInteger)index;
- (void)syncActiveIndexForScrollView:(UIScrollView *)scrollView;
- (AVPlayer *)acquirePooledAVPlayer;
- (void)recycleAVPlayer:(nullable AVPlayer *)player;
- (void)updateIdleTimerForPlaybackState:(BOOL)playing;
- (void)trimOffscreenSlotsForMemoryPressure;
- (void)handleVerticalFeedbackPan:(UIPanGestureRecognizer *)pan;
- (void)openDLNACastTapped;
- (void)showFeedback:(NSString *)text;
- (void)showPersistentFeedback:(NSString *)text;
- (BOOL)sessionSeekToTime:(NSTimeInterval)seconds;
- (void)teardownMPVOnSlot:(nullable ShortDramaPlayerSlot *)slot;
- (nullable ShortDramaPlayerSlot *)slotForMPVAdapter:(id)adapter;
- (void)attachMPVViewForSlot:(ShortDramaPlayerSlot *)slot toCell:(ShortDramaFeedCell *)cell;
- (void)handleActiveEpisodeDidFinishPlayback;
@end

@implementation ShortDramaVerticalFeedController

- (instancetype)initWithTitle:(NSString *)dramaTitle
                     episodes:(NSArray<NSDictionary *> *)episodes
                 initialIndex:(NSInteger)initialIndex
              episodeResolver:(ShortDramaEpisodeResolver)resolver {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _dramaTitle = [dramaTitle copy] ?: @"短剧";
        _episodes = [episodes copy] ?: @[];
        _activeIndex = MAX(0, MIN(initialIndex, MAX(0, (NSInteger)_episodes.count - 1)));
        _entryIndex = _activeIndex;
        _episodeResolver = [resolver copy];
        _playerPool = [NSMutableDictionary dictionary];
        _reusablePlayerPool = [NSMutableArray array];
        _feedActive = YES;
        double savedRate = [NSUserDefaults.standardUserDefaults objectForKey:ShortDramaRatePreferenceKey]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:ShortDramaRatePreferenceKey] : 1.0;
        _currentPlaybackRate = (float)(savedRate >= 0.5 && savedRate <= 3.0 ? savedRate : 1.0);
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}

- (NSString *)effectiveFavoriteKey {
    if (self.dramaID.length) return self.dramaID;
    NSString *itemID = [self.historyContext[@"item"][@"id"] description] ?: @"";
    if (itemID.length) return itemID;
    return self.dramaTitle.length ? self.dramaTitle : @"shortdrama";
}

- (BOOL)currentFavoriteState {
    if (self.onToggleFavorite) return self.isFavorite;
    NSArray *saved = [NSUserDefaults.standardUserDefaults arrayForKey:ShortDramaFavoritesPreferenceKey];
    return [saved isKindOfClass:NSArray.class] && [saved containsObject:[self effectiveFavoriteKey]];
}

- (void)updateFavoriteButtonAppearance {
    BOOL fav = [self currentFavoriteState];
    [self.favoriteButton setImage:[UIImage systemImageNamed:fav ? @"heart.fill" : @"heart"] forState:UIControlStateNormal];
    self.favoriteButton.tintColor = fav ? HostAccent() : UIColor.whiteColor;
    self.favoriteButton.accessibilityLabel = fav ? @"取消收藏短剧" : @"收藏短剧";
    self.favoriteButton.accessibilityValue = fav ? @"已收藏" : @"未收藏";
}

- (void)updateRateButtonTitle {
    NSString *label = [NSString stringWithFormat:@"%.2g×", self.currentPlaybackRate];
    [self.rateButton setTitle:label forState:UIControlStateNormal];
    self.rateButton.titleLabel.font = HostTabularDigitFont(12.0, UIFontWeightBold, UIFontTextStyleCaption2);
    self.rateButton.accessibilityValue = label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    MediaInstallPlaybackBackdrop(self.view, [HostPictureInPictureCoordinator posterURLFromContext:self.historyContext]);

    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.scrollDirection = UICollectionViewScrollDirectionVertical;
    layout.minimumLineSpacing = 0;
    layout.minimumInteritemSpacing = 0;

    self.collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    self.collectionView.backgroundColor = UIColor.clearColor;
    self.collectionView.pagingEnabled = YES;
    self.collectionView.showsVerticalScrollIndicator = NO;
    self.collectionView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.accessibilityIdentifier = @"shortdrama.vertical.feed";
    [self.collectionView registerClass:ShortDramaFeedCell.class forCellWithReuseIdentifier:@"drama.cell"];
    [self.view addSubview:self.collectionView];

    // D2: Single-tap play/pause, double-tap ±10s, long-press 2× (coexists with vertical paging)
    UITapGestureRecognizer *singleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSingleTap:)];
    singleTap.cancelsTouchesInView = NO;
    singleTap.delegate = self;

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.cancelsTouchesInView = NO;
    doubleTap.delegate = self;
    [singleTap requireGestureRecognizerToFail:doubleTap];

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    longPress.minimumPressDuration = 0.48;
    longPress.cancelsTouchesInView = NO;
    longPress.allowableMovement = 18;
    longPress.delegate = self;

    [self.view addGestureRecognizer:singleTap];
    [self.view addGestureRecognizer:doubleTap];
    [self.view addGestureRecognizer:longPress];

    // Top-left close
    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(closeBtn, 22.0);
    HostInstallPressFeedback(closeBtn);
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    closeBtn.accessibilityLabel = @"退出短剧沉浸模式";
    closeBtn.accessibilityIdentifier = @"media-drama-close";
    [closeBtn addTarget:self action:@selector(closeFeed) forControlEvents:UIControlEventTouchUpInside];
    self.closeButton = closeBtn;
    [self.view addSubview:closeBtn];

    // Top-right gravity
    UIButton *gravityBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gravityBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(gravityBtn, 22.0);
    HostInstallPressFeedback(gravityBtn);
    gravityBtn.accessibilityLabel = @"画面缩放";
    gravityBtn.accessibilityIdentifier = @"media-drama-gravity";
    [gravityBtn addTarget:self action:@selector(toggleVideoGravity) forControlEvents:UIControlEventTouchUpInside];
    self.gravityButton = gravityBtn;
    [self updateGravityButtonAppearance];
    [self.view addSubview:gravityBtn];

    // D7: Lock button on right rail
    UIButton *lockBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    lockBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(lockBtn, 22.0);
    HostInstallPressFeedback(lockBtn);
    [lockBtn setImage:[UIImage systemImageNamed:@"lock.open"] forState:UIControlStateNormal];
    lockBtn.accessibilityLabel = @"锁定短剧画面与手势";
    lockBtn.accessibilityValue = @"未锁定";
    lockBtn.accessibilityIdentifier = @"media-drama-lock";
    [lockBtn addTarget:self action:@selector(toggleLockTapped) forControlEvents:UIControlEventTouchUpInside];
    self.lockButton = lockBtn;
    [self.view addSubview:lockBtn];

    // D3: Rate button on right rail
    UIButton *rateBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    rateBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(rateBtn, 22.0);
    HostInstallPressFeedback(rateBtn);
    rateBtn.accessibilityLabel = @"切换播放倍速";
    rateBtn.accessibilityIdentifier = @"media-drama-rate";
    [rateBtn addTarget:self action:@selector(cyclePlaybackRate) forControlEvents:UIControlEventTouchUpInside];
    self.rateButton = rateBtn;
    [self updateRateButtonTitle];
    [self.view addSubview:rateBtn];

    // D6: Favorite button on right rail
    UIButton *favBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    favBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(favBtn, 22.0);
    HostInstallPressFeedback(favBtn);
    favBtn.accessibilityIdentifier = @"media-drama-favorite";
    [favBtn addTarget:self action:@selector(toggleFavoriteTapped) forControlEvents:UIControlEventTouchUpInside];
    self.favoriteButton = favBtn;
    [self updateFavoriteButtonAppearance];
    [self.view addSubview:favBtn];

    // D6: Share button on right rail
    UIButton *shareBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    shareBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(shareBtn, 22.0);
    HostInstallPressFeedback(shareBtn);
    [shareBtn setImage:[UIImage systemImageNamed:@"square.and.arrow.up"] forState:UIControlStateNormal];
    shareBtn.accessibilityLabel = @"分享当前剧集";
    shareBtn.accessibilityIdentifier = @"media-drama-share";
    [shareBtn addTarget:self action:@selector(shareCurrentEpisode) forControlEvents:UIControlEventTouchUpInside];
    self.shareButton = shareBtn;
    [self.view addSubview:shareBtn];

    // D9: Subtitle / audio track button (hidden unless active asset has >1 legible/audible options)
    UIButton *subBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    subBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(subBtn, 22.0);
    HostInstallPressFeedback(subBtn);
    [subBtn setImage:[UIImage systemImageNamed:@"captions.bubble"] forState:UIControlStateNormal];
    subBtn.accessibilityLabel = @"切换字幕或音轨";
    subBtn.accessibilityIdentifier = @"media-drama-subtitle";
    subBtn.hidden = YES;
    [subBtn addTarget:self action:@selector(showSubtitleSelectionSheet) forControlEvents:UIControlEventTouchUpInside];
    self.subtitleButton = subBtn;
    [self.view addSubview:subBtn];

    // Bottom-right episode drawer
    UIButton *drawerBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    drawerBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(drawerBtn, 22.0);
    HostInstallPressFeedback(drawerBtn);
    [drawerBtn setImage:[UIImage systemImageNamed:@"list.bullet"] forState:UIControlStateNormal];
    drawerBtn.accessibilityLabel = @"选集抽屉";
    drawerBtn.accessibilityIdentifier = @"media-drama-drawer";
    [drawerBtn addTarget:self action:@selector(showEpisodeDrawer) forControlEvents:UIControlEventTouchUpInside];
    self.drawerButton = drawerBtn;
    [self.view addSubview:drawerBtn];

    // D2: Centered transient pause/play indicator (sibling glass behind UIImageView)
    self.pauseBadgeGlass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.54], 32.0);
    self.pauseBadgeGlass.translatesAutoresizingMaskIntoConstraints = NO;
    self.pauseBadgeGlass.userInteractionEnabled = NO;
    self.pauseBadgeGlass.hidden = YES;
    [self.view addSubview:self.pauseBadgeGlass];

    self.pauseBadgeIcon = [UIImageView new];
    self.pauseBadgeIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.pauseBadgeIcon.tintColor = UIColor.whiteColor;
    self.pauseBadgeIcon.contentMode = UIViewContentModeCenter;
    self.pauseBadgeIcon.hidden = YES;
    self.pauseBadgeIcon.accessibilityIdentifier = @"media-drama-pause-indicator";
    [self.view addSubview:self.pauseBadgeIcon];

    // D2: Top transient gesture feedback pill (sibling glass behind UILabel — never inside UILabel)
    self.feedbackGlass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.56], 16.0);
    self.feedbackGlass.translatesAutoresizingMaskIntoConstraints = NO;
    self.feedbackGlass.userInteractionEnabled = NO;
    self.feedbackGlass.hidden = YES;
    self.feedbackGlass.layer.borderWidth = 0.65;
    self.feedbackGlass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [self.view addSubview:self.feedbackGlass];

    self.feedbackLabel = [UILabel new];
    self.feedbackLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.feedbackLabel.font = HostRoundedFont(14.0, UIFontWeightSemibold, UIFontTextStyleSubheadline);
    self.feedbackLabel.adjustsFontForContentSizeCategory = YES;
    self.feedbackLabel.textColor = UIColor.whiteColor;
    self.feedbackLabel.backgroundColor = UIColor.clearColor;
    self.feedbackLabel.textAlignment = NSTextAlignmentCenter;
    self.feedbackLabel.hidden = YES;
    self.feedbackLabel.accessibilityIdentifier = @"media-drama-gesture-feedback";
    [self.view addSubview:self.feedbackLabel];

    UIButton *pipBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    pipBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(pipBtn, 22.0);
    HostInstallPressFeedback(pipBtn);
    [pipBtn setImage:[UIImage systemImageNamed:@"pip.enter"] forState:UIControlStateNormal];
    pipBtn.accessibilityIdentifier = @"media-drama-pip";
    pipBtn.accessibilityLabel = @"开启画中画";
    pipBtn.accessibilityHint = @"切换短剧至系统画中画悬浮窗";
    pipBtn.hidden = !AVPictureInPictureController.isPictureInPictureSupported;
    [pipBtn addTarget:self action:@selector(togglePictureInPicture) forControlEvents:UIControlEventTouchUpInside];
    self.pipButton = pipBtn;

    UIButton *railToggleBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    railToggleBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(railToggleBtn, 22.0);
    HostInstallPressFeedback(railToggleBtn);
    [railToggleBtn setImage:[UIImage systemImageNamed:@"ellipsis"] forState:UIControlStateNormal];
    railToggleBtn.accessibilityIdentifier = @"media-drama-rail-toggle";
    railToggleBtn.accessibilityLabel = @"展开操作栏";
    railToggleBtn.accessibilityHint = @"展开或收起右侧播放控制按钮";
    [railToggleBtn addTarget:self action:@selector(toggleRightRailExpanded) forControlEvents:UIControlEventTouchUpInside];
    self.rightRailToggleButton = railToggleBtn;

    UIButton *dlnaBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    dlnaBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(dlnaBtn, 22.0);
    HostInstallPressFeedback(dlnaBtn);
    [dlnaBtn setImage:[UIImage systemImageNamed:@"tv.badge.wifi"] forState:UIControlStateNormal];
    dlnaBtn.accessibilityIdentifier = @"media-drama-dlna";
    dlnaBtn.accessibilityLabel = @"DLNA 投屏";
    [dlnaBtn addTarget:self action:@selector(openDLNACastTapped) forControlEvents:UIControlEventTouchUpInside];
    self.dlnaButton = dlnaBtn;

    UIStackView *rightRail = [[UIStackView alloc] initWithArrangedSubviews:@[lockBtn, rateBtn, favBtn, shareBtn, subBtn, pipBtn, dlnaBtn, drawerBtn, railToggleBtn]];
    rightRail.translatesAutoresizingMaskIntoConstraints = NO;
    rightRail.axis = UILayoutConstraintAxisVertical;
    rightRail.alignment = UIStackViewAlignmentCenter;
    rightRail.spacing = 5;
    [self.view addSubview:rightRail];

    for (UIButton *b in @[closeBtn, gravityBtn, lockBtn, rateBtn, favBtn, shareBtn, subBtn, pipBtn, dlnaBtn, drawerBtn, railToggleBtn]) {
        [b.widthAnchor constraintEqualToConstant:kHostMinTouchTarget].active = YES;
        NSLayoutConstraint *height = [b.heightAnchor constraintEqualToConstant:kHostMinTouchTarget];
        height.priority = 999; // Hidden stack items collapse to zero.
        height.active = YES;
    }
    [self applyRightRailExpanded:YES animated:NO];

    self.hiddenVolumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 1, 1)];
    self.hiddenVolumeView.alpha = 0.001;
    self.hiddenVolumeView.userInteractionEnabled = NO;
    [self.view addSubview:self.hiddenVolumeView];

    UIPanGestureRecognizer *verticalPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleVerticalFeedbackPan:)];
    verticalPan.maximumNumberOfTouches = 1;
    verticalPan.cancelsTouchesInView = NO;
    verticalPan.delegate = self;
    [self.view addGestureRecognizer:verticalPan];

    [NSLayoutConstraint activateConstraints:@[
        [closeBtn.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:ShortDramaControlInset],
        [closeBtn.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [gravityBtn.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-ShortDramaControlInset],
        [gravityBtn.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [self.collectionView.topAnchor constraintEqualToAnchor:closeBtn.bottomAnchor constant:8],
        [self.collectionView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [self.collectionView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        [self.collectionView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [rightRail.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-ShortDramaControlInset],
        [rightRail.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor
                                                 constant:-(ShortDramaProgressBottomInset + kHostMinTouchTarget + ShortDramaFooterSpacing)],

        [self.pauseBadgeGlass.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.pauseBadgeGlass.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.pauseBadgeGlass.widthAnchor constraintEqualToConstant:64],
        [self.pauseBadgeGlass.heightAnchor constraintEqualToConstant:64],
        [self.pauseBadgeIcon.centerXAnchor constraintEqualToAnchor:self.pauseBadgeGlass.centerXAnchor],
        [self.pauseBadgeIcon.centerYAnchor constraintEqualToAnchor:self.pauseBadgeGlass.centerYAnchor],

        [self.feedbackLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.feedbackLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:16],
        [self.feedbackLabel.heightAnchor constraintGreaterThanOrEqualToConstant:34],
        [self.feedbackGlass.leadingAnchor constraintEqualToAnchor:self.feedbackLabel.leadingAnchor constant:-16],
        [self.feedbackGlass.trailingAnchor constraintEqualToAnchor:self.feedbackLabel.trailingAnchor constant:16],
        [self.feedbackGlass.topAnchor constraintEqualToAnchor:self.feedbackLabel.topAnchor],
        [self.feedbackGlass.bottomAnchor constraintEqualToAnchor:self.feedbackLabel.bottomAnchor],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handlePlaybackEnded:) name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handlePlaybackFailed:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleApplicationDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleApplicationWillEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(trimOffscreenSlotsForMemoryPressure) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(trimOffscreenSlotsForMemoryPressure) name:HostMemoryBudgetDidTrimNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleEnginePictureInPictureDidStart:) name:HostEnginePictureInPictureDidStartNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleEnginePictureInPictureDidStop:) name:HostEnginePictureInPictureDidStopNotification object:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize size = self.collectionView.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;
    if (!CGSizeEqualToSize(self.lastLayoutSize, size)) {
        self.lastLayoutSize = size;
        [self.collectionView.collectionViewLayout invalidateLayout];
        [self.collectionView layoutIfNeeded];
        if (self.episodes.count > 0 && self.activeIndex >= 0 && self.activeIndex < (NSInteger)self.episodes.count) {
            CGPoint targetOffset = CGPointMake(0, self.activeIndex * size.height);
            [self.collectionView setContentOffset:targetOffset animated:NO];
        }
    }
}

#pragma mark - Helpers & Feedback

- (NSString *)formatShortTime:(NSTimeInterval)seconds {
    if (!isfinite(seconds) || seconds < 0) return @"00:00";
    NSInteger s = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)(s / 60), (long)(s % 60)];
}

- (void)showFeedback:(NSString *)text {
    self.feedbackGeneration++;
    NSUInteger gen = self.feedbackGeneration;
    self.feedbackLabel.text = text;
    self.feedbackLabel.hidden = NO;
    self.feedbackGlass.hidden = NO;
    self.feedbackLabel.alpha = 1.0;
    self.feedbackGlass.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(900 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        ShortDramaVerticalFeedController *owner = weakSelf;
        if (!owner || owner.feedbackGeneration != gen) return;
        [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0.0 : 0.2 animations:^{
            owner.feedbackLabel.alpha = 0.0;
            owner.feedbackGlass.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            if (owner.feedbackGeneration == gen) {
                owner.feedbackLabel.hidden = YES;
                owner.feedbackGlass.hidden = YES;
            }
        }];
    });
}

- (void)showPersistentFeedback:(NSString *)text {
    self.feedbackGeneration++;
    self.feedbackLabel.text = text;
    self.feedbackLabel.hidden = NO;
    self.feedbackGlass.hidden = NO;
    self.feedbackLabel.alpha = 1.0;
    self.feedbackGlass.alpha = 1.0;
}

- (void)flashPauseBadgeWithSymbol:(NSString *)symbol {
    self.pauseBadgeGeneration++;
    NSUInteger gen = self.pauseBadgeGeneration;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:26 weight:UIImageSymbolWeightBold];
    self.pauseBadgeIcon.image = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    self.pauseBadgeGlass.hidden = NO;
    self.pauseBadgeIcon.hidden = NO;
    self.pauseBadgeGlass.alpha = 1.0;
    self.pauseBadgeIcon.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        ShortDramaVerticalFeedController *owner = weakSelf;
        if (!owner || owner.pauseBadgeGeneration != gen) return;
        [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0.0 : 0.18 animations:^{
            owner.pauseBadgeGlass.alpha = 0.0;
            owner.pauseBadgeIcon.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            if (owner.pauseBadgeGeneration == gen) {
                owner.pauseBadgeGlass.hidden = YES;
                owner.pauseBadgeIcon.hidden = YES;
            }
        }];
    });
}

- (void)applyRateToSlot:(ShortDramaPlayerSlot *)slot rate:(float)rate {
    if (!slot) return;
    if (slot.mpvAdapter) {
        [slot.mpvAdapter setRate:rate];
        return;
    }
    if (!slot.player) return;
    slot.player.defaultRate = rate;
    if (slot.player.timeControlStatus == AVPlayerTimeControlStatusPlaying || slot.player.rate > 0) {
        slot.player.rate = rate;
    }
}

#pragma mark - D2 Gestures

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    for (UIView *v = touch.view; v && v != self.view; v = v.superview) {
        if ([v isKindOfClass:UIControl.class]) return NO;
    }
    return YES;
}

- (void)handleSingleTap:(UITapGestureRecognizer *)tap {
    if (self.screenLocked) {
        [self showFeedback:@"画面已锁定 · 点按右侧锁图标解锁"];
        return;
    }
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    if (!slot || slot.state != ShortDramaSlotStateReady) return;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
    if (cell && !cell.completedView.hidden) return;
    if (slot.mpvAdapter) {
        if (slot.mpvAdapter.state == MediaPlaybackCicadaAdapterStatePlaying) {
            [slot.mpvAdapter pause];
            [self updateIdleTimerForPlaybackState:NO];
            HostHapticImpactLight();
            [self flashPauseBadgeWithSymbol:@"pause.fill"];
        } else {
            [slot.mpvAdapter setRate:self.currentPlaybackRate];
            [slot.mpvAdapter start];
            [self updateIdleTimerForPlaybackState:YES];
            HostHapticImpactLight();
            [self flashPauseBadgeWithSymbol:@"play.fill"];
        }
        [self updateNowPlayingInfo];
        [self refreshProgressUIForSlot:slot showTimeBriefly:YES];
        return;
    }
    if (slot.player.rate > 0) {
        [slot.player pause];
        [self updateIdleTimerForPlaybackState:NO];
        HostHapticImpactLight();
        [self flashPauseBadgeWithSymbol:@"pause.fill"];
    } else {
        slot.player.defaultRate = self.currentPlaybackRate;
        [slot.player play];
        [self updateIdleTimerForPlaybackState:YES];
        HostHapticImpactLight();
        [self flashPauseBadgeWithSymbol:@"play.fill"];
    }
    [self updateNowPlayingInfo];
    // D1: Briefly show elapsed/duration on tap
    [self refreshProgressUIForSlot:slot showTimeBriefly:YES];
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    if (self.screenLocked) return;
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    if (!slot || slot.state != ShortDramaSlotStateReady) return;
    CGFloat width = CGRectGetWidth(self.view.bounds);
    if (width <= 1) return;
    CGPoint loc = [tap locationInView:self.view];
    NSTimeInterval delta = (loc.x < width * 0.5) ? -10.0 : 10.0;
    if (slot.mpvAdapter) {
        NSTimeInterval cur = slot.mpvAdapter.currentPosition;
        NSTimeInterval dur = slot.mpvAdapter.duration;
        if (!isfinite(cur) || cur < 0) cur = 0;
        NSTimeInterval target = MAX(0, isfinite(dur) && dur > 0 ? MIN(dur, cur + delta) : cur + delta);
        HostHapticImpactLight();
        [slot.mpvAdapter seekToTime:target completion:nil];
        [self showFeedback:delta < 0 ? @"后退 10 秒" : @"快进 10 秒"];
        [self refreshProgressUIForSlot:slot showTimeBriefly:YES];
        return;
    }
    if (!slot.player.currentItem) return;
    NSTimeInterval cur = CMTimeGetSeconds(slot.player.currentTime);
    NSTimeInterval dur = CMTimeGetSeconds(slot.player.currentItem.duration);
    if (!isfinite(cur) || cur < 0) cur = 0;
    NSTimeInterval target = MAX(0, isfinite(dur) && dur > 0 ? MIN(dur, cur + delta) : cur + delta);
    HostHapticImpactLight();
    [slot.player seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    [self showFeedback:delta < 0 ? @"后退 10 秒" : @"快进 10 秒"];
    [self refreshProgressUIForSlot:slot showTimeBriefly:YES];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)press {
    if (self.screenLocked) return;
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    if (!slot || slot.state != ShortDramaSlotStateReady) return;
    if (press.state == UIGestureRecognizerStateBegan) {
        self.longPressActive = YES;
        HostHapticImpactMedium();
        [self applyRateToSlot:slot rate:2.0f];
        [self showPersistentFeedback:@"▶▶ 2.0× 倍速播放中"];
    } else if (press.state == UIGestureRecognizerStateEnded || press.state == UIGestureRecognizerStateCancelled || press.state == UIGestureRecognizerStateFailed) {
        if (!self.longPressActive) return;
        self.longPressActive = NO;
        double saved = [NSUserDefaults.standardUserDefaults objectForKey:ShortDramaRatePreferenceKey]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:ShortDramaRatePreferenceKey] : 1.0;
        self.currentPlaybackRate = (float)(saved >= 0.5 && saved <= 3.0 ? saved : 1.0);
        [self applyRateToSlot:slot rate:self.currentPlaybackRate];
        [self updateRateButtonTitle];
        [self showFeedback:[NSString stringWithFormat:@"恢复 %.2g×", self.currentPlaybackRate]];
    }
}

#pragma mark - D3 / D6 / D7 / D9 Actions

- (void)cyclePlaybackRate {
    if (self.screenLocked) return;
    NSArray<NSNumber *> *rates = @[@0.75, @1.0, @1.25, @1.5, @2.0];
    NSUInteger nextIdx = 1;
    for (NSUInteger i = 0; i < rates.count; i++) {
        if (fabs(rates[i].doubleValue - self.currentPlaybackRate) < 0.05) {
            nextIdx = (i + 1) % rates.count;
            break;
        }
    }
    self.currentPlaybackRate = rates[nextIdx].floatValue;
    [NSUserDefaults.standardUserDefaults setDouble:self.currentPlaybackRate forKey:ShortDramaRatePreferenceKey];
    HostHapticSelection();
    [self updateRateButtonTitle];
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    [self applyRateToSlot:current rate:self.currentPlaybackRate];
    [self showFeedback:[NSString stringWithFormat:@"倍速 %.2g×", self.currentPlaybackRate]];
}

- (void)toggleFavoriteTapped {
    if (self.screenLocked) return;
    HostHapticSelection();
    if (self.onToggleFavorite) {
        self.isFavorite = self.onToggleFavorite();
    } else {
        NSString *key = [self effectiveFavoriteKey];
        NSArray *existing = [NSUserDefaults.standardUserDefaults arrayForKey:ShortDramaFavoritesPreferenceKey];
        NSMutableArray *list = [existing isKindOfClass:NSArray.class] ? [existing mutableCopy] : [NSMutableArray array];
        if ([list containsObject:key]) {
            [list removeObject:key];
            self.isFavorite = NO;
        } else {
            [list addObject:key];
            self.isFavorite = YES;
        }
        [NSUserDefaults.standardUserDefaults setObject:list forKey:ShortDramaFavoritesPreferenceKey];
    }
    [self updateFavoriteButtonAppearance];
    [self showFeedback:[self currentFavoriteState] ? @"已收藏" : @"已取消收藏"];
}

- (void)shareCurrentEpisode {
    if (self.screenLocked) return;
    HostHapticImpactLight();
    NSString *epName = (self.activeIndex >= 0 && self.activeIndex < (NSInteger)self.episodes.count && [self.episodes[(NSUInteger)self.activeIndex][@"name"] isKindOfClass:NSString.class])
        ? self.episodes[(NSUInteger)self.activeIndex][@"name"]
        : [NSString stringWithFormat:@"第 %ld 集", (long)(self.activeIndex + 1)];
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    NSMutableArray *items = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"%@ · %@", self.dramaTitle, epName]];
    if (slot.resolvedURL) [items addObject:slot.resolvedURL];
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.shareButton;
        vc.popoverPresentationController.sourceRect = self.shareButton.bounds;
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)toggleLockTapped {
    HostHapticImpactMedium();
    self.screenLocked = !self.screenLocked;
    self.collectionView.scrollEnabled = !self.screenLocked;
    [self.lockButton setImage:[UIImage systemImageNamed:self.screenLocked ? @"lock.fill" : @"lock.open"] forState:UIControlStateNormal];
    self.lockButton.accessibilityValue = self.screenLocked ? @"已锁定" : @"未锁定";
    UIColor *tint = self.screenLocked ? [HostAccent() colorWithAlphaComponent:0.55] : [UIColor colorWithWhite:0.08 alpha:0.42];
    HostStyleVideoOverlayGlassContainerWithTint(self.lockButton, 22.0, tint);
    self.closeButton.hidden = self.screenLocked;
    self.gravityButton.hidden = self.screenLocked;
    if (self.screenLocked) {
        self.rightRailExpanded = NO;
        self.rightRailToggleButton.hidden = YES;
        self.lockButton.hidden = NO;
        for (UIView *v in @[self.rateButton, self.favoriteButton, self.shareButton, self.subtitleButton, self.pipButton, self.drawerButton]) {
            v.hidden = YES;
        }
    } else {
        self.rightRailToggleButton.hidden = NO;
        [self applyRightRailExpanded:YES animated:NO];
    }
    [self showFeedback:self.screenLocked ? @"已锁定画面与滑动" : @"已解锁"];
}

- (void)toggleRightRailExpanded {
    if (self.screenLocked) return;
    HostHapticSelection();
    [self applyRightRailExpanded:!self.rightRailExpanded animated:YES];
}

- (void)applyRightRailExpanded:(BOOL)expanded animated:(BOOL)animated {
    self.rightRailExpanded = expanded && !self.screenLocked;
    BOOL showItems = self.rightRailExpanded;
    BOOL showPip = showItems && AVPictureInPictureController.isPictureInPictureSupported;
    void (^applyBlock)(void) = ^{
        self.lockButton.hidden = self.screenLocked ? NO : !showItems;
        self.rateButton.hidden = !showItems;
        self.favoriteButton.hidden = !showItems;
        self.shareButton.hidden = !showItems;
        self.dlnaButton.hidden = !showItems;
        self.drawerButton.hidden = !showItems;
        self.pipButton.hidden = !showPip;
        if (showItems) {
            [self refreshSubtitleButtonVisibilityForSlot:self.playerPool[@(self.activeIndex)]];
        } else {
            self.subtitleButton.hidden = YES;
        }
        [self.rightRailToggleButton setImage:[UIImage systemImageNamed:(showItems ? @"chevron.down" : @"ellipsis")] forState:UIControlStateNormal];
        self.rightRailToggleButton.accessibilityLabel = showItems ? @"收起操作栏" : @"展开操作栏";
        self.rightRailToggleButton.accessibilityValue = showItems ? @"已展开" : @"已收起";
    };
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{
            applyBlock();
            [self.view layoutIfNeeded];
        } completion:nil];
    } else {
        applyBlock();
    }
}

- (void)refreshSubtitleButtonVisibilityForSlot:(ShortDramaPlayerSlot *)slot {
    if (self.screenLocked || !self.rightRailExpanded || !slot || !slot.player.currentItem) {
        self.subtitleButton.hidden = YES;
        return;
    }
    AVAsset *asset = slot.player.currentItem.asset;
    AVMediaSelectionGroup *legible = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    AVMediaSelectionGroup *audible = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible];
    BOOL hasMultiple = (legible.options.count > 1) || (audible.options.count > 1) || (legible.options.count == 1 && legible.allowsEmptySelection);
    self.subtitleButton.hidden = !hasMultiple;
}

- (void)showSubtitleSelectionSheet {
    if (self.screenLocked) return;
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    AVPlayerItem *item = slot.player.currentItem;
    if (!item) return;
    AVAsset *asset = item.asset;
    NSMutableArray<HostGlassSheetSection *> *sections = [NSMutableArray array];

    AVMediaSelectionGroup *legible = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    if (legible.options.count > 0) {
        AVMediaSelectionOption *currentSub = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:legible];
        NSMutableArray<HostGlassSheetAction *> *subActions = [NSMutableArray array];
        if (legible.allowsEmptySelection) {
            [subActions addObject:[HostGlassSheetAction actionWithTitle:@"关闭字幕" subtitle:nil value:nil icon:@"captions.bubble" tint:HostSecondaryText() destructive:NO selected:(currentSub == nil) handler:^{
                [item selectMediaOption:nil inMediaSelectionGroup:legible];
            }]];
        }
        for (AVMediaSelectionOption *opt in legible.options) {
            NSString *name = opt.displayName.length ? opt.displayName : @"字幕";
            [subActions addObject:[HostGlassSheetAction actionWithTitle:name subtitle:nil value:nil icon:@"captions.bubble.fill" tint:HostAccent() destructive:NO selected:[opt isEqual:currentSub] handler:^{
                [item selectMediaOption:opt inMediaSelectionGroup:legible];
            }]];
        }
        [sections addObject:[HostGlassSheetSection sectionWithTitle:@"字幕" actions:subActions]];
    }

    AVMediaSelectionGroup *audible = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible];
    if (audible.options.count > 1) {
        AVMediaSelectionOption *currentAud = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:audible];
        NSMutableArray<HostGlassSheetAction *> *audActions = [NSMutableArray array];
        for (AVMediaSelectionOption *opt in audible.options) {
            NSString *name = opt.displayName.length ? opt.displayName : @"音轨";
            [audActions addObject:[HostGlassSheetAction actionWithTitle:name subtitle:nil value:nil icon:@"waveform" tint:HostAccent() destructive:NO selected:[opt isEqual:currentAud] handler:^{
                [item selectMediaOption:opt inMediaSelectionGroup:audible];
            }]];
        }
        [sections addObject:[HostGlassSheetSection sectionWithTitle:@"音轨" actions:audActions]];
    }

    if (!sections.count) return;
    [HostGlassActionSheetViewController presentOn:self
                                            title:@"字幕与音轨"
                                         subtitle:self.dramaTitle
                                        badgeText:nil
                                       badgeColor:nil
                                         sections:sections
                                       sourceView:self.subtitleButton];
}

- (AVLayerVideoGravity)currentVideoGravity {
    return self.fillScreenGravity ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;
}

- (void)updateGravityButtonAppearance {
    BOOL fill = self.fillScreenGravity;
    [self.gravityButton setImage:[UIImage systemImageNamed:fill ? @"aspectratio.fill" : @"aspectratio"]
                        forState:UIControlStateNormal];
    self.gravityButton.accessibilityValue = fill ? @"铺满画面" : @"完整画面";
    self.gravityButton.accessibilityHint = fill ? @"切换为完整画面" : @"切换为铺满画面，可能裁切边缘";
}

- (void)toggleVideoGravity {
    if (self.screenLocked) return;
    self.fillScreenGravity = !self.fillScreenGravity;
    AVLayerVideoGravity gravity = [self currentVideoGravity];
    for (ShortDramaPlayerSlot *slot in self.playerPool.allValues) {
        slot.playerLayer.videoGravity = gravity;
        [slot.mpvAdapter applyVideoGravity:gravity];
    }
    [self updateGravityButtonAppearance];
    [self showFeedback:self.gravityButton.accessibilityValue];
}

#pragma mark - Lifecycle & PlaybackSession

- (void)teardownMPVOnSlot:(nullable ShortDramaPlayerSlot *)slot {
    if (!slot || !slot.mpvAdapter) return;
    MediaPlaybackMPVAdapter *mpv = slot.mpvAdapter;
    mpv.delegate = nil;
    UIView *pv = mpv.playerView;
    if (pv) {
        if (NSThread.isMainThread) [pv removeFromSuperview];
        else dispatch_async(dispatch_get_main_queue(), ^{ [pv removeFromSuperview]; });
    }
    [mpv destroy];
    slot.mpvAdapter = nil;
}

- (nullable ShortDramaPlayerSlot *)slotForMPVAdapter:(id)adapter {
    if (!adapter) return nil;
    for (ShortDramaPlayerSlot *slot in self.playerPool.allValues) {
        if (slot.mpvAdapter == adapter) return slot;
    }
    return nil;
}

- (void)attachMPVViewForSlot:(ShortDramaPlayerSlot *)slot toCell:(ShortDramaFeedCell *)cell {
    if (!slot || !slot.mpvAdapter || !cell) return;
    [cell attachPlayerLayer:nil];
    UIView *pv = slot.mpvAdapter.playerView;
    if (!pv) return;
    pv.translatesAutoresizingMaskIntoConstraints = YES;
    if (pv.superview != cell.videoHost) {
        pv.frame = cell.videoHost.bounds;
        pv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.videoHost insertSubview:pv atIndex:0];
    } else {
        pv.frame = cell.videoHost.bounds;
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    self.pictureInPictureExitPending = NO;
    [HostPictureInPictureCoordinator releaseActivePiPOwner:self];
    if (!self.feedActive) return;
    // Resolve only after the initial page has its final presentation bounds.
    [self.view layoutIfNeeded];
    [self.collectionView layoutIfNeeded];
    [[PlaybackCoordinator shared] acquireSession:(id<PlaybackSession>)self];
    [self updateSlidingPoolAroundIndex:self.activeIndex];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    BOOL mpvPiPActive = current.mpvAdapter && [current.mpvAdapter respondsToSelector:@selector(isPictureInPictureActive)] && [current.mpvAdapter isPictureInPictureActive];
    BOOL pipActive = self.pictureInPictureActive || self.pipController.isPictureInPictureActive || mpvPiPActive;
    [self persistSlotProgress:current completed:NO];
    if (!pipActive && !(self.isBeingDismissed || self.isMovingFromParentViewController || self.navigationController.isBeingDismissed)) {
        [current.player pause];
        [current.mpvAdapter pause];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!(self.isBeingDismissed || self.isMovingFromParentViewController || self.navigationController.isBeingDismissed)) return;
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    BOOL mpvPiPActive = current.mpvAdapter && [current.mpvAdapter respondsToSelector:@selector(isPictureInPictureActive)] && [current.mpvAdapter isPictureInPictureActive];
    BOOL pipActive = self.pictureInPictureActive || self.pipController.isPictureInPictureActive || mpvPiPActive;
    if (pipActive) {
        self.pictureInPictureExitPending = YES;
        if (mpvPiPActive) self.pipOwnerMPVAdapter = current.mpvAdapter;
        __weak typeof(self) weakSelf = self;
        [HostPictureInPictureCoordinator retainActivePiPOwner:self teardownPrevious:^{
            ShortDramaVerticalFeedController *owner = weakSelf;
            if (!owner) return;
            owner.pictureInPictureExitPending = NO;
            [owner teardownFeed];
        }];
    } else {
        [self teardownFeed];
    }
}

- (void)dealloc {
    [self removeProgressObserver];
    [[PlaybackCoordinator shared] releaseSession:(id<PlaybackSession>)self];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    for (ShortDramaPlayerSlot *slot in self.playerPool.allValues) {
        if (slot.resolveCancel) { slot.resolveCancel(); slot.resolveCancel = nil; }
        [self teardownMPVOnSlot:slot];
        [slot.player pause];
        [slot.player replaceCurrentItemWithPlayerItem:nil];
    }
}

- (NSString *)sessionIdentifier { return @"shortdrama.vertical.feed"; }

- (BOOL)sessionHasContent {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    return current && (current.mpvAdapter != nil || current.player.currentItem != nil);
}

- (BOOL)sessionIsPlaying {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    if (!current) return NO;
    if (current.mpvAdapter) return current.mpvAdapter.state == MediaPlaybackCicadaAdapterStatePlaying;
    return current.player.rate > 0;
}

- (BOOL)sessionWantsPlayback {
    return self.feedActive;
}

- (void)sessionPlay {
    if (!self.feedActive) return;
    [self prepareSlotForIndex:self.activeIndex autoPlay:YES];
    [self updateIdleTimerForPlaybackState:YES];
    [self updateNowPlayingInfo];
}

- (void)sessionPause {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    [current.player pause];
    [current.mpvAdapter pause];
    [self updateIdleTimerForPlaybackState:NO];
    [self updateNowPlayingInfo];
}

- (BOOL)sessionSupportsSkipInterval {
    return YES;
}

- (BOOL)sessionSkipByInterval:(NSTimeInterval)interval {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    if (!current) return NO;
    if (current.mpvAdapter) {
        NSTimeInterval pos = current.mpvAdapter.currentPosition;
        NSTimeInterval dur = current.mpvAdapter.duration;
        if (!isfinite(pos)) pos = 0;
        NSTimeInterval target = MAX(0, pos + interval);
        if (isfinite(dur) && dur > 0) target = MIN(dur, target);
        return [self sessionSeekToTime:target];
    }
    if (!current.player.currentItem) return NO;
    NSTimeInterval pos = CMTimeGetSeconds(current.player.currentTime);
    NSTimeInterval dur = CMTimeGetSeconds(current.player.currentItem.duration);
    if (!isfinite(pos)) pos = 0;
    NSTimeInterval target = MAX(0, pos + interval);
    if (isfinite(dur) && dur > 0) target = MIN(dur, target);
    return [self sessionSeekToTime:target];
}

- (BOOL)sessionSeekToTime:(NSTimeInterval)seconds {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    if (!current) return NO;
    if (current.mpvAdapter) {
        [current.mpvAdapter seekToTime:MAX(0, seconds) completion:nil];
        [self updateNowPlayingInfo];
        return YES;
    }
    if (!current.player.currentItem) return NO;
    __weak typeof(self) weakSelf = self;
    __weak ShortDramaPlayerSlot *weakSlot = current;
    [current.player seekToTime:CMTimeMakeWithSeconds(MAX(0, seconds), 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ShortDramaVerticalFeedController *o = weakSelf;
            if (!o) return;
            [o refreshProgressUIForSlot:weakSlot showTimeBriefly:YES];
            [o updateNowPlayingInfo];
        });
    }];
    return YES;
}

- (BOOL)sessionSetRate:(float)rate {
    double clamped = MAX(0.5, MIN(3.0, isfinite(rate) ? (double)rate : 1.0));
    self.currentPlaybackRate = (float)clamped;
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    if (!current) return NO;
    if (current.mpvAdapter) {
        [current.mpvAdapter setRate:(float)clamped];
    } else if (current.player) {
        current.player.defaultRate = (float)clamped;
        if (current.player.rate > 0) current.player.rate = (float)clamped;
    }
    [self updateNowPlayingInfo];
    return YES;
}

- (AVPlayer *)acquirePooledAVPlayer {
    if (self.reusablePlayerPool.count > 0) {
        AVPlayer *reused = self.reusablePlayerPool.lastObject;
        [self.reusablePlayerPool removeLastObject];
        [reused pause];
        return reused;
    }
    return [AVPlayer new];
}

- (void)recycleAVPlayer:(nullable AVPlayer *)player {
    if (!player) return;
    [player pause];
    [player replaceCurrentItemWithPlayerItem:nil];
    if (self.reusablePlayerPool.count < 3 && ![self.reusablePlayerPool containsObject:player]) {
        [self.reusablePlayerPool addObject:player];
    }
}

- (void)updateIdleTimerForPlaybackState:(BOOL)playing {
    BOOL keepAwake = [NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaKeepScreenAwake"]
        ? [NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaKeepScreenAwake"] : YES;
    if (playing && keepAwake) {
        if (!self.idleTimerSaved) {
            self.previousIdleTimerDisabled = UIApplication.sharedApplication.idleTimerDisabled;
            self.idleTimerSaved = YES;
        }
        UIApplication.sharedApplication.idleTimerDisabled = YES;
    } else if (self.idleTimerSaved) {
        UIApplication.sharedApplication.idleTimerDisabled = self.previousIdleTimerDisabled;
        self.idleTimerSaved = NO;
    }
}

- (void)trimOffscreenSlotsForMemoryPressure {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf trimOffscreenSlotsForMemoryPressure]; });
        return;
    }
    for (NSNumber *key in self.playerPool.allKeys.copy) {
        if (key.integerValue == self.activeIndex) continue;
        ShortDramaPlayerSlot *evicted = self.playerPool[key];
        if (evicted.resolveCancel) { evicted.resolveCancel(); evicted.resolveCancel = nil; }
        evicted.state = ShortDramaSlotStateCancelled;
        [self teardownMPVOnSlot:evicted];
        [evicted.playerLayer removeFromSuperlayer];
        [self recycleAVPlayer:evicted.player];
        [self.playerPool removeObjectForKey:key];
    }
    [self.reusablePlayerPool removeAllObjects];
}

- (void)openDLNACastTapped {
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    NSDictionary *ep = (self.activeIndex >= 0 && self.activeIndex < (NSInteger)self.episodes.count) ? self.episodes[(NSUInteger)self.activeIndex] : nil;
    NSString *epName = [ep[@"name"] isKindOfClass:NSString.class] ? ep[@"name"] : @"";
    NSString *title = epName.length ? [NSString stringWithFormat:@"%@ · %@", self.dramaTitle ?: @"短剧", epName] : (self.dramaTitle ?: @"短剧");
    [HostDLNACastManager presentPickerFrom:self mediaURL:slot.resolvedURL title:title];
}

- (void)handleVerticalFeedbackPan:(UIPanGestureRecognizer *)pan {
    if (self.screenLocked) return;
    CGPoint trans = [pan translationInView:self.view];
    CGPoint loc = [pan locationInView:self.view];
    CGSize size = self.view.bounds.size;
    if (size.width <= 1 || size.height <= 1) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.verticalPanMode = 0;
        UIScreen *screen = self.view.window.windowScene.screen ?: UIScreen.mainScreen;
        self.verticalPanStartBrightness = screen.brightness;
        UISlider *slider = nil;
        for (UIView *sub in self.hiddenVolumeView.subviews) if ([sub isKindOfClass:UISlider.class]) { slider = (UISlider *)sub; break; }
        self.verticalPanStartVolume = slider ? slider.value : 0.5f;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (self.verticalPanMode == 0) {
            if (fabs(trans.y) < 20 || fabs(trans.x) > fabs(trans.y)) return;
            CGFloat xRatio = loc.x / size.width;
            if (xRatio > 0.22 && xRatio < 0.78) return; // Keep center band for vertical paging scroll
            self.verticalPanMode = (xRatio <= 0.22) ? 1 : 2;
        }
        if (self.verticalPanMode == 1) {
            UIScreen *screen = self.view.window.windowScene.screen ?: UIScreen.mainScreen;
            CGFloat next = MIN(1.0, MAX(0.0, self.verticalPanStartBrightness - (trans.y / MAX(160.0, size.height * 0.55))));
            screen.brightness = next;
            [self showFeedback:[NSString stringWithFormat:@"亮度 %.0f%%", next * 100.0]];
        } else if (self.verticalPanMode == 2) {
            UISlider *slider = nil;
            for (UIView *sub in self.hiddenVolumeView.subviews) if ([sub isKindOfClass:UISlider.class]) { slider = (UISlider *)sub; break; }
            float next = (float)MIN(1.0, MAX(0.0, self.verticalPanStartVolume - (trans.y / MAX(160.0, size.height * 0.55))));
            if (slider) {
                slider.value = next;
                [slider sendActionsForControlEvents:UIControlEventValueChanged];
            }
            [self showFeedback:[NSString stringWithFormat:@"音量 %.0f%%", next * 100.0]];
        }
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled || pan.state == UIGestureRecognizerStateFailed) {
        self.verticalPanMode = 0;
    }
}

- (BOOL)sessionStep:(NSInteger)direction {
    if (!self.feedActive || !self.episodes.count || self.screenLocked) return NO;
    NSInteger target = self.activeIndex + direction;
    if (target < 0 || target >= (NSInteger)self.episodes.count) return NO;
    [self.collectionView scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:target inSection:0]
                                atScrollPosition:UICollectionViewScrollPositionTop
                                        animated:YES];
    [self updateSlidingPoolAroundIndex:target];
    return YES;
}

- (void)sessionMediaServicesReset {
    for (ShortDramaPlayerSlot *slot in self.playerPool.allValues) {
        [slot.player pause];
        [slot.mpvAdapter pause];
    }
}

#pragma mark - 画中画（A6）与后台播放 / Now Playing（B1 / B3 / B4）

- (void)togglePictureInPicture {
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    if (slot.mpvAdapter) {
        if ([slot.mpvAdapter respondsToSelector:@selector(isPictureInPictureActive)] && [slot.mpvAdapter isPictureInPictureActive]) {
            [slot.mpvAdapter stopPictureInPicture];
            return;
        }
        if ([slot.mpvAdapter respondsToSelector:@selector(isPictureInPictureSupported)] && [slot.mpvAdapter isPictureInPictureSupported]) {
            [slot.mpvAdapter startPictureInPicture];
            return;
        }
    }
    if (!AVPictureInPictureController.isPictureInPictureSupported) return;
    if (self.pipController && self.pipController.isPictureInPictureActive) {
        [self.pipController stopPictureInPicture];
        return;
    }
    if (!slot || !slot.playerLayer) return;
    [self attachPiPControllerToSlot:slot];
    [self.pipController startPictureInPicture];
}

- (void)attachPiPControllerToSlot:(nullable ShortDramaPlayerSlot *)slot {
    if (!slot || !slot.playerLayer || !AVPictureInPictureController.isPictureInPictureSupported) return;
    if (self.pipController) {
        if (self.pipController.playerLayer != slot.playerLayer) {
            if (@available(iOS 15.0, *)) {
                self.pipController.contentSource = [[AVPictureInPictureControllerContentSource alloc] initWithPlayerLayer:slot.playerLayer];
            } else {
                self.pipController = [[AVPictureInPictureController alloc] initWithPlayerLayer:slot.playerLayer];
                self.pipController.delegate = self;
            }
        }
    } else {
        self.pipController = [[AVPictureInPictureController alloc] initWithPlayerLayer:slot.playerLayer];
        self.pipController.delegate = self;
    }
    if (@available(iOS 14.2, *)) {
        self.pipController.canStartPictureInPictureAutomaticallyFromInline = [HostPictureInPictureCoordinator autoPictureInPictureEnabled];
    }
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    self.pictureInPictureActive = YES;
    [self.pipButton setImage:[UIImage systemImageNamed:@"pip.exit"] forState:UIControlStateNormal];
    self.pipButton.accessibilityLabel = @"退出画中画";
    [self updateNowPlayingInfo];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    __strong typeof(self) keepAlive = self;
    self.pictureInPictureActive = NO;
    self.pipOwnerMPVAdapter = nil;
    [self.pipButton setImage:[UIImage systemImageNamed:@"pip.enter"] forState:UIControlStateNormal];
    self.pipButton.accessibilityLabel = @"开启画中画";
    if (self.pictureInPictureExitPending) {
        self.pictureInPictureExitPending = NO;
        [self teardownFeed];
    }
    [HostPictureInPictureCoordinator releaseActivePiPOwner:keepAlive];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    (void)pictureInPictureController;
    (void)error;
    __strong typeof(self) keepAlive = self;
    self.pictureInPictureActive = NO;
    self.pipOwnerMPVAdapter = nil;
    [self.pipButton setImage:[UIImage systemImageNamed:@"pip.enter"] forState:UIControlStateNormal];
    self.pipButton.accessibilityLabel = @"开启画中画";
    if (self.pictureInPictureExitPending) {
        self.pictureInPictureExitPending = NO;
        [self teardownFeed];
    }
    [HostPictureInPictureCoordinator releaseActivePiPOwner:keepAlive];
}

- (void)handleEnginePictureInPictureDidStart:(NSNotification *)notification {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    id<CCTVPlaybackEngine> matchedEngine = nil;
    if (current.mpvAdapter && (!notification.object || notification.object == current.mpvAdapter)) {
        matchedEngine = current.mpvAdapter;
    } else if (self.pipOwnerMPVAdapter && notification.object == self.pipOwnerMPVAdapter) {
        matchedEngine = self.pipOwnerMPVAdapter;
    }
    if (!matchedEngine) return;
    self.pipOwnerMPVAdapter = matchedEngine;
    [self pictureInPictureControllerDidStartPictureInPicture:self.pipController];
}

- (void)handleEnginePictureInPictureDidStop:(NSNotification *)notification {
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    BOOL matchesCurrent = (current.mpvAdapter && (!notification.object || notification.object == current.mpvAdapter));
    BOOL matchesSaved = (self.pipOwnerMPVAdapter && notification.object == self.pipOwnerMPVAdapter);
    if (!matchesCurrent && !matchesSaved) return;
    [self pictureInPictureControllerDidStopPictureInPicture:self.pipController];
}

- (void)updateNowPlayingInfo {
    if ([PlaybackCoordinator shared].currentSession != (id<PlaybackSession>)self) return;
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    NSString *epName = nil;
    if (self.activeIndex >= 0 && self.activeIndex < (NSInteger)self.episodes.count) {
        id rawName = self.episodes[(NSUInteger)self.activeIndex][@"name"];
        if ([rawName isKindOfClass:NSString.class]) epName = rawName;
    }
    if (!epName.length) epName = [NSString stringWithFormat:@"第 %ld 集", (long)self.activeIndex + 1];
    NSMutableDictionary<NSString *, id> *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = epName;
    info[MPMediaItemPropertyAlbumTitle] = self.dramaTitle ?: @"短剧";
    if (slot.mpvAdapter) {
        BOOL mpvPlaying = (slot.mpvAdapter.state == MediaPlaybackCicadaAdapterStatePlaying);
        info[MPNowPlayingInfoPropertyPlaybackRate] = @(mpvPlaying ? slot.mpvAdapter.rate : 0.0f);
        double pos = slot.mpvAdapter.currentPosition;
        double dur = slot.mpvAdapter.duration;
        if (isfinite(pos) && pos >= 0) info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(pos);
        if (isfinite(dur) && dur > 0) info[MPMediaItemPropertyPlaybackDuration] = @(dur);
    } else {
        info[MPNowPlayingInfoPropertyPlaybackRate] = @((slot && slot.player.rate > 0) ? slot.player.rate : 0.0f);
        if (slot.player.currentItem) {
            double pos = CMTimeGetSeconds(slot.player.currentTime);
            double dur = CMTimeGetSeconds(slot.player.currentItem.duration);
            if (isfinite(pos) && pos >= 0) info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(pos);
            if (isfinite(dur) && dur > 0) info[MPMediaItemPropertyPlaybackDuration] = @(dur);
        }
    }
    [HostPictureInPictureCoordinator applyNowPlayingInfo:info
                                              artworkURL:[HostPictureInPictureCoordinator posterURLFromContext:self.historyContext]];
}

- (void)handleApplicationDidEnterBackground:(NSNotification *)note {
    (void)note;
    if (!self.feedActive) return;
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    [self persistSlotProgress:current completed:NO];
    BOOL mpvPiPActive = current.mpvAdapter && [current.mpvAdapter respondsToSelector:@selector(isPictureInPictureActive)] && [current.mpvAdapter isPictureInPictureActive];
    if (self.pictureInPictureActive || self.pipController.isPictureInPictureActive || mpvPiPActive) {
        [[HostAudioSessionCoordinator shared] activateMoviePlaybackSessionForOwner:@"short_drama_pip" error:NULL];
        [self updateNowPlayingInfo];
        return;
    }
    if ([HostPictureInPictureCoordinator allowBackgroundAudioEnabled]) {
        // B1/B3：允许后台音频——剥离视频渲染层以停止后台视频输出，同时保持声音继续播放并写 Now Playing。
        self.backgroundAudioSuspendedVideo = YES;
        ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
        if (cell) [cell attachPlayerLayer:nil];
        [[HostAudioSessionCoordinator shared] activateMoviePlaybackSessionForOwner:@"short_drama_bg" error:NULL];
        [self updateNowPlayingInfo];
    } else {
        self.pausedForBackground = [self sessionIsPlaying];
        [self sessionPause];
    }
}

- (void)handleApplicationWillEnterForeground:(NSNotification *)note {
    (void)note;
    if (!self.feedActive) return;
    if (self.backgroundAudioSuspendedVideo) {
        self.backgroundAudioSuspendedVideo = NO;
        ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
        ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
        if (cell) {
            if (current.mpvAdapter) [self attachMPVViewForSlot:current toCell:cell];
            else if (current.playerLayer) [cell attachPlayerLayer:current.playerLayer];
        }
    }
    if (self.pausedForBackground) {
        self.pausedForBackground = NO;
        [self sessionPlay];
    }
    if (self.pipController) {
        if (@available(iOS 14.2, *)) {
            self.pipController.canStartPictureInPictureAutomaticallyFromInline = [HostPictureInPictureCoordinator autoPictureInPictureEnabled];
        }
    }
    [self updateNowPlayingInfo];
}

- (void)teardownFeed {
    [HostPictureInPictureCoordinator releaseActivePiPOwner:self];
    self.pipOwnerMPVAdapter = nil;
    if (!self.feedActive) return;
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    [self persistSlotProgress:current completed:NO];
    // M02: PiP 活跃时先停 PiP，再立退场 flag。
    if (self.pipController.isPictureInPictureActive) [self.pipController stopPictureInPicture];
    self.pipController = nil;
    self.pictureInPictureActive = NO;
    self.feedActive = NO;
    [self removeProgressObserver];
    for (ShortDramaPlayerSlot *slot in self.playerPool.allValues) {
        if (slot.resolveCancel) { slot.resolveCancel(); slot.resolveCancel = nil; }
        slot.state = ShortDramaSlotStateCancelled;
        [self teardownMPVOnSlot:slot];
        [slot.playerLayer removeFromSuperlayer];
        [slot.player pause];
        [slot.player replaceCurrentItemWithPlayerItem:nil];
    }
    [self.playerPool removeAllObjects];
    [self.reusablePlayerPool removeAllObjects];
    [self updateIdleTimerForPlaybackState:NO];
    [[PlaybackCoordinator shared] releaseSession:(id<PlaybackSession>)self];
}

- (void)closeFeed {
    [self teardownFeed];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)retryFailedEpisode:(UIButton *)sender {
    if (!self.feedActive) return;
    NSInteger index = sender.tag;
    if (index < 0 || index >= (NSInteger)self.episodes.count) return;
    ShortDramaPlayerSlot *old = self.playerPool[@(index)];
    if (old.resolveCancel) { old.resolveCancel(); old.resolveCancel = nil; }
    if (old) {
        [old.mpvAdapter.playerView removeFromSuperview];
        [self teardownMPVOnSlot:old];
        [old.playerLayer removeFromSuperlayer];
        [old.player pause];
        [old.player replaceCurrentItemWithPlayerItem:nil];
        [self.playerPool removeObjectForKey:@(index)];
    }
    [self updateSlidingPoolAroundIndex:self.activeIndex];
}

- (void)openFailedEpisodeInStandardPlayer:(UIButton *)sender {
    if (!self.feedActive || !self.onOpenInStandardPlayer) return;
    NSInteger index = sender.tag;
    void (^handoff)(NSInteger) = [self.onOpenInStandardPlayer copy];
    [self teardownFeed];
    handoff(index);
}

#pragma mark - D4 Completion Card Actions

- (void)replayCurrentTapped {
    ShortDramaPlayerSlot *slot = self.playerPool[@(self.activeIndex)];
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
    [cell showCompletedCard:NO];
    if (!slot) return;
    slot.completedPersisted = NO;
    if (slot.mpvAdapter) {
        [slot.mpvAdapter setRate:self.currentPlaybackRate];
        [slot.mpvAdapter seekToTime:0 completion:^(__unused BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.feedActive) [slot.mpvAdapter start];
            });
        }];
        return;
    }
    if (!slot.player) return;
    [slot.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.feedActive) {
                slot.player.defaultRate = self.currentPlaybackRate;
                [slot.player play];
            }
        });
    }];
}

- (void)replayFirstTapped {
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
    [cell showCompletedCard:NO];
    if (!self.episodes.count) return;
    if (self.activeIndex == 0) {
        [self replayCurrentTapped];
        return;
    }
    [self.collectionView scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]
                                atScrollPosition:UICollectionViewScrollPositionTop
                                        animated:YES];
    [self updateSlidingPoolAroundIndex:0];
}

- (void)completedCloseTapped {
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
    [cell showCompletedCard:NO];
}

#pragma mark - Progress, Resume (D1 / D5) & History

- (void)persistSlotProgress:(ShortDramaPlayerSlot *)slot completed:(BOOL)completed {
    if (!slot || !self.historyContext) return;
    if (slot.completedPersisted && !completed) return;
    if (!slot.evidenceReady && !completed) return;
    NSTimeInterval position = 0;
    NSTimeInterval duration = 0;
    if (slot.mpvAdapter) {
        position = slot.mpvAdapter.currentPosition;
        duration = slot.mpvAdapter.duration;
    } else {
        AVPlayerItem *item = slot.player.currentItem;
        if (!item) return;
        position = CMTimeGetSeconds(slot.player.currentTime);
        duration = CMTimeGetSeconds(item.duration);
    }
    if (!isfinite(position) || position < 0) return;
    if (!isfinite(duration) || duration < 0) duration = 0;
    if (!completed && position <= 0) return;
    NSInteger lineIndex = [self.historyContext[@"lineIndex"] integerValue];
    NSMutableDictionary *context = [self.historyContext mutableCopy];
    context[@"episodeIndex"] = @(slot.episodeIndex);
    [MediaPlaybackStateStore recordContext:context lineIndex:lineIndex episodeIndex:slot.episodeIndex position:position duration:duration completed:completed];
    if (completed) slot.completedPersisted = YES;
    slot.lastPersistedPosition = completed ? duration : position;
}

- (void)refreshProgressUIForSlot:(ShortDramaPlayerSlot *)slot showTimeBriefly:(BOOL)showTime {
    if (!slot) return;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:slot.episodeIndex inSection:0]];
    if (!cell) return;
    NSTimeInterval pos = 0;
    NSTimeInterval dur = 0;
    float buffered = 0.0f;
    if (slot.mpvAdapter) {
        pos = slot.mpvAdapter.currentPosition;
        dur = slot.mpvAdapter.duration;
        if (!isfinite(pos) || pos < 0) pos = 0;
        float played = (isfinite(dur) && dur > 0) ? (float)MIN(1.0, MAX(0.0, pos / dur)) : 0.0f;
        NSTimeInterval bufPos = slot.mpvAdapter.bufferedPosition;
        buffered = (isfinite(bufPos) && isfinite(dur) && dur > 0) ? (float)MIN(1.0, MAX(played, bufPos / dur)) : played;
        [cell updateProgress:played buffered:buffered elapsedText:[self formatShortTime:pos] durationText:[self formatShortTime:(isfinite(dur) && dur > 0) ? dur : 0] showTimeBriefly:showTime];
        return;
    }
    if (!slot.player.currentItem) return;
    pos = CMTimeGetSeconds(slot.player.currentTime);
    dur = CMTimeGetSeconds(slot.player.currentItem.duration);
    if (!isfinite(pos) || pos < 0) pos = 0;
    float played = (isfinite(dur) && dur > 0) ? (float)MIN(1.0, MAX(0.0, pos / dur)) : 0.0f;
    buffered = played;
    NSArray<NSValue *> *ranges = slot.player.currentItem.loadedTimeRanges;
    if (ranges.count && isfinite(dur) && dur > 0) {
        CMTimeRange tr = ranges.firstObject.CMTimeRangeValue;
        NSTimeInterval endSec = CMTimeGetSeconds(CMTimeRangeGetEnd(tr));
        if (isfinite(endSec) && endSec > 0) buffered = (float)MIN(1.0, MAX(0.0, endSec / dur));
    }
    [cell updateProgress:played buffered:buffered elapsedText:[self formatShortTime:pos] durationText:[self formatShortTime:(isfinite(dur) && dur > 0) ? dur : 0] showTimeBriefly:showTime];
}

- (void)installProgressObserverForSlot:(ShortDramaPlayerSlot *)slot {
    [self removeProgressObserver];
    if (!slot || !slot.player) return;
    __weak typeof(self) weakSelf = self;
    __weak AVPlayer *weakPlayer = slot.player;
    self.observedPlayer = slot.player;
    self.progressObserver = [slot.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 1) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
        ShortDramaVerticalFeedController *owner = weakSelf;
        AVPlayer *player = weakPlayer;
        if (!owner || !owner.feedActive || !player) return;
        ShortDramaPlayerSlot *current = owner.playerPool[@(owner.activeIndex)];
        if (!current || current.player != player || current.state != ShortDramaSlotStateReady) return;
        [owner refreshProgressUIForSlot:current showTimeBriefly:NO];
        NSTimeInterval position = CMTimeGetSeconds(time);
        if (!isfinite(position) || position < 0) return;
        if (player.rate > 0 && position > 0.5) current.evidenceReady = YES;
        if (owner.historyContext && current.evidenceReady && position - current.lastPersistedPosition >= 10.0) {
            [owner persistSlotProgress:current completed:NO];
        }
    }];
}

- (void)removeProgressObserver {
    if (self.progressObserver && self.observedPlayer) [self.observedPlayer removeTimeObserver:self.progressObserver];
    self.progressObserver = nil;
    self.observedPlayer = nil;
}

/// D5: Resolve saved resume position for ANY episode (threshold: >=15s, not completed, >10s from end).
- (NSTimeInterval)savedResumePositionForIndex:(NSInteger)index {
    if (index == self.entryIndex && self.initialResumePosition > 0) {
        return self.initialResumePosition;
    }
    if (!self.historyContext) return 0;
    NSInteger lineIndex = [self.historyContext[@"lineIndex"] integerValue];
    NSDictionary *entry = [MediaPlaybackStateStore historyEntryForContext:self.historyContext lineIndex:lineIndex episodeIndex:index];
    if (!entry || [entry[@"completed"] boolValue]) return 0;
    NSTimeInterval pos = [entry[@"position"] doubleValue];
    NSTimeInterval dur = [entry[@"duration"] doubleValue];
    if (pos >= 15.0 && (!isfinite(dur) || dur <= 0 || pos < dur - 10.0)) return pos;
    return 0;
}

#pragma mark - D10 Episode Drawer with Loop Toggle

- (void)showEpisodeDrawer {
    if (self.screenLocked) return;
    __weak typeof(self) weakSelf = self;
    BOOL loopOn = [NSUserDefaults.standardUserDefaults boolForKey:ShortDramaLoopPreferenceKey];
    HostGlassSheetAction *loopAction = [HostGlassSheetAction actionWithTitle:@"循环播放"
                                                                    subtitle:(loopOn ? @"末集播完后自动从第 1 集重播" : @"末集播完后显示播完提示卡片")
                                                                       value:(loopOn ? @"已开启" : @"已关闭")
                                                                        icon:@"repeat"
                                                                        tint:(loopOn ? HostAccent() : HostSecondaryText())
                                                                 destructive:NO
                                                                    selected:loopOn
                                                                     handler:^{
        BOOL next = ![NSUserDefaults.standardUserDefaults boolForKey:ShortDramaLoopPreferenceKey];
        [NSUserDefaults.standardUserDefaults setBool:next forKey:ShortDramaLoopPreferenceKey];
        [weakSelf showFeedback:next ? @"已开启循环播放" : @"已关闭循环播放"];
    }];
    HostGlassSheetSection *prefSection = [HostGlassSheetSection sectionWithTitle:@"播放偏好" actions:@[loopAction]];

    NSMutableArray<HostGlassSheetAction *> *rows = [NSMutableArray arrayWithCapacity:self.episodes.count];
    for (NSUInteger i = 0; i < self.episodes.count; i++) {
        NSString *name = [self.episodes[i][@"name"] isKindOfClass:NSString.class] ? self.episodes[i][@"name"] : [NSString stringWithFormat:@"第 %lu 集", (unsigned long)i + 1];
        BOOL selected = ((NSInteger)i == self.activeIndex);
        [rows addObject:[HostGlassSheetAction actionWithTitle:name subtitle:nil value:nil icon:nil tint:(selected ? HostAccent() : UIColor.systemBlueColor) destructive:NO selected:selected handler:^{
            ShortDramaVerticalFeedController *owner = weakSelf;
            if (!owner || !owner.feedActive) return;
            [owner.collectionView scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:(NSInteger)i inSection:0]
                                         atScrollPosition:UICollectionViewScrollPositionTop
                                                 animated:YES];
            [owner updateSlidingPoolAroundIndex:(NSInteger)i];
        }]];
    }
    [HostGlassActionSheetViewController presentOn:self
                                            title:self.dramaTitle
                                         subtitle:@"选择分集"
                                        badgeText:nil
                                       badgeColor:nil
                                         sections:@[prefSection, [HostGlassSheetSection sectionWithTitle:@"全部分集" actions:rows]]
                                       sourceView:self.drawerButton];
}

#pragma mark - Sliding Pool & Resolution

- (void)updateSlidingPoolAroundIndex:(NSInteger)centerIndex {
    ShortDramaPlayerSlot *outgoing = self.playerPool[@(self.activeIndex)];
    if (outgoing && outgoing.episodeIndex != centerIndex) [self persistSlotProgress:outgoing completed:NO];
    self.activeIndex = centerIndex;
    NSSet<NSNumber *> *keepKeys = [NSSet setWithObjects:@(centerIndex - 1), @(centerIndex), @(centerIndex + 1), nil];
    for (NSNumber *key in self.playerPool.allKeys.copy) {
        if (![keepKeys containsObject:key]) {
            ShortDramaPlayerSlot *evicted = self.playerPool[key];
            if (evicted.resolveCancel) { evicted.resolveCancel(); evicted.resolveCancel = nil; }
            evicted.state = ShortDramaSlotStateCancelled;
            [self teardownMPVOnSlot:evicted];
            [evicted.playerLayer removeFromSuperlayer];
            [self recycleAVPlayer:evicted.player];
            [self.playerPool removeObjectForKey:key];
        } else if (key.integerValue != centerIndex) {
            ShortDramaPlayerSlot *neighbor = self.playerPool[key];
            [neighbor.player pause];
            [neighbor.mpvAdapter pause];
            if (neighbor.player.currentItem) neighbor.player.currentItem.preferredForwardBufferDuration = 4.0;
        }
    }

    // T21/S6 (B4 fix): Inline baseline memory-pressure mapping (Critical->0, Warning->1, Normal->2)
    HostMemoryBudgetPressure pressure = [HostMemoryBudgetCoordinator.shared currentPressure];
    NSUInteger neighborBudget = pressure == HostMemoryBudgetPressureCritical ? 0 : (pressure == HostMemoryBudgetPressureWarning ? 1 : 2);
    [self prepareSlotForIndex:centerIndex autoPlay:YES];
    if (neighborBudget >= 1 && centerIndex + 1 < (NSInteger)self.episodes.count) [self prepareSlotForIndex:centerIndex + 1 autoPlay:NO];
    if (neighborBudget >= 2 && centerIndex - 1 >= 0) [self prepareSlotForIndex:centerIndex - 1 autoPlay:NO];
    // T17：进度观察只跟当前集。
    ShortDramaPlayerSlot *activeSlot = self.playerPool[@(centerIndex)];
    [self installProgressObserverForSlot:activeSlot];
    [self refreshSubtitleButtonVisibilityForSlot:activeSlot];
    if (activeSlot) [self attachPiPControllerToSlot:activeSlot];
    [self updateNowPlayingInfo];
}

- (void)prepareSlotForIndex:(NSInteger)index autoPlay:(BOOL)autoPlay {
    if (index < 0 || index >= (NSInteger)self.episodes.count) return;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
    ShortDramaPlayerSlot *existing = self.playerPool[@(index)];
    if (existing) {
        switch (existing.state) {
            case ShortDramaSlotStateReady:
                if (existing.mpvAdapter) {
                    if (cell) {
                        [self attachMPVViewForSlot:existing toCell:cell];
                        [cell.spinner stopAnimating];
                        [cell hideFailure];
                    }
                    if (autoPlay) {
                        [existing.mpvAdapter setRate:self.currentPlaybackRate];
                        NSTimeInterval resumePos = !existing.resumeSeekDone ? [self savedResumePositionForIndex:index] : 0;
                        if (resumePos > 0) {
                            existing.resumeSeekDone = YES;
                            [existing.mpvAdapter seekToTime:resumePos completion:nil];
                        }
                        [existing.mpvAdapter start];
                        [self updateIdleTimerForPlaybackState:YES];
                        [self updateNowPlayingInfo];
                    }
                    break;
                }
                if (autoPlay) {
                    existing.player.currentItem.preferredForwardBufferDuration = 10.0;
                    NSTimeInterval resumePos = !existing.resumeSeekDone ? [self savedResumePositionForIndex:index] : 0;
                    [self attachPiPControllerToSlot:existing];
                    [self updateNowPlayingInfo];
                    [self updateIdleTimerForPlaybackState:YES];
                    if (resumePos > 0) {
                        existing.resumeSeekDone = YES;
                        __weak typeof(self) weakSelf = self;
                        __weak ShortDramaPlayerSlot *weakSlot = existing;
                        [existing.player seekToTime:CMTimeMakeWithSeconds(resumePos, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL finished) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                ShortDramaVerticalFeedController *o = weakSelf;
                                ShortDramaPlayerSlot *s = weakSlot;
                                if (o && s && o.feedActive && index == o.activeIndex) {
                                    s.player.defaultRate = o.currentPlaybackRate;
                                    [s.player play];
                                    [o updateNowPlayingInfo];
                                }
                            });
                        }];
                    } else {
                        existing.player.defaultRate = self.currentPlaybackRate;
                        [existing.player play];
                    }
                }
                if (cell) { [cell attachPlayerLayer:existing.playerLayer]; [cell.spinner stopAnimating]; [cell hideFailure]; }
                break;
            case ShortDramaSlotStateResolving:
                if (cell) { [cell attachPlayerLayer:existing.playerLayer]; [cell.spinner startAnimating]; }
                break;
            case ShortDramaSlotStateFailed:
            case ShortDramaSlotStateCancelled:
                // M01/§5#6: 失败/已取消的槽再次成为当前集时自动重试；邻集不后台空转重试。
                if (autoPlay) { [self startResolveForSlot:existing index:index]; if (cell) [cell.spinner startAnimating]; }
                else if (cell) { [cell attachPlayerLayer:existing.playerLayer]; [cell.spinner stopAnimating]; }
                break;
            case ShortDramaSlotStateIdle:
                if (autoPlay) { [self startResolveForSlot:existing index:index]; if (cell) [cell.spinner startAnimating]; }
                break;
        }
        return;
    }

    ShortDramaPlayerSlot *slot = [ShortDramaPlayerSlot new];
    slot.episodeIndex = index;
    slot.player = [self acquirePooledAVPlayer];
    slot.player.defaultRate = self.currentPlaybackRate;
    slot.playerLayer = [AVPlayerLayer playerLayerWithPlayer:slot.player];
    slot.playerLayer.videoGravity = [self currentVideoGravity];
    slot.state = ShortDramaSlotStateResolving;
    self.playerPool[@(index)] = slot;
    if (cell) {
        [cell attachPlayerLayer:slot.playerLayer];
        [cell.spinner startAnimating];
        [cell hideFailure];
        [cell showCompletedCard:NO];
    }
    [self startResolveForSlot:slot index:index];
}

- (void)startResolveForSlot:(ShortDramaPlayerSlot *)slot index:(NSInteger)index {
    [self teardownMPVOnSlot:slot];
    slot.mpvTried = NO;
    slot.resolvedHeaders = nil;
    slot.state = ShortDramaSlotStateResolving;
    slot.resolveCancel = nil;
    slot.failureReason = nil;
    slot.evidenceReady = NO;
    slot.lastPersistedPosition = 0;
    slot.completedPersisted = NO;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
    if (cell) { [cell hideFailure]; [cell showCompletedCard:NO]; }
    __weak typeof(self) weakSelf = self;
    void (^applyURL)(NSURL *, NSDictionary<NSString *, NSString *> *, NSString *) = ^(NSURL *url, NSDictionary<NSString *, NSString *> *headers, NSString *failureReason) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ShortDramaVerticalFeedController *owner = weakSelf;
            // M02/§5#5：退场后或槽位已不在 Resolving 态的迟到回调一律丢弃，杜绝失败槽被复活。
            if (!owner || !owner.feedActive) return;
            if (owner.playerPool[@(index)] != slot || slot.state != ShortDramaSlotStateResolving) return;
            slot.resolveCancel = nil;
            if (!url) {
                slot.state = ShortDramaSlotStateFailed;
                slot.failureReason = failureReason.length ? failureReason : @"无法播放此集";
                ShortDramaFeedCell *failCell = (ShortDramaFeedCell *)[owner.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
                if (failCell) {
                    [failCell.spinner stopAnimating];
                    [failCell showFailureWithReason:slot.failureReason canOpenInStandardPlayer:owner.onOpenInStandardPlayer != nil];
                }
                return;
            }
            slot.resolvedURL = url;
            NSMutableDictionary *opts = [NSMutableDictionary dictionary];
            NSMutableDictionary *effectiveHeaders = headers ? [headers mutableCopy] : [NSMutableDictionary dictionary];
            if ([@[@"127.0.0.1", @"localhost", @"::1"] containsObject:(url.host.lowercaseString ?: @"")]) { NSString *tok = PyHostControlToken(); if (tok.length) effectiveHeaders[@"X-CCTVHost-Token"] = tok; }
            slot.resolvedHeaders = effectiveHeaders.copy;
            if (effectiveHeaders.count) opts[@"AVURLAssetHTTPHeaderFieldsKey"] = effectiveHeaders.copy;
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:opts];
            AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
            item.preferredForwardBufferDuration = (index == owner.activeIndex) ? 10.0 : 4.0;
            [slot.player replaceCurrentItemWithPlayerItem:item];
            slot.state = ShortDramaSlotStateReady;
            slot.failureReason = nil;
            ShortDramaFeedCell *readyCell = (ShortDramaFeedCell *)[owner.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
            if (readyCell) {
                [readyCell attachPlayerLayer:slot.playerLayer];
                [readyCell.spinner stopAnimating];
                [readyCell hideFailure];
            }
            if (index == owner.activeIndex + 1) {
                ShortDramaFeedCell *activeCell = (ShortDramaFeedCell *)[owner.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:owner.activeIndex inSection:0]];
                if (activeCell && activeCell.episodeBadge.text.length && ![activeCell.episodeBadge.text containsString:@"下集已预载"]) {
                    activeCell.episodeBadge.text = [activeCell.episodeBadge.text stringByAppendingString:@" · 下集已预载"];
                }
            }
            if (index == owner.activeIndex) {
                [owner installProgressObserverForSlot:slot];
                [owner refreshSubtitleButtonVisibilityForSlot:slot];
                NSTimeInterval resumePos = !slot.resumeSeekDone ? [owner savedResumePositionForIndex:index] : 0;
                [owner attachPiPControllerToSlot:slot];
                [owner updateNowPlayingInfo];
                [owner updateIdleTimerForPlaybackState:YES];
                if (resumePos > 0) {
                    slot.resumeSeekDone = YES;
                    __weak ShortDramaPlayerSlot *weakSlot = slot;
                    [slot.player seekToTime:CMTimeMakeWithSeconds(resumePos, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL finished) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            ShortDramaVerticalFeedController *strongOwner = weakSelf;
                            ShortDramaPlayerSlot *strongSlot = weakSlot;
                            if (strongOwner && strongSlot && strongOwner.feedActive && index == strongOwner.activeIndex) {
                                strongSlot.player.defaultRate = strongOwner.currentPlaybackRate;
                                [strongSlot.player play];
                                [strongOwner updateNowPlayingInfo];
                            }
                        });
                    }];
                } else {
                    slot.player.defaultRate = owner.currentPlaybackRate;
                    [slot.player play];
                }
            } else if (slot.player.status == AVPlayerStatusReadyToPlay) {
                [slot.player prerollAtRate:1.0 completionHandler:nil];
            }
        });
    };

    NSString *directURL = [self.episodes[(NSUInteger)index][@"url"] isKindOfClass:NSString.class] ? self.episodes[(NSUInteger)index][@"url"] : nil;
    if (directURL.length && [NSURL URLWithString:directURL]) {
        applyURL([NSURL URLWithString:directURL], nil, nil);
    } else if (self.episodeResolver) {
        slot.resolveCancel = self.episodeResolver(index, applyURL);
    } else {
        slot.state = ShortDramaSlotStateFailed;
        slot.failureReason = @"无法播放此集";
        if (cell) {
            [cell.spinner stopAnimating];
            [cell showFailureWithReason:slot.failureReason canOpenInStandardPlayer:self.onOpenInStandardPlayer != nil];
        }
    }
}

- (void)handleActiveEpisodeDidFinishPlayback {
    if (!self.feedActive) return;
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    if (!current) return;
    [self persistSlotProgress:current completed:YES];
    NSInteger nextIndex = self.activeIndex + 1;
    if (nextIndex < (NSInteger)self.episodes.count) {
        [self.collectionView scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:nextIndex inSection:0]
                                    atScrollPosition:UICollectionViewScrollPositionTop
                                            animated:YES];
        [self updateSlidingPoolAroundIndex:nextIndex];
    } else {
        // D10: Loop toggle ON -> auto replay from episode 0; OFF -> D4 completion card
        BOOL loopOn = [NSUserDefaults.standardUserDefaults boolForKey:ShortDramaLoopPreferenceKey];
        if (loopOn) {
            [self replayFirstTapped];
        } else {
            ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:self.activeIndex inSection:0]];
            [cell showCompletedCard:YES];
        }
    }
}

- (void)handlePlaybackEnded:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf handlePlaybackEnded:note]; });
        return;
    }
    if (!self.feedActive) return;
    ShortDramaPlayerSlot *current = self.playerPool[@(self.activeIndex)];
    if (!current || current.mpvAdapter || note.object != current.player.currentItem) return;
    [self handleActiveEpisodeDidFinishPlayback];
}

- (void)handlePlaybackFailed:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf handlePlaybackFailed:note]; });
        return;
    }
    if (!self.feedActive) return;
    for (NSNumber *key in self.playerPool) {
        ShortDramaPlayerSlot *slot = self.playerPool[key];
        if (slot.player.currentItem == note.object) {
            ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:key.integerValue inSection:0]];
            if (key.integerValue == self.activeIndex && !slot.mpvTried && slot.resolvedURL && [MediaPlaybackMPVAdapter isAvailable] && cell) {
                slot.mpvTried = YES;
                [slot.player pause];
                [slot.playerLayer removeFromSuperlayer];
                MediaPlaybackMPVAdapter *mpv = [[MediaPlaybackMPVAdapter alloc] initWithURL:slot.resolvedURL headers:(slot.resolvedHeaders ?: @{}) networkTimeout:15];
                mpv.delegate = self;
                [mpv applyVideoGravity:[self currentVideoGravity]];
                [mpv setRate:self.currentPlaybackRate];
                slot.mpvAdapter = mpv;
                slot.state = ShortDramaSlotStateReady;
                [self attachMPVViewForSlot:slot toCell:cell];
                [cell hideFailure];
                [cell.spinner startAnimating];
                [mpv prepare];
                [mpv start];
                [self updateIdleTimerForPlaybackState:YES];
                [self updateNowPlayingInfo];
                break;
            }
            slot.state = ShortDramaSlotStateFailed;
            NSError *err = note.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
            slot.failureReason = err.localizedDescription.length ? err.localizedDescription : @"播放中断，请重试或用标准播放器打开";
            if (cell) {
                [cell.spinner stopAnimating];
                [cell showFailureWithReason:slot.failureReason canOpenInStandardPlayer:self.onOpenInStandardPlayer != nil];
            }
            break;
        }
    }
}

#pragma mark - MediaPlaybackCicadaAdapterDelegate (MPV Fallback)

- (void)cicadaAdapterDidPrepare:(id)adapter {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive) return;
    [slot.mpvAdapter applyVideoGravity:[self currentVideoGravity]];
    [slot.mpvAdapter setRate:self.currentPlaybackRate];
    if (slot.episodeIndex == self.activeIndex && !slot.resumeSeekDone) {
        NSTimeInterval resumePos = [self savedResumePositionForIndex:slot.episodeIndex];
        if (resumePos > 0) {
            slot.resumeSeekDone = YES;
            [slot.mpvAdapter seekToTime:resumePos completion:nil];
        }
    }
}

- (void)cicadaAdapterDidShowFirstFrame:(id)adapter {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive) return;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:slot.episodeIndex inSection:0]];
    [cell.spinner stopAnimating];
    [cell hideFailure];
    if (slot.episodeIndex == self.activeIndex) {
        [self updateIdleTimerForPlaybackState:YES];
        [self updateNowPlayingInfo];
    }
}

- (void)cicadaAdapterDidStartAudioOnly:(id)adapter {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive) return;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:slot.episodeIndex inSection:0]];
    [cell.spinner stopAnimating];
    [cell hideFailure];
    if (slot.episodeIndex == self.activeIndex) {
        [self updateIdleTimerForPlaybackState:YES];
        [self updateNowPlayingInfo];
    }
}

- (void)cicadaAdapter:(id)adapter didUpdateLoading:(BOOL)loading progress:(__unused float)progress {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive || slot.episodeIndex != self.activeIndex) return;
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:slot.episodeIndex inSection:0]];
    if (loading) [cell.spinner startAnimating];
    else [cell.spinner stopAnimating];
}

- (void)cicadaAdapter:(id)adapter didUpdatePosition:(NSTimeInterval)position duration:(__unused NSTimeInterval)duration {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive || slot.episodeIndex != self.activeIndex || slot.state != ShortDramaSlotStateReady) return;
    [self refreshProgressUIForSlot:slot showTimeBriefly:NO];
    if (isfinite(position) && position > 0.5 && slot.mpvAdapter.state == MediaPlaybackCicadaAdapterStatePlaying) {
        slot.evidenceReady = YES;
    }
    if (self.historyContext && slot.evidenceReady && position - slot.lastPersistedPosition >= 10.0) {
        [self persistSlotProgress:slot completed:NO];
    }
}

- (void)cicadaAdapterDidComplete:(id)adapter {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive || slot.episodeIndex != self.activeIndex) return;
    [self handleActiveEpisodeDidFinishPlayback];
}

- (void)cicadaAdapter:(id)adapter didFailWithError:(NSError *)error {
    ShortDramaPlayerSlot *slot = [self slotForMPVAdapter:adapter];
    if (!slot || !self.feedActive) return;
    NSInteger failedIndex = slot.episodeIndex;
    [self teardownMPVOnSlot:slot];
    slot.state = ShortDramaSlotStateFailed;
    slot.failureReason = error.localizedDescription.length ? error.localizedDescription : @"播放中断，请重试或用标准播放器打开";
    if (failedIndex == self.activeIndex) {
        [self updateIdleTimerForPlaybackState:NO];
        [self updateNowPlayingInfo];
    }
    ShortDramaFeedCell *cell = (ShortDramaFeedCell *)[self.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:failedIndex inSection:0]];
    if (cell) {
        [cell.spinner stopAnimating];
        [cell showFailureWithReason:slot.failureReason canOpenInStandardPlayer:self.onOpenInStandardPlayer != nil];
    }
}

#pragma mark - UICollectionViewDataSource / Delegate

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.episodes.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    ShortDramaFeedCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"drama.cell" forIndexPath:indexPath];
    NSDictionary *ep = self.episodes[(NSUInteger)indexPath.item];
    NSString *epName = [ep[@"name"] isKindOfClass:NSString.class] ? ep[@"name"] : [NSString stringWithFormat:@"第 %ld 集", (long)(indexPath.item + 1)];
    cell.episodeBadge.text = [NSString stringWithFormat:@"  %@  ", epName];
    cell.titleLabel.text = self.dramaTitle;
    cell.failureRetryButton.tag = indexPath.item;
    cell.failureStandardButton.tag = indexPath.item;
    [cell.failureRetryButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [cell.failureRetryButton addTarget:self action:@selector(retryFailedEpisode:) forControlEvents:UIControlEventTouchUpInside];
    [cell.failureStandardButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [cell.failureStandardButton addTarget:self action:@selector(openFailedEpisodeInStandardPlayer:) forControlEvents:UIControlEventTouchUpInside];
    [cell.replayCurrentButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [cell.replayCurrentButton addTarget:self action:@selector(replayCurrentTapped) forControlEvents:UIControlEventTouchUpInside];
    [cell.replayFirstButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [cell.replayFirstButton addTarget:self action:@selector(replayFirstTapped) forControlEvents:UIControlEventTouchUpInside];
    [cell.completedCloseButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [cell.completedCloseButton addTarget:self action:@selector(completedCloseTapped) forControlEvents:UIControlEventTouchUpInside];

    // D1: Tap-to-seek callback
    __weak typeof(self) weakSelf = self;
    NSInteger itemIndex = indexPath.item;
    if (!cell.seekPanLinkedToScrollView) {
        [collectionView.panGestureRecognizer requireGestureRecognizerToFail:cell.seekPan];
        cell.seekPanLinkedToScrollView = YES;
    }
    cell.previewTime = ^NSString *(float ratio) {
        ShortDramaVerticalFeedController *owner = weakSelf;
        if (!owner.feedActive || owner.screenLocked || itemIndex != owner.activeIndex) return nil;
        ShortDramaPlayerSlot *s = owner.playerPool[@(itemIndex)];
        if (s.mpvAdapter) {
            NSTimeInterval duration = s.mpvAdapter.duration;
            if (!isfinite(duration) || duration <= 0) return nil;
            return [NSString stringWithFormat:@"%@ / %@", [owner formatShortTime:duration * ratio], [owner formatShortTime:duration]];
        }
        AVPlayerItem *item = s.player.currentItem;
        if (!item) return nil;
        NSTimeInterval duration = CMTimeGetSeconds(item.duration);
        if (!isfinite(duration) || duration <= 0) return nil;
        return [NSString stringWithFormat:@"%@ / %@", [owner formatShortTime:duration * ratio], [owner formatShortTime:duration]];
    };
    cell.onTapSeekRatio = ^(float ratio) {
        ShortDramaVerticalFeedController *owner = weakSelf;
        if (!owner || !owner.feedActive || owner.screenLocked || itemIndex != owner.activeIndex) return;
        ShortDramaPlayerSlot *s = owner.playerPool[@(itemIndex)];
        if (s.mpvAdapter) {
            NSTimeInterval dur = s.mpvAdapter.duration;
            if (!isfinite(dur) || dur <= 0) return;
            NSTimeInterval target = MIN(dur, MAX(0, dur * ratio));
            HostHapticSelection();
            [s.mpvAdapter seekToTime:target completion:^(__unused BOOL ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [owner refreshProgressUIForSlot:s showTimeBriefly:YES];
                    [owner updateNowPlayingInfo];
                });
            }];
            return;
        }
        if (!s || !s.player.currentItem) return;
        NSTimeInterval dur = CMTimeGetSeconds(s.player.currentItem.duration);
        if (!isfinite(dur) || dur <= 0) return;
        NSTimeInterval target = MIN(dur, MAX(0, dur * ratio));
        HostHapticSelection();
        [s.player seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [owner refreshProgressUIForSlot:s showTimeBriefly:YES];
                [owner updateNowPlayingInfo];
            });
        }];
    };

    ShortDramaPlayerSlot *slot = self.playerPool[@(indexPath.item)];
    if (slot) {
        if (slot.mpvAdapter) [self attachMPVViewForSlot:slot toCell:cell];
        else [cell attachPlayerLayer:slot.playerLayer];
        if (slot.state == ShortDramaSlotStateResolving) {
            [cell.spinner startAnimating];
            [cell hideFailure];
        } else if (slot.state == ShortDramaSlotStateFailed) {
            [cell.spinner stopAnimating];
            [cell showFailureWithReason:slot.failureReason ?: @"无法播放此集" canOpenInStandardPlayer:self.onOpenInStandardPlayer != nil];
        } else {
            [cell.spinner stopAnimating];
            [cell hideFailure];
        }
    }
    return cell;
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    return collectionView.bounds.size;
}

- (void)collectionView:(UICollectionView *)collectionView willDisplayCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)indexPath {
    // cellForItem/URL resolution can run before a cell is on screen. Rebind at
    // display time as well, including the first page and nonzero entry indices.
    ShortDramaFeedCell *feedCell = (ShortDramaFeedCell *)cell;
    ShortDramaPlayerSlot *slot = self.playerPool[@(indexPath.item)];
    if (slot.mpvAdapter) [self attachMPVViewForSlot:slot toCell:feedCell];
    else [feedCell attachPlayerLayer:slot.playerLayer];
    [feedCell layoutIfNeeded];
    if (indexPath.item == self.activeIndex) [self refreshProgressUIForSlot:slot showTimeBriefly:NO];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self syncActiveIndexForScrollView:scrollView];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self syncActiveIndexForScrollView:scrollView];
}

- (void)syncActiveIndexForScrollView:(UIScrollView *)scrollView {
    CGFloat pageHeight = CGRectGetHeight(scrollView.bounds);
    if (pageHeight <= 0 || !self.episodes.count) return;
    NSInteger idx = (NSInteger)llround(scrollView.contentOffset.y / pageHeight);
    idx = MAX(0, MIN(idx, (NSInteger)self.episodes.count - 1));
    if (idx != self.activeIndex) {
        [self updateSlidingPoolAroundIndex:idx];
    }
}

- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    if (!self.isViewLoaded) return;
    self.view.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
    HostRefreshAppearanceLayers(self.view);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self reloadThemeAppearance];
    }
}

@end
