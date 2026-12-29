#import "HostPictureInPictureCoordinator.h"
#import "HostAudioSessionCoordinator.h"
#import "HostImageLoader.h"
#import "MediaPlaybackMPVAdapter.h"
#import "MediaPlaybackCicadaAdapter.h"
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>

NSNotificationName const HostEnginePictureInPictureDidStartNotification = @"CCTVHostEnginePictureInPictureDidStartNotification";
NSNotificationName const HostEnginePictureInPictureDidStopNotification = @"CCTVHostEnginePictureInPictureDidStopNotification";

static const void *kHostAuxPiPControllerKey = &kHostAuxPiPControllerKey;
static const void *kHostPendingPiPSwitchKey = &kHostPendingPiPSwitchKey;
static const void *kHostPlayerControllerPiPActiveKey = &kHostPlayerControllerPiPActiveKey;

@interface HostPictureInPictureCoordinator ()
+ (nullable AVPictureInPictureController *)auxiliaryPiPControllerForOwner:(id)owner;
+ (void)setAuxiliaryPiPController:(nullable AVPictureInPictureController *)controller forOwner:(id)owner;
+ (void)startAuxiliaryPiPWhenPossible:(AVPictureInPictureController *)aux
                                owner:(id)owner
                             deadline:(CFTimeInterval)deadline
                        onUnsupported:(nullable void (^)(NSString *message))onUnsupported;
@end

@implementation HostPictureInPictureCoordinator

+ (BOOL)allowBackgroundAudioEnabled {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults objectForKey:@"allowBackgroundAudio"] ? [defaults boolForKey:@"allowBackgroundAudio"] : YES;
}

+ (BOOL)autoPictureInPictureEnabled {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults objectForKey:@"autoPiP"] ? [defaults boolForKey:@"autoPiP"] : NO;
}

+ (BOOL)preferLowPowerAVPlayerPiPEnabled {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults boolForKey:@"cctv.preferLowPowerAVPlayerPiP.v1"];
}

+ (void)configureAutoPictureInPictureForPlayerController:(nullable AVPlayerViewController *)playerController {
    if (!playerController) return;
    playerController.allowsPictureInPicturePlayback = YES;
    if (@available(iOS 14.2, *)) {
        playerController.canStartPictureInPictureAutomaticallyFromInline = [self autoPictureInPictureEnabled];
    }
}

+ (void)syncAutoPictureInPictureForOwner:(id)owner playerController:(nullable AVPlayerViewController *)playerController {
    BOOL enabled = [self autoPictureInPictureEnabled];
    if (playerController) {
        playerController.allowsPictureInPicturePlayback = YES;
        if (@available(iOS 14.2, *)) {
            playerController.canStartPictureInPictureAutomaticallyFromInline = enabled;
        }
    }
    AVPictureInPictureController *aux = [self auxiliaryPiPControllerForOwner:owner];
    if (aux) {
        if (@available(iOS 14.2, *)) {
            aux.canStartPictureInPictureAutomaticallyFromInline = enabled;
        }
    }
}

+ (void)setPlayerControllerPiPActive:(BOOL)active forOwner:(id)owner {
    if (!owner) return;
    objc_setAssociatedObject(owner, kHostPlayerControllerPiPActiveKey, active ? @YES : @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (nullable AVPictureInPictureController *)auxiliaryPiPControllerForOwner:(id)owner {
    if (!owner) return nil;
    return objc_getAssociatedObject(owner, kHostAuxPiPControllerKey);
}

+ (void)setAuxiliaryPiPController:(nullable AVPictureInPictureController *)controller forOwner:(id)owner {
    if (!owner) return;
    objc_setAssociatedObject(owner, kHostAuxPiPControllerKey, controller, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (BOOL)isPictureInPictureActiveForOwner:(id)owner
                        playerController:(nullable AVPlayerViewController *)playerController
                                  engine:(nullable id<CCTVPlaybackEngine>)engine {
    if (engine && [engine respondsToSelector:@selector(isPictureInPictureActive)] && [engine isPictureInPictureActive]) {
        return YES;
    }
    AVPictureInPictureController *aux = [self auxiliaryPiPControllerForOwner:owner];
    if (aux != nil && aux.isPictureInPictureActive) return YES;
    if (playerController != nil && owner != nil && [objc_getAssociatedObject(owner, kHostPlayerControllerPiPActiveKey) boolValue]) {
        return YES;
    }
    return NO;
}

+ (BOOL)resultSupportsAVPlayerForPiP:(nullable NSDictionary *)result {
    if (![result isKindOfClass:NSDictionary.class]) return NO;
    NSString *raw = [result[@"url"] isKindOfClass:NSString.class] ? result[@"url"] : @"";
    if (!raw.length) return NO;
    NSURL *url = [NSURL URLWithString:raw];
    if (!url) return NO;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if (![@[@"http", @"https", @"file"] containsObject:scheme]) return NO;
    NSString *srcRaw = [result[@"sourceURL"] isKindOfClass:NSString.class] ? result[@"sourceURL"] : ([result[@"originalURL"] isKindOfClass:NSString.class] ? result[@"originalURL"] : @"");
    NSString *srcScheme = srcRaw.length ? ([NSURL URLWithString:srcRaw].scheme.lowercaseString ?: @"") : @"";
    if (srcScheme.length && [@[@"rtmp", @"rtmps", @"rtsp", @"rtsps", @"srt", @"udp", @"rtp"] containsObject:srcScheme] && ![result[@"dashRemuxed"] boolValue]) {
        return NO;
    }
    NSString *ext = url.pathExtension.lowercaseString ?: @"";
    if (srcRaw.length) {
        NSString *srcExt = [NSURL URLWithString:srcRaw].pathExtension.lowercaseString ?: @"";
        if (srcExt.length) ext = srcExt;
    }
    BOOL incompatible = [@[@"mpd", @"flv", @"mkv", @"webm", @"rmvb", @"rm", @"avi", @"wmv", @"asf"] containsObject:ext];
    if (incompatible && ![result[@"dashRemuxed"] boolValue]) return NO;
    NSString *codec = [result[@"videoCodec"] isKindOfClass:NSString.class] ? [result[@"videoCodec"] lowercaseString] : @"";
    if ([@[@"vp8", @"vp9", @"av1", @"h263"] containsObject:codec]) return NO;
    NSString *lowerRaw = raw.lowercaseString;
    if ([lowerRaw containsString:@".flv?"] || [lowerRaw containsString:@"format=flv"] || [lowerRaw containsString:@"type=flv"]) return NO;
    return YES;
}

+ (BOOL)canStartPictureInPictureForPlayerController:(nullable AVPlayerViewController *)playerController
                                             engine:(nullable id<CCTVPlaybackEngine>)engine
                                      currentResult:(nullable NSDictionary *)result {
    if (!AVPictureInPictureController.isPictureInPictureSupported) return NO;
    if (engine) {
        if ([engine respondsToSelector:@selector(isPictureInPictureSupported)] && [engine isPictureInPictureSupported]) {
            return YES;
        }
        if ([engine isKindOfClass:MediaPlaybackCicadaAdapter.class]) {
            return [self resultSupportsAVPlayerForPiP:result];
        }
        return NO;
    }
    return playerController != nil && playerController.player != nil;
}

+ (BOOL)togglePictureInPictureForOwner:(id)owner
                      playerController:(nullable AVPlayerViewController *)playerController
                         avPlayerLayer:(nullable AVPlayerLayer *)playerLayer
                                engine:(nullable id<CCTVPlaybackEngine>)engine
                         currentResult:(nullable NSDictionary *)result
                         delegateOwner:(nullable id<AVPictureInPictureControllerDelegate>)delegateOwner
             onCicadaFallbackToAVPlayer:(nullable dispatch_block_t)onCicadaFallback
                  onUnsupportedMessage:(nullable void (^)(NSString *message))onUnsupported {
    if (!AVPictureInPictureController.isPictureInPictureSupported) {
        if (onUnsupported) onUnsupported(@"当前设备不支持系统画中画");
        return NO;
    }

    // 1. 若外部引擎（MPV）支持原生 PiP（T24 帧供给）
    if (engine) {
        if ([engine respondsToSelector:@selector(isPictureInPictureSupported)] && [engine isPictureInPictureSupported]) {
            if ([engine respondsToSelector:@selector(isPictureInPictureActive)] && [engine isPictureInPictureActive]) {
                if ([engine respondsToSelector:@selector(stopPictureInPicture)]) [engine stopPictureInPicture];
                return YES;
            }
            if ([engine isKindOfClass:MediaPlaybackMPVAdapter.class] &&
                [self preferLowPowerAVPlayerPiPEnabled] &&
                [self resultSupportsAVPlayerForPiP:result] &&
                onCicadaFallback) {
                [self markPendingPiPAfterSwitchForOwner:owner];
                onCicadaFallback();
                return YES;
            }
            if ([engine respondsToSelector:@selector(startPictureInPicture)]) {
                [engine startPictureInPicture];
                return YES;
            }
        }
        // 2. Cicada 路径（A4）：SDK 无原生 PiP API，同线路同清晰度切 AVPlayer 后开启 PiP
        if ([engine isKindOfClass:MediaPlaybackCicadaAdapter.class]) {
            if ([self resultSupportsAVPlayerForPiP:result] && onCicadaFallback) {
                [self markPendingPiPAfterSwitchForOwner:owner];
                onCicadaFallback();
                return YES;
            }
            if (onUnsupported) onUnsupported(@"该线路不支持画中画");
            return NO;
        }
        if (onUnsupported) onUnsupported(@"当前播放内核暂不支持画中画");
        return NO;
    }

    // 3. AVPlayer 路径（A1 / A2）
    [[HostAudioSessionCoordinator shared] activateMoviePlaybackSessionForOwner:@"avplayer_pip" error:NULL];
    AVPictureInPictureController *aux = [self auxiliaryPiPControllerForOwner:owner];
    if (aux.isPictureInPictureActive) {
        [aux stopPictureInPicture];
        return YES;
    }
    if (!playerLayer || !playerController.player) {
        if (onUnsupported) onUnsupported(@"画面尚未就绪，请稍后再试画中画");
        return NO;
    }
    if (!aux || aux.playerLayer != playerLayer) {
        aux = [[AVPictureInPictureController alloc] initWithPlayerLayer:playerLayer];
        aux.delegate = delegateOwner;
        if (@available(iOS 14.2, *)) {
            aux.canStartPictureInPictureAutomaticallyFromInline = [self autoPictureInPictureEnabled];
        }
        [self setAuxiliaryPiPController:aux forOwner:owner];
    }
    if (!aux) {
        if (onUnsupported) onUnsupported(@"无法初始化系统画中画");
        return NO;
    }
    [self startAuxiliaryPiPWhenPossible:aux owner:owner deadline:(CACurrentMediaTime() + 1.5) onUnsupported:onUnsupported];
    return YES;
}

+ (void)startAuxiliaryPiPWhenPossible:(AVPictureInPictureController *)aux
                                owner:(id)owner
                             deadline:(CFTimeInterval)deadline
                        onUnsupported:(nullable void (^)(NSString *message))onUnsupported {
    if (!aux || !owner || [self auxiliaryPiPControllerForOwner:owner] != aux) return;
    if (aux.isPictureInPictureActive) return;
    if (aux.isPictureInPicturePossible) {
        [aux startPictureInPicture];
        return;
    }
    if (CACurrentMediaTime() >= deadline) {
        if (onUnsupported) onUnsupported(@"画面尚未就绪，请稍后再试画中画");
        return;
    }
    __weak id weakOwner = owner;
    __weak AVPictureInPictureController *weakAux = aux;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        id strongOwner = weakOwner;
        AVPictureInPictureController *strongAux = weakAux;
        if (!strongOwner || !strongAux) return;
        [self startAuxiliaryPiPWhenPossible:strongAux owner:strongOwner deadline:deadline onUnsupported:onUnsupported];
    });
}

+ (void)stopAuxiliaryPictureInPictureForOwner:(id)owner {
    AVPictureInPictureController *aux = [self auxiliaryPiPControllerForOwner:owner];
    if (aux.isPictureInPictureActive) {
        [aux stopPictureInPicture];
    }
    [self setAuxiliaryPiPController:nil forOwner:owner];
}

+ (void)markPendingPiPAfterSwitchForOwner:(id)owner {
    if (!owner) return;
    objc_setAssociatedObject(owner, kHostPendingPiPSwitchKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (BOOL)consumePendingPiPAfterSwitchForOwner:(id)owner {
    if (!owner) return NO;
    NSNumber *flag = objc_getAssociatedObject(owner, kHostPendingPiPSwitchKey);
    objc_setAssociatedObject(owner, kHostPendingPiPSwitchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return flag.boolValue;
}

+ (void)clearPendingPiPAfterSwitchForOwner:(id)owner {
    if (!owner) return;
    objc_setAssociatedObject(owner, kHostPendingPiPSwitchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (nullable NSString *)posterURLFromContext:(nullable NSDictionary *)context {
    if (![context isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *detail = [context[@"detail"] isKindOfClass:NSDictionary.class] ? context[@"detail"] : nil;
    NSDictionary *item = [context[@"item"] isKindOfClass:NSDictionary.class] ? context[@"item"] : nil;
    NSArray *candidates = @[
        detail[@"pic"] ?: @"",
        detail[@"poster"] ?: @"",
        detail[@"cover"] ?: @"",
        item[@"pic"] ?: @"",
        item[@"poster"] ?: @"",
        item[@"cover"] ?: @""
    ];
    for (id value in candidates) {
        if ([value isKindOfClass:NSString.class]) {
            NSString *trimmed = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length > 0 && ([trimmed hasPrefix:@"http://"] || [trimmed hasPrefix:@"https://"])) {
                return trimmed;
            }
        }
    }
    return nil;
}

+ (NSCache<NSString *, UIImage *> *)artworkCache {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSCache new];
        cache.countLimit = 24;
    });
    return cache;
}

+ (MPMediaItemArtwork *)mediaArtworkWithImage:(UIImage *)image {
    CGSize size = (image.size.width > 0 && image.size.height > 0) ? image.size : CGSizeMake(300, 300);
    return [[MPMediaItemArtwork alloc] initWithBoundsSize:size requestHandler:^UIImage * _Nonnull(__unused CGSize targetSize) {
        return image;
    }];
}

+ (void)applyNowPlayingInfo:(NSDictionary<NSString *, id> *)baseInfo
                 artworkURL:(nullable NSString *)artworkURL {
    if (!baseInfo) return;
    NSMutableDictionary<NSString *, id> *info = [baseInfo mutableCopy];
    NSString *trimmedURL = [artworkURL isKindOfClass:NSString.class]
        ? [artworkURL stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        : nil;

    if (trimmedURL.length > 0) {
        UIImage *cached = [[self artworkCache] objectForKey:trimmedURL];
        if (cached) {
            info[MPMediaItemPropertyArtwork] = [self mediaArtworkWithImage:cached];
            MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = info;
            return;
        }
    }

    // 立即写入文本与进度信息（绝不阻塞），随后复用 HostImageLoader 缓存异步补写封面。
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = info;
    if (!trimmedURL.length) return;

    NSString *expectedTitle = [info[MPMediaItemPropertyTitle] isKindOfClass:NSString.class] ? info[MPMediaItemPropertyTitle] : @"";
    UIImageView *scratch = [UIImageView new];
    [[HostImageLoader shared] loadPosterURL:trimmedURL intoImageView:scratch completion:^(BOOL succeeded, __unused NSTimeInterval retryAfter) {
        UIImage *loaded = scratch.image;
        if (!succeeded || !loaded) return;
        [[self artworkCache] setObject:loaded forKey:trimmedURL];
        NSDictionary *current = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
        if (!current) return;
        NSString *currentTitle = [current[MPMediaItemPropertyTitle] isKindOfClass:NSString.class] ? current[MPMediaItemPropertyTitle] : @"";
        if (expectedTitle.length && ![currentTitle isEqualToString:expectedTitle]) return;
        NSMutableDictionary *updated = [current mutableCopy];
        updated[MPMediaItemPropertyArtwork] = [self mediaArtworkWithImage:loaded];
        MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = updated;
    }];
}

static id sActivePiPOwner = nil;
static dispatch_block_t sActivePiPTeardown = nil;

+ (void)retainActivePiPOwner:(id)owner teardownPrevious:(nullable dispatch_block_t)teardown {
    if (!owner) return;
    dispatch_block_t work = ^{
        if (sActivePiPOwner && sActivePiPOwner != owner) {
            id prevOwner = sActivePiPOwner;
            dispatch_block_t prevTeardown = sActivePiPTeardown;
            sActivePiPOwner = nil;
            sActivePiPTeardown = nil;
            if (prevTeardown) prevTeardown();
            (void)prevOwner;
        }
        sActivePiPOwner = owner;
        sActivePiPTeardown = [teardown copy];
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

+ (void)releaseActivePiPOwner:(nullable id)owner {
    dispatch_block_t work = ^{
        if (!owner || sActivePiPOwner == owner) {
            sActivePiPOwner = nil;
            sActivePiPTeardown = nil;
        }
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

@end
