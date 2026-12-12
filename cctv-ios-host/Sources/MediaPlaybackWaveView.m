#import "MediaPlaybackWaveView.h"
#import "HostTheme.h"

@interface MediaPlaybackWaveView ()
@property(nonatomic,weak) UILabel *title;
@property(nonatomic) CFTimeInterval lastWavePulse;
@end

@implementation MediaPlaybackWaveView
+ (instancetype)attachToTitle:(UILabel *)title {
    MediaPlaybackWaveView *wave=[[self alloc] initWithImage:[UIImage systemImageNamed:@"waveform"]];
    wave.tintColor=HostAccent();
    wave.contentMode=UIViewContentModeScaleAspectFit;
    wave.translatesAutoresizingMaskIntoConstraints=NO;
    wave.isAccessibilityElement=NO;
    wave.alpha=0;
    [title.superview addSubview:wave];
    [NSLayoutConstraint activateConstraints:@[
        [wave.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:6],
        [wave.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [wave.widthAnchor constraintEqualToConstant:18],
        [wave.heightAnchor constraintEqualToConstant:18]]];
    wave.title=title;
    return wave;
}

// Animate only on actual progress reports. No repeating timer during pauses.
- (void)pulse {
    CFTimeInterval now=CACurrentMediaTime();
    if(now-self.lastWavePulse<.6 || !self.window || self.title.hidden)return;
    self.lastWavePulse=now;
    if(UIAccessibilityIsReduceMotionEnabled())return;
    CAKeyframeAnimation *pulse=[CAKeyframeAnimation animationWithKeyPath:@"transform.scale.y"];
    pulse.values=@[@.6,@1,@.45,@.95,@.7];
    pulse.duration=.85;
    [self.layer addAnimation:pulse forKey:@"wave"];
    CAKeyframeAnimation *visible=[CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    visible.values=@[@1,@1,@1,@0];
    visible.duration=1.4;
    [self.layer addAnimation:visible forKey:@"playing"];
}
@end
