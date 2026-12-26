#import "HostStorageBreakdownView.h"
#import "HostTheme.h"

@interface HostStorageBreakdownView ()
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UILabel *legendLabel;
@property (nonatomic, strong) NSArray<UIView *> *segmentViews;
@property (nonatomic, assign) unsigned long long epgBytes;
@property (nonatomic, assign) unsigned long long imageBytes;
@property (nonatomic, assign) unsigned long long mediaBytes;
@property (nonatomic, assign) unsigned long long jarBytes;
@end

@implementation HostStorageBreakdownView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.accessibilityIdentifier = @"settings.storage.breakdown";
        _trackView = [UIView new];
        _trackView.backgroundColor = HostNeutralSurface();
        _trackView.layer.cornerRadius = 4.0;
        _trackView.layer.cornerCurve = kCACornerCurveContinuous;
        _trackView.clipsToBounds = YES;
        [self addSubview:_trackView];

        NSArray<UIColor *> *colors = @[
            UIColor.systemBlueColor,
            UIColor.systemOrangeColor,
            UIColor.systemPurpleColor,
            UIColor.systemTealColor
        ];
        NSMutableArray<UIView *> *segs = [NSMutableArray arrayWithCapacity:4];
        for (UIColor *c in colors) {
            UIView *v = [UIView new];
            v.backgroundColor = c;
            [_trackView addSubview:v];
            [segs addObject:v];
        }
        _segmentViews = segs.copy;

        _legendLabel = [UILabel new];
        _legendLabel.font = HostMonospacedDigitFont(11.0, UIFontWeightMedium, UIFontTextStyleCaption2);
        _legendLabel.textColor = HostSecondaryText();
        _legendLabel.numberOfLines = 2;
        [self addSubview:_legendLabel];
    }
    return self;
}

- (void)updateWithEPGBytes:(unsigned long long)epgBytes
                imageBytes:(unsigned long long)imageBytes
                mediaBytes:(unsigned long long)mediaBytes
                  jarBytes:(unsigned long long)jarBytes {
    self.epgBytes = epgBytes;
    self.imageBytes = imageBytes;
    self.mediaBytes = mediaBytes;
    self.jarBytes = jarBytes;
    NSString * (^fmt)(unsigned long long) = ^NSString *(unsigned long long b) {
        return b ? [NSByteCountFormatter stringFromByteCount:(long long)b countStyle:NSByteCountFormatterCountStyleMemory] : @"0 KB";
    };
    self.legendLabel.text = [NSString stringWithFormat:@"节目单 %@ · 台标 %@ · 元数据 %@ · JAR %@",
                             fmt(epgBytes), fmt(imageBytes), fmt(mediaBytes), fmt(jarBytes)];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds);
    self.trackView.frame = CGRectMake(0, 0, w, 8.0);
    self.legendLabel.frame = CGRectMake(0, 12.0, w, MAX(16.0, CGRectGetHeight(self.bounds) - 12.0));
    unsigned long long vals[4] = {self.epgBytes, self.imageBytes, self.mediaBytes, self.jarBytes};
    unsigned long long total = vals[0] + vals[1] + vals[2] + vals[3];
    CGFloat x = 0;
    for (NSUInteger i = 0; i < 4 && i < self.segmentViews.count; i++) {
        CGFloat segW = (total > 0 && vals[i] > 0) ? MAX(3.0, floor(w * ((double)vals[i] / (double)total))) : 0.0;
        if (x + segW > w) segW = MAX(0.0, w - x);
        self.segmentViews[i].frame = CGRectMake(x, 0, segW, 8.0);
        x += segW;
    }
}

@end
