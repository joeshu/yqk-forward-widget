#import "HostPlayerStatsHUDView.h"
#import "HostDesignSystem.h"
#import "HostLiquidGlass.h"

@interface HostPlayerStatsHUDView ()
@property (nonatomic, strong) UIView *glassContainer;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *bodyLabel;
@property (nonatomic, strong) UIProgressView *bufferBar;
@property (nonatomic, strong) CAShapeLayer *sparklineLayer;
@property (nonatomic, strong) UIView *sparklineHost;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *bitrateSamples;
@property (nonatomic, copy) NSDictionary<NSString *, id> *latestSnapshot;
- (void)redrawSparkline;
@end

@implementation HostPlayerStatsHUDView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _bitrateSamples = [NSMutableArray array];
        _latestSnapshot = @{};
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.userInteractionEnabled = YES;

        UIVisualEffectView *glass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.62], kHostRadiusCard);
        glass.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:glass];
        _glassContainer = glass;

        _titleLabel = [UILabel new];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
        _titleLabel.textColor = UIColor.whiteColor;
        _titleLabel.text = @"播放统计 · Nerd Stats";

        UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        copyBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [copyBtn setImage:[UIImage systemImageNamed:@"doc.on.doc"] forState:UIControlStateNormal];
        copyBtn.tintColor = UIColor.whiteColor;
        copyBtn.accessibilityLabel = @"复制诊断快照";
        [copyBtn addTarget:self action:@selector(handleExport) forControlEvents:UIControlEventTouchUpInside];

        UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
        closeBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.75];
        closeBtn.accessibilityLabel = @"关闭统计面板";
        [closeBtn addTarget:self action:@selector(handleDismiss) forControlEvents:UIControlEventTouchUpInside];

        _bodyLabel = [UILabel new];
        _bodyLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _bodyLabel.numberOfLines = 0;
        _bodyLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        _bodyLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
        _bodyLabel.text = @"等待采样…";

        _sparklineHost = [UIView new];
        _sparklineHost.translatesAutoresizingMaskIntoConstraints = NO;
        _sparklineHost.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        HostApplyContinuousCorners(_sparklineHost, 6.0);
        _sparklineLayer = [CAShapeLayer layer];
        _sparklineLayer.fillColor = UIColor.clearColor.CGColor;
        _sparklineLayer.strokeColor = UIColor.systemCyanColor.CGColor;
        _sparklineLayer.lineWidth = 1.5;
        [_sparklineHost.layer addSublayer:_sparklineLayer];

        _bufferBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bufferBar.translatesAutoresizingMaskIntoConstraints = NO;
        _bufferBar.progressTintColor = UIColor.systemGreenColor;
        _bufferBar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];

        UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, copyBtn, closeBtn]];
        header.translatesAutoresizingMaskIntoConstraints = NO;
        header.axis = UILayoutConstraintAxisHorizontal;
        header.alignment = UIStackViewAlignmentCenter;
        header.spacing = 6;
        [copyBtn.widthAnchor constraintEqualToConstant:24].active = YES;
        [closeBtn.widthAnchor constraintEqualToConstant:24].active = YES;

        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[header, _bodyLabel, _sparklineHost, _bufferBar]];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 6;

        [glass.contentView addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [glass.topAnchor constraintEqualToAnchor:self.topAnchor],
            [glass.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [glass.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [glass.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [stack.topAnchor constraintEqualToAnchor:glass.contentView.topAnchor constant:8],
            [stack.bottomAnchor constraintEqualToAnchor:glass.contentView.bottomAnchor constant:-8],
            [stack.leadingAnchor constraintEqualToAnchor:glass.contentView.leadingAnchor constant:10],
            [stack.trailingAnchor constraintEqualToAnchor:glass.contentView.trailingAnchor constant:-10],
            [_sparklineHost.heightAnchor constraintEqualToConstant:26],
            [_bufferBar.heightAnchor constraintEqualToConstant:3],
            [self.widthAnchor constraintEqualToConstant:248],
        ]];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self redrawSparkline];
}

- (void)resetSparkline {
    [self.bitrateSamples removeAllObjects];
    [self redrawSparkline];
}

- (void)redrawSparkline {
    CGRect b = self.sparklineHost.bounds;
    if (b.size.width <= 4 || b.size.height <= 4 || self.bitrateSamples.count < 2) {
        self.sparklineLayer.path = NULL;
        return;
    }
    double maxVal = 1.0;
    for (NSNumber *n in self.bitrateSamples) maxVal = MAX(maxVal, n.doubleValue);
    UIBezierPath *path = [UIBezierPath bezierPath];
    NSUInteger count = self.bitrateSamples.count;
    for (NSUInteger i = 0; i < count; i++) {
        CGFloat x = (count > 1) ? ((CGFloat)i / (CGFloat)(count - 1)) * b.size.width : 0;
        CGFloat ratio = (CGFloat)(self.bitrateSamples[i].doubleValue / maxVal);
        CGFloat y = b.size.height - 2.0 - ratio * (b.size.height - 4.0);
        if (i == 0) [path moveToPoint:CGPointMake(x, y)];
        else [path addLineToPoint:CGPointMake(x, y)];
    }
    self.sparklineLayer.frame = b;
    self.sparklineLayer.path = path.CGPath;
}

- (void)updateWithSnapshot:(NSDictionary<NSString *, id> *)snapshot {
    if (![snapshot isKindOfClass:NSDictionary.class]) return;
    self.latestSnapshot = snapshot;
    NSString *engine = [snapshot[@"engine"] isKindOfClass:NSString.class] ? snapshot[@"engine"] : @"未知";
    NSInteger w = [snapshot[@"width"] integerValue];
    NSInteger h = [snapshot[@"height"] integerValue];
    double fps = [snapshot[@"fps"] doubleValue];
    double brKbps = [snapshot[@"bitrateKbps"] doubleValue];
    if (brKbps <= 0 && [snapshot[@"bitrateMbps"] respondsToSelector:@selector(doubleValue)]) {
        brKbps = [snapshot[@"bitrateMbps"] doubleValue] * 1000.0;
    }
    if (brKbps <= 0 && [snapshot[@"videoBitrate"] respondsToSelector:@selector(doubleValue)]) {
        brKbps = [snapshot[@"videoBitrate"] doubleValue] / 1000.0;
    }
    NSInteger drops = [snapshot[@"droppedFrames"] integerValue];
    double ahead = [snapshot[@"bufferAhead"] doubleValue];
    if (ahead <= 0 && [snapshot[@"bufferAheadSec"] respondsToSelector:@selector(doubleValue)]) {
        ahead = [snapshot[@"bufferAheadSec"] doubleValue];
    }
    if (ahead <= 0 && [snapshot[@"bufferedAheadSeconds"] respondsToSelector:@selector(doubleValue)]) {
        ahead = [snapshot[@"bufferedAheadSeconds"] doubleValue];
    }
    NSString *hw = [snapshot[@"hwdec"] isKindOfClass:NSString.class] ? snapshot[@"hwdec"] : @"—";
    NSString *vCodec = [snapshot[@"videoCodec"] isKindOfClass:NSString.class] && [snapshot[@"videoCodec"] length] ? snapshot[@"videoCodec"] : @"—";
    NSString *aCodec = [snapshot[@"audioCodec"] isKindOfClass:NSString.class] && [snapshot[@"audioCodec"] length] ? snapshot[@"audioCodec"] : @"—";
    NSString *prim = [snapshot[@"primaries"] isKindOfClass:NSString.class] && [snapshot[@"primaries"] length] ? snapshot[@"primaries"] : @"—";
    NSString *gamma = [snapshot[@"gamma"] isKindOfClass:NSString.class] && [snapshot[@"gamma"] length] ? snapshot[@"gamma"] : @"—";
    NSString *pix = [snapshot[@"pixelFormat"] isKindOfClass:NSString.class] && [snapshot[@"pixelFormat"] length] ? snapshot[@"pixelFormat"] : @"—";
    NSString *hdr = [snapshot[@"hdrMode"] isKindOfClass:NSString.class] ? snapshot[@"hdrMode"] : @"auto";
    double avsyncMs = [snapshot[@"avsyncMs"] doubleValue];

    if (isfinite(brKbps) && brKbps >= 0) {
        [self.bitrateSamples addObject:@(brKbps)];
        if (self.bitrateSamples.count > 30) [self.bitrateSamples removeObjectAtIndex:0];
        [self redrawSparkline];
    }
    NSString *res = (w > 0 && h > 0) ? [NSString stringWithFormat:@"%ldx%ld", (long)w, (long)h] : ([snapshot[@"resolution"] isKindOfClass:NSString.class] && [snapshot[@"resolution"] length] ? snapshot[@"resolution"] : @"—");
    NSString *brStr = brKbps >= 1000.0 ? [NSString stringWithFormat:@"%.2f Mbps", brKbps / 1000.0] : (brKbps > 0 ? [NSString stringWithFormat:@"%.0f kbps", brKbps] : @"—");
    self.bodyLabel.text = [NSString stringWithFormat:
        @"引擎: %@ (%@)\n"
         "画面: %@ · %.1f fps · 丢帧 %ld\n"
         "编码: V:%@ / A:%@\n"
         "码率: %@ · 缓冲: %.1fs\n"
         "色彩: %@/%@ · %@ · HDR:%@\n"
         "A/V 同步: %+.1f ms",
        engine, hw, res, fps, (long)drops, vCodec, aCodec, brStr, ahead, prim, gamma, pix, hdr, avsyncMs];
    self.bufferBar.progress = (float)MIN(1.0, MAX(0.0, ahead / 20.0));
}

- (void)handleExport {
    NSData *json = [NSJSONSerialization dataWithJSONObject:self.latestSnapshot ?: @{} options:NSJSONWritingPrettyPrinted error:NULL];
    if (json.length) {
        UIPasteboard.generalPasteboard.string = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    }
    if (self.onExportDiagnostics) self.onExportDiagnostics(self.latestSnapshot ?: @{});
}

- (void)handleDismiss {
    if (self.onDismiss) self.onDismiss();
    else self.hidden = YES;
}

@end
