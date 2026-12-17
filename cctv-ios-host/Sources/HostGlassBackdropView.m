#import "HostGlassBackdropView.h"
#import "HostTheme.h"

@interface HostGlassBackdropView ()
- (void)sampleArtwork:(UIImage *)image;
@property(nonatomic,strong) UIColor *artTint;
@property(nonatomic,weak) UIImage *requestedArt;
@property(nonatomic,weak) HostCinemaArtworkView *artworkOwner;
@property(nonatomic,strong) CAGradientLayer *baseGradient;
@property(nonatomic,strong) CAGradientLayer *roseGradient;
@property(nonatomic,strong) CAGradientLayer *blueGradient;
@end

@implementation HostGlassBackdropView

- (instancetype)initWithFrame:(CGRect)frame {
    self=[super initWithFrame:frame];
    if(self){
        self.userInteractionEnabled=NO;
        self.opaque=NO;
        self.baseGradient=[CAGradientLayer layer];
        self.baseGradient.startPoint=CGPointMake(0,0);
        self.baseGradient.endPoint=CGPointMake(1,1);
        [self.layer addSublayer:self.baseGradient];
        self.roseGradient=[CAGradientLayer layer];
        self.roseGradient.type=kCAGradientLayerRadial;
        self.roseGradient.startPoint=CGPointMake(.88,.08);
        self.roseGradient.endPoint=CGPointMake(.48,.48);
        self.roseGradient.locations=@[@0,@1];
        [self.layer addSublayer:self.roseGradient];
        self.blueGradient=[CAGradientLayer layer];
        self.blueGradient.type=kCAGradientLayerRadial;
        self.blueGradient.startPoint=CGPointMake(.08,.78);
        self.blueGradient.endPoint=CGPointMake(.58,.38);
        self.blueGradient.locations=@[@0,@1];
        [self.layer addSublayer:self.blueGradient];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(accessibilityAppearanceChanged:) name:UIAccessibilityReduceTransparencyStatusDidChangeNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(accessibilityAppearanceChanged:) name:UIAccessibilityDarkerSystemColorsStatusDidChangeNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(accessibilityAppearanceChanged:) name:@"HostCinemaAppearanceChanged" object:nil];
        [self refreshAppearance];
    }
    return self;
}

- (void)dealloc {[NSNotificationCenter.defaultCenter removeObserver:self];}
- (void)accessibilityAppearanceChanged:(NSNotification *)note {
    [self refreshAppearance];
    if([note.name isEqual:@"HostCinemaAppearanceChanged"]){
        if(self.artworkOwner.window)[self sampleArtwork:self.artworkOwner.image];
        return;
    }
    HostRefreshAppearanceLayers(self.superview);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds=self.bounds;
    [CATransaction begin];[CATransaction setDisableActions:YES];
    self.baseGradient.frame=bounds;
    self.roseGradient.frame=bounds;
    self.blueGradient.frame=bounds;
    [CATransaction commit];
}

- (void)refreshAppearance {
    BOOL cinema=[self isKindOfClass:HostCinemaBackdropView.class] && ![NSUserDefaults.standardUserDefaults boolForKey:@"cctv.cinemaDisabled.v1"];
    BOOL opaque=UIAccessibilityIsReduceTransparencyEnabled();self.roseGradient.hidden=opaque;self.blueGradient.hidden=opaque;self.backgroundColor=HostBackground();
    UITraitCollection *traits=self.traitCollection;
    UIColor *(^resolved)(UIColor *)=^UIColor *(UIColor *value){return [value resolvedColorWithTraitCollection:traits];};
    self.baseGradient.colors=@[(id)resolved(HostBackground()).CGColor,(id)resolved(HostRaisedSurface()).CGColor];
    BOOL dark=traits.userInterfaceStyle==UIUserInterfaceStyleDark;
    UIColor *accent=[HostAccent() resolvedColorWithTraitCollection:traits];
    UIColor *selected=[HostSelectedSurface() resolvedColorWithTraitCollection:traits];
    if(cinema && dark && !opaque){
        self.baseGradient.colors=@[(id)[UIColor colorWithRed:.055 green:.125 blue:.18 alpha:1].CGColor,
                                   (id)[UIColor colorWithRed:.115 green:.105 blue:.19 alpha:1].CGColor,
                                   (id)resolved(HostBackground()).CGColor];
    }
    // Keep the stronger artwork tint on media pages only.
    float intensity=UIAccessibilityDarkerSystemColorsEnabled()?0:(cinema?1:(dark?0.72:0.60));
    self.roseGradient.opacity=intensity;
    self.blueGradient.opacity=intensity;
    UIColor *roseTint=cinema?[(self.artTint ?: accent) colorWithAlphaComponent:dark?.31:.095]:[accent colorWithAlphaComponent:dark?0.16:0.06];
    UIColor *blueTint=cinema?[(self.artTint?accent:selected) colorWithAlphaComponent:dark?0.17:0.065]:[selected colorWithAlphaComponent:dark?0.22:0.08];
    self.roseGradient.colors=@[(id)resolved(roseTint).CGColor,(id)UIColor.clearColor.CGColor];
    self.blueGradient.colors=@[(id)resolved(blueTint).CGColor,(id)UIColor.clearColor.CGColor];
    [self setNeedsLayout];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previous])[self refreshAppearance];
}

- (void)sampleArtwork:(UIImage *)image {
    if(!image.CGImage || image.isSymbolImage){
        self.requestedArt=nil;
        if(self.artTint){self.artTint=nil;[self refreshAppearance];}
        return;
    }
    if(image==self.requestedArt || [NSUserDefaults.standardUserDefaults boolForKey:@"cctv.cinemaDisabled.v1"])return;
    self.requestedArt=image;
    static NSMapTable<UIImage *,UIColor *> *colors;
    static dispatch_once_t once;
    dispatch_once(&once,^{colors=[NSMapTable weakToStrongObjectsMapTable];});
    UIColor *known=[colors objectForKey:image];
    if(known){self.artTint=known;[self refreshAppearance];return;}
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        unsigned char pixels[64*4]={0};
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx=CGBitmapContextCreate(pixels,8,8,8,32,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb);
        if(!ctx)return;
        CGContextSetInterpolationQuality(ctx,kCGInterpolationLow);
        CGContextDrawImage(ctx,CGRectMake(0,0,8,8),image.CGImage);
        CGContextRelease(ctx);
        CGFloat red=0,green=0,blue=0,total=0;
        for(int i=0;i<256;i+=4){
            CGFloat r=pixels[i]/255.,g=pixels[i+1]/255.,b=pixels[i+2]/255.;
            CGFloat chroma=MAX(r,MAX(g,b))-MIN(r,MIN(g,b));
            if(chroma<.09 || pixels[i+3]<220)continue;
            red+=r*chroma;green+=g*chroma;blue+=b*chroma;total+=chroma;
        }
        UIColor *color=total>0?[UIColor colorWithRed:red/total green:green/total blue:blue/total alpha:1]:nil;
        dispatch_async(dispatch_get_main_queue(),^{
            if(color)[colors setObject:color forKey:image];
            HostGlassBackdropView *back=weakSelf;
            if(!back || back.requestedArt!=image)return;
            back.artTint=color;
            [CATransaction begin];
            [CATransaction setAnimationDuration:UIAccessibilityIsReduceMotionEnabled()?0:.35];
            [back refreshAppearance];
            [CATransaction commit];
        });
    });
}
@end

@implementation HostCinemaBackdropView
@end

@implementation HostCinemaArtworkView
- (void)setImage:(UIImage *)image {
    [super setImage:image];
    if(self.window && self.cinemaBackdrop.artworkOwner==self)[self.cinemaBackdrop sampleArtwork:image];
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if(self.window){
        self.cinemaBackdrop.artworkOwner=self;
        [self.cinemaBackdrop sampleArtwork:self.image];
    }else if(self.cinemaBackdrop.artworkOwner==self){
        self.cinemaBackdrop.artworkOwner=nil;
        self.cinemaBackdrop.requestedArt=nil;
    }
}
@end
