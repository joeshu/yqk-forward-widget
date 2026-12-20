#import "HostSubtitleOverlayView.h"
#import "HostDesignSystem.h"

@implementation HostSubtitleCue
@end

NSString * _Nullable HostSubtitleDecodeData(NSData *data) {
    if (!data.length) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        return [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(3, len - 3)] encoding:NSUTF8StringEncoding];
    }
    if (len >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
        return [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(2, len - 2)] encoding:NSUTF16LittleEndianStringEncoding];
    }
    if (len >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
        return [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(2, len - 2)] encoding:NSUTF16BigEndianStringEncoding];
    }
    NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (utf8) return utf8;
    CFStringEncoding candidates[] = {
        kCFStringEncodingGB_18030_2000,
        kCFStringEncodingBig5,
        kCFStringEncodingShiftJIS,
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        NSStringEncoding enc = CFStringConvertEncodingToNSStringEncoding(candidates[i]);
        NSString *decoded = [[NSString alloc] initWithData:data encoding:enc];
        if (decoded.length) return decoded;
    }
    return [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
}

static NSTimeInterval HostSubtitleParseTimestamp(NSString *raw) {
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    trimmed = [trimmed stringByReplacingOccurrencesOfString:@"," withString:@"."];
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@":"];
    if (parts.count == 3) {
        return parts[0].doubleValue * 3600.0 + parts[1].doubleValue * 60.0 + parts[2].doubleValue;
    }
    if (parts.count == 2) {
        return parts[0].doubleValue * 60.0 + parts[1].doubleValue;
    }
    return -1.0;
}

static BOOL HostSubtitleContainsVectorDrawing(NSString *raw) {
    static NSRegularExpression *vecRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        vecRegex = [NSRegularExpression regularExpressionWithPattern:@"\\\\p[1-9]\\d*" options:0 error:NULL];
    });
    if (!vecRegex || !raw.length) return NO;
    return [vecRegex firstMatchInString:raw options:0 range:NSMakeRange(0, raw.length)] != nil;
}

static NSString *HostSubtitleStripTags(NSString *text) {
    if (!text.length) return @"";
    static NSRegularExpression *assTagRegex = nil;
    static NSRegularExpression *htmlTagRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        assTagRegex = [NSRegularExpression regularExpressionWithPattern:@"\\{[^\\}]*\\}" options:0 error:NULL];
        htmlTagRegex = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:NULL];
    });
    NSString *s = [text stringByReplacingOccurrencesOfString:@"\\N" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    s = [assTagRegex stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    s = [htmlTagRegex stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSAttributedString *HostSubtitleBuildRichText(NSString *raw, CGFloat fontSize, UIColor *color) {
    BOOL bold = ([raw rangeOfString:@"<b>" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                ([raw rangeOfString:@"{\\b1}" options:NSCaseInsensitiveSearch].location != NSNotFound);
    BOOL italic = ([raw rangeOfString:@"<i>" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                  ([raw rangeOfString:@"{\\i1}" options:NSCaseInsensitiveSearch].location != NSNotFound);
    NSString *clean = HostSubtitleStripTags(raw);
    UIFont *base = [UIFont systemFontOfSize:fontSize weight:(bold ? UIFontWeightBold : UIFontWeightSemibold)];
    UIFont *font = base;
    if (italic) {
        UIFontDescriptorSymbolicTraits traits = base.fontDescriptor.symbolicTraits | UIFontDescriptorTraitItalic;
        UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithSymbolicTraits:traits];
        if (desc) font = [UIFont fontWithDescriptor:desc size:fontSize] ?: base;
    }
    NSShadow *shadow = [NSShadow new];
    shadow.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.85];
    shadow.shadowOffset = CGSizeMake(0, 1);
    shadow.shadowBlurRadius = 1.5;
    return [[NSAttributedString alloc] initWithString:clean attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color ?: UIColor.whiteColor,
        NSShadowAttributeName: shadow,
    }];
}

static const NSUInteger HostSubtitleMaxBytes = 2 * 1024 * 1024;

@interface HostSubtitleBoundedFetcher : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, assign) BOOL aborted;
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, copy) void (^done)(NSData * _Nullable data, BOOL ok);
@property (nonatomic, strong, nullable) NSURLSession *session;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *task;
@end

@implementation HostSubtitleBoundedFetcher
- (void)startWithRequest:(NSURLRequest *)request completion:(void (^)(NSData * _Nullable, BOOL))done {
    self.buffer = [NSMutableData data];
    self.done = done;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 10.0;
    cfg.timeoutIntervalForResource = 15.0;
    self.session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    self.task = [self.session dataTaskWithRequest:request];
    [self.task resume];
}
- (void)cancel {
    self.aborted = YES;
    [self.task cancel];
    [self.session invalidateAndCancel];
    self.task = nil;
    self.session = nil;
    self.done = nil;
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session; (void)dataTask;
    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
    self.statusCode = http ? http.statusCode : 0;
    BOOL validStatus = (http && http.statusCode >= 200 && http.statusCode < 300);
    if (!validStatus || (http.expectedContentLength > (long long)HostSubtitleMaxBytes)) {
        self.aborted = YES;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    (void)session;
    if (self.aborted) return;
    if (self.buffer.length + data.length > HostSubtitleMaxBytes) {
        self.aborted = YES;
        [dataTask cancel];
        return;
    }
    [self.buffer appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session; (void)task;
    void (^cb)(NSData *, BOOL) = self.done;
    self.done = nil;
    BOOL ok = (!error && !self.aborted && self.statusCode >= 200 && self.statusCode < 300 && self.buffer.length > 0 && self.buffer.length <= HostSubtitleMaxBytes);
    NSData *payload = ok ? [self.buffer copy] : nil;
    [self.session finishTasksAndInvalidate];
    self.session = nil;
    self.task = nil;
    if (cb) cb(payload, ok);
}
@end

@interface HostSubtitleOverlayView ()
@property (nonatomic, strong) UIView *pillContainer;
@property (nonatomic, strong) UILabel *captionLabel;
@property (nonatomic, strong) UIView *secondaryPill;
@property (nonatomic, strong) UILabel *secondaryLabel;
@property (nonatomic, strong) NSLayoutConstraint *bottomConstraint;
@property (nonatomic, copy) NSArray<HostSubtitleCue *> *cues;
@property (nonatomic, copy) NSArray<HostSubtitleCue *> *secondaryCues;
@property (nonatomic, strong, nullable) HostSubtitleBoundedFetcher *fetchTask;
@property (nonatomic, strong, nullable) HostSubtitleBoundedFetcher *secondaryFetcher;
@property (nonatomic, assign) NSTimeInterval lastPlaybackTime;
@property (nonatomic, assign) NSUInteger loadGeneration;
@property (nonatomic, assign) NSUInteger secondaryLoadGeneration;
- (UIView *)makePillWithLabel:(UILabel * __strong *)outLabel accessibilityID:(NSString *)axID;
- (void)applyCaptionStyle;
@end

@implementation HostSubtitleOverlayView

+ (NSArray<HostSubtitleCue *> *)parseSubtitleText:(NSString *)rawText {
    if (![rawText isKindOfClass:NSString.class] || !rawText.length) return @[];
    NSString *normalized = [rawText stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSMutableArray<HostSubtitleCue *> *result = [NSMutableArray array];

    if ([normalized containsString:@"[Events]"] || [normalized containsString:@"Dialogue:"]) {
        NSInteger startIdx = 1, endIdx = 2, textIdx = 9, minFields = 10;
        for (NSString *line in [normalized componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"Format:"]) {
                NSArray<NSString *> *cols = [[line substringFromIndex:7] componentsSeparatedByString:@","];
                NSInteger sCol = -1, eCol = -1, tCol = -1;
                for (NSUInteger i = 0; i < cols.count; i++) {
                    NSString *col = [[cols[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
                    if ([col isEqualToString:@"start"]) sCol = (NSInteger)i;
                    else if ([col isEqualToString:@"end"]) eCol = (NSInteger)i;
                    else if ([col isEqualToString:@"text"]) tCol = (NSInteger)i;
                }
                if (sCol >= 0 && eCol >= 0 && tCol >= 0) {
                    startIdx = sCol; endIdx = eCol; textIdx = tCol; minFields = (NSInteger)MAX(MAX(sCol, eCol), tCol) + 1;
                }
                continue;
            }
            if (![line hasPrefix:@"Dialogue:"]) continue;
            NSArray<NSString *> *fields = [[line substringFromIndex:9] componentsSeparatedByString:@","];
            if ((NSInteger)fields.count < minFields) continue;
            NSTimeInterval start = HostSubtitleParseTimestamp(fields[(NSUInteger)startIdx]);
            NSTimeInterval end = HostSubtitleParseTimestamp(fields[(NSUInteger)endIdx]);
            if (start < 0 || end <= start) continue;
            NSString *raw = [[fields subarrayWithRange:NSMakeRange((NSUInteger)textIdx, fields.count - (NSUInteger)textIdx)] componentsJoinedByString:@","];
            if (HostSubtitleContainsVectorDrawing(raw)) continue;
            NSString *clean = HostSubtitleStripTags(raw);
            if (!clean.length) continue;
            HostSubtitleCue *cue = [HostSubtitleCue new];
            cue.startTime = start;
            cue.endTime = end;
            cue.text = clean;
            cue.attributedText = HostSubtitleBuildRichText(raw, 16.0, UIColor.whiteColor);
            [result addObject:cue];
        }
    } else {
        static NSRegularExpression *blankLineRegex = nil;
        static dispatch_once_t blankOnce;
        dispatch_once(&blankOnce, ^{
            blankLineRegex = [NSRegularExpression regularExpressionWithPattern:@"\n[ \t]+\n" options:0 error:NULL];
        });
        NSString *blockNormalized = blankLineRegex
            ? [blankLineRegex stringByReplacingMatchesInString:normalized options:0 range:NSMakeRange(0, normalized.length) withTemplate:@"\n\n"]
            : normalized;
        for (NSString *block in [blockNormalized componentsSeparatedByString:@"\n\n"]) {
            NSArray<NSString *> *lines = [block componentsSeparatedByString:@"\n"];
            NSInteger timingIdx = -1;
            for (NSUInteger i = 0; i < lines.count; i++) {
                if ([lines[i] containsString:@"-->"]) { timingIdx = (NSInteger)i; break; }
            }
            if (timingIdx < 0 || (NSUInteger)(timingIdx + 1) >= lines.count) continue;
            NSArray<NSString *> *bounds = [lines[(NSUInteger)timingIdx] componentsSeparatedByString:@"-->"];
            if (bounds.count < 2) continue;
            NSString *endToken = [[bounds[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsSeparatedByString:@" "].firstObject ?: @"";
            NSTimeInterval start = HostSubtitleParseTimestamp(bounds[0]);
            NSTimeInterval end = HostSubtitleParseTimestamp(endToken);
            if (start < 0 || end <= start) continue;
            NSString *body = [[lines subarrayWithRange:NSMakeRange((NSUInteger)timingIdx + 1, lines.count - (NSUInteger)timingIdx - 1)] componentsJoinedByString:@"\n"];
            NSString *clean = HostSubtitleStripTags(body);
            if (!clean.length) continue;
            HostSubtitleCue *cue = [HostSubtitleCue new];
            cue.startTime = start;
            cue.endTime = end;
            cue.text = clean;
            cue.attributedText = HostSubtitleBuildRichText(body, 16.0, UIColor.whiteColor);
            [result addObject:cue];
        }
    }

    [result sortUsingComparator:^NSComparisonResult(HostSubtitleCue *a, HostSubtitleCue *b) {
        if (a.startTime < b.startTime) return NSOrderedAscending;
        if (a.startTime > b.startTime) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSTimeInterval runningMax = 0.0;
    for (HostSubtitleCue *cue in result) {
        if (cue.endTime > runningMax) runningMax = cue.endTime;
        cue.maxEndPrefix = runningMax;
    }
    return result.copy;
}

- (void)dealloc {
    [_fetchTask cancel];
    [_secondaryFetcher cancel];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        _fontScale = 1.0;
        _timeOffset = 0.0;
        _subtitlesEnabled = YES;
        _textColor = UIColor.whiteColor;
        _backgroundOpacity = 0.62;
        _bottomMargin = 18.0;
        _cues = @[];
        _secondaryCues = @[];

        _pillContainer = [self makePillWithLabel:&_captionLabel accessibilityID:@"media.subtitle.overlay"];
        _secondaryPill = [self makePillWithLabel:&_secondaryLabel accessibilityID:@"media.subtitle.secondary"];
        [self addSubview:_secondaryPill];
        [self addSubview:_pillContainer];

        _bottomConstraint = [_pillContainer.bottomAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.bottomAnchor constant:-_bottomMargin];
        [NSLayoutConstraint activateConstraints:@[
            [_pillContainer.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            _bottomConstraint,
            [_pillContainer.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:16],
            [_pillContainer.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-16],
            [_secondaryPill.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_secondaryPill.bottomAnchor constraintEqualToAnchor:_pillContainer.topAnchor constant:-6],
            [_secondaryPill.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:16],
            [_secondaryPill.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-16],
        ]];
        [self applyCaptionStyle];
    }
    return self;
}

- (UIView *)makePillWithLabel:(UILabel * __strong *)outLabel accessibilityID:(NSString *)axID {
    UIView *pill = [UIView new];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.backgroundColor = [UIColor colorWithWhite:0.0 alpha:self.backgroundOpacity];
    HostApplyContinuousCorners(pill, 10.0);
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.hidden = YES;

    UILabel *lbl = [UILabel new];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.numberOfLines = 0;
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.textColor = self.textColor;
    lbl.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.85];
    lbl.shadowOffset = CGSizeMake(0, 1);
    lbl.accessibilityIdentifier = axID;
    [pill addSubview:lbl];
    [NSLayoutConstraint activateConstraints:@[
        [lbl.topAnchor constraintEqualToAnchor:pill.topAnchor constant:5],
        [lbl.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-5],
        [lbl.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:10],
        [lbl.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-10],
    ]];
    *outLabel = lbl;
    return pill;
}

- (void)applyCaptionStyle {
    CGFloat clamped = MIN(1.6, MAX(0.8, self.fontScale));
    UIFont *mainFont = [UIFont systemFontOfSize:round(16.0 * clamped) weight:UIFontWeightSemibold];
    UIFont *secFont = [UIFont systemFontOfSize:round(13.0 * clamped) weight:UIFontWeightMedium];
    self.captionLabel.font = mainFont;
    self.captionLabel.textColor = self.textColor ?: UIColor.whiteColor;
    self.secondaryLabel.font = secFont;
    self.secondaryLabel.textColor = [(self.textColor ?: UIColor.whiteColor) colorWithAlphaComponent:0.9];
    UIColor *bg = [UIColor colorWithWhite:0.0 alpha:MIN(0.95, MAX(0.0, self.backgroundOpacity))];
    self.pillContainer.backgroundColor = bg;
    self.secondaryPill.backgroundColor = bg;
    self.bottomConstraint.constant = -MAX(4.0, self.bottomMargin);
}

- (void)setFontScale:(CGFloat)fontScale { _fontScale = MIN(1.6, MAX(0.8, fontScale)); [self applyCaptionStyle]; }
- (void)setTextColor:(UIColor *)textColor { _textColor = textColor ?: UIColor.whiteColor; [self applyCaptionStyle]; }
- (void)setBackgroundOpacity:(CGFloat)backgroundOpacity { _backgroundOpacity = MIN(0.95, MAX(0.0, backgroundOpacity)); [self applyCaptionStyle]; }
- (void)setBottomMargin:(CGFloat)bottomMargin { _bottomMargin = bottomMargin; [self applyCaptionStyle]; }

- (void)setTimeOffset:(NSTimeInterval)timeOffset {
    _timeOffset = timeOffset;
    [self updateForPlaybackTime:self.lastPlaybackTime];
}

- (void)setSubtitlesEnabled:(BOOL)subtitlesEnabled {
    _subtitlesEnabled = subtitlesEnabled;
    if (!subtitlesEnabled) { self.pillContainer.hidden = YES; self.secondaryPill.hidden = YES; }
    else [self updateForPlaybackTime:self.lastPlaybackTime];
}

- (NSUInteger)cueCount { return self.cues.count; }
- (NSUInteger)secondaryCueCount { return self.secondaryCues.count; }

- (void)loadSubtitleText:(NSString *)rawText {
    self.loadGeneration += 1;
    self.cues = [HostSubtitleOverlayView parseSubtitleText:rawText];
    [self updateForPlaybackTime:self.lastPlaybackTime];
}

- (void)fetchURL:(NSURL *)url
         headers:(NSDictionary<NSString *, NSString *> *)headers
       secondary:(BOOL)secondary
      completion:(void (^)(BOOL, NSUInteger))completion {
    NSUInteger generation = 0;
    if (secondary) {
        self.secondaryLoadGeneration += 1;
        generation = self.secondaryLoadGeneration;
        [self.secondaryFetcher cancel];
        self.secondaryFetcher = nil;
    } else {
        self.loadGeneration += 1;
        generation = self.loadGeneration;
        [self.fetchTask cancel];
        self.fetchTask = nil;
    }
    if (!url) { if (completion) completion(NO, 0); return; }

    __weak typeof(self) weakSelf = self;
    void (^applyParsed)(NSArray<HostSubtitleCue *> *) = ^(NSArray<HostSubtitleCue *> *parsed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            HostSubtitleOverlayView *owner = weakSelf;
            if (!owner) return;
            if (secondary ? (owner.secondaryLoadGeneration != generation) : (owner.loadGeneration != generation)) return;
            if (secondary) owner.secondaryCues = parsed;
            else owner.cues = parsed;
            [owner updateForPlaybackTime:owner.lastPlaybackTime];
            if (completion) completion(parsed.count > 0, parsed.count);
        });
    };

    if (url.isFileURL) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSArray<HostSubtitleCue *> *parsed = @[];
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:NULL];
            NSNumber *size = attrs[NSFileSize];
            if (!size || size.unsignedIntegerValue <= HostSubtitleMaxBytes) {
                NSData *data = [NSData dataWithContentsOfURL:url];
                if (data.length && data.length <= HostSubtitleMaxBytes) {
                    NSString *raw = HostSubtitleDecodeData(data);
                    parsed = raw.length ? [HostSubtitleOverlayView parseSubtitleText:raw] : @[];
                }
            }
            applyParsed(parsed);
        });
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10.0];
    for (NSString *k in headers) {
        if ([k isKindOfClass:NSString.class] && [headers[k] isKindOfClass:NSString.class]) {
            [req setValue:headers[k] forHTTPHeaderField:k];
        }
    }
    HostSubtitleBoundedFetcher *fetcher = [HostSubtitleBoundedFetcher new];
    if (secondary) self.secondaryFetcher = fetcher;
    else self.fetchTask = fetcher;
    [fetcher startWithRequest:req completion:^(NSData *data, BOOL ok) {
        NSArray<HostSubtitleCue *> *parsed = @[];
        if (ok && data.length) {
            NSString *raw = HostSubtitleDecodeData(data);
            parsed = raw.length ? [HostSubtitleOverlayView parseSubtitleText:raw] : @[];
        }
        applyParsed(parsed);
    }];
}

- (void)loadSubtitleURL:(NSURL *)url headers:(NSDictionary<NSString *, NSString *> *)headers completion:(void (^)(BOOL, NSUInteger))completion {
    [self fetchURL:url headers:headers secondary:NO completion:completion];
}

- (void)loadSecondarySubtitleURL:(NSURL *)url headers:(NSDictionary<NSString *, NSString *> *)headers completion:(void (^)(BOOL, NSUInteger))completion {
    [self fetchURL:url headers:headers secondary:YES completion:completion];
}

- (void)clearSubtitles {
    self.loadGeneration += 1;
    [self.fetchTask cancel];
    self.fetchTask = nil;
    self.cues = @[];
    self.captionLabel.text = nil;
    self.pillContainer.hidden = YES;
}

- (void)clearSecondarySubtitles {
    self.secondaryLoadGeneration += 1;
    [self.secondaryFetcher cancel];
    self.secondaryFetcher = nil;
    self.secondaryCues = @[];
    self.secondaryLabel.text = nil;
    self.secondaryPill.hidden = YES;
}

- (nullable NSString *)activeTextForCues:(NSArray<HostSubtitleCue *> *)cues atTime:(NSTimeInterval)target {
    if (!cues.count) return nil;
    NSInteger lo = 0, hi = (NSInteger)cues.count - 1, candidate = -1;
    while (lo <= hi) {
        NSInteger mid = lo + (hi - lo) / 2;
        if (cues[(NSUInteger)mid].startTime <= target) {
            candidate = mid;
            lo = mid + 1;
        } else {
            hi = mid - 1;
        }
    }
    if (candidate < 0) return nil;
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    for (NSInteger i = candidate; i >= 0; i--) {
        HostSubtitleCue *cue = cues[(NSUInteger)i];
        if (cue.maxEndPrefix < target) break;
        if (cue.startTime <= target && target <= cue.endTime) {
            [active insertObject:cue.text atIndex:0];
        }
    }
    return active.count ? [active componentsJoinedByString:@"\n"] : nil;
}

- (void)updateForPlaybackTime:(NSTimeInterval)playbackTime {
    self.lastPlaybackTime = playbackTime;
    if (!self.subtitlesEnabled || !isfinite(playbackTime)) {
        self.pillContainer.hidden = YES;
        self.secondaryPill.hidden = YES;
        return;
    }
    NSTimeInterval target = playbackTime - self.timeOffset;
    if (self.cues.count) {
        NSInteger lo = 0, hi = (NSInteger)self.cues.count - 1, candidate = -1;
        while (lo <= hi) {
            NSInteger mid = lo + (hi - lo) / 2;
            if (self.cues[(NSUInteger)mid].startTime <= target) { candidate = mid; lo = mid + 1; }
            else { hi = mid - 1; }
        }
        NSMutableArray<NSString *> *active = [NSMutableArray array];
        for (NSInteger i = candidate; i >= 0; i--) {
            HostSubtitleCue *cue = self.cues[(NSUInteger)i];
            if (cue.maxEndPrefix < target) break;
            if (cue.startTime <= target && target <= cue.endTime) { [active insertObject:cue.text atIndex:0]; }
        }
        if (active.count) {
            self.captionLabel.text = [active componentsJoinedByString:@"\n"];
            self.pillContainer.hidden = NO;
        } else {
            self.pillContainer.hidden = YES;
        }
    } else {
        self.pillContainer.hidden = YES;
    }
    NSString *secText = [self activeTextForCues:self.secondaryCues atTime:target];
    if (secText.length) {
        self.secondaryLabel.text = secText;
        self.secondaryPill.hidden = NO;
    } else {
        self.secondaryPill.hidden = YES;
    }
}

@end
