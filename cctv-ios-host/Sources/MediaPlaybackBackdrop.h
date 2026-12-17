#pragma once
#import "HostImageLoader.h"

// One artwork layer per presentation. Keep the black base until artwork succeeds.
static inline UIView *MediaInstallPlaybackBackdrop(UIView *host, NSString *url) {
    if (!url.length || UIAccessibilityIsReduceTransparencyEnabled()) return nil;
    UIView *canvas = [[UIView alloc] initWithFrame:host.bounds];
    canvas.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    canvas.userInteractionEnabled = NO;
    canvas.hidden = YES;
    [host insertSubview:canvas atIndex:0];
    UIImageView *poster = [[UIImageView alloc] initWithFrame:canvas.bounds];
    poster.autoresizingMask = canvas.autoresizingMask;
    poster.contentMode = UIViewContentModeScaleAspectFill;
    poster.clipsToBounds = YES;
    poster.alpha = 0.48;
    [canvas addSubview:poster];
    UIVisualEffectView *veil = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    veil.frame = canvas.bounds;
    veil.autoresizingMask = canvas.autoresizingMask;
    [canvas addSubview:veil];
    __weak UIView *weakCanvas = canvas;
    [HostImageLoader.shared loadPosterURL:url intoImageView:poster completion:^(BOOL success, __unused NSTimeInterval delay) {
        weakCanvas.hidden = !success || UIAccessibilityIsReduceTransparencyEnabled();
    }];
    return canvas;
}
