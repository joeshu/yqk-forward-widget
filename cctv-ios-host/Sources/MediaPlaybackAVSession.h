#import <AVFoundation/AVFoundation.h>
#import <math.h>

static float MediaPlaybackDefaultRate(AVPlayer *player) {
    if (player && player.defaultRate > 0.0f) return player.defaultRate;
    if (player && player.rate > 0.0f) return player.rate;
    double saved = [NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"] ? [NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"] : 1.0;
    return (float)(saved > 0.0 ? saved : 1.0);
}
static void MediaPlaybackSetDefaultRate(AVPlayer *player, float rate) {
    float clamped = rate > 0.0f ? rate : 1.0f;
    player.defaultRate = clamped;
}

// KVO 移除 / AVPlayer time observer 移除的统一异常边界：观察者未注册或已被系统移除时
// Foundation 会抛 NSRangeException / NSInvalidArgumentException，拆除路径只记录不崩溃。
// 不用 block：dealloc 中调用时不捕获 self。token 为 nil 时表示移除 KVO，否则移除 time observer。
static void MediaPlaybackGuardedTeardown(NSString *what, id target, NSObject *observer, NSString *keyPath, void *context, id token) {
    if (!target) return;
    @try {
        if (token) [(AVPlayer *)target removeTimeObserver:token];
        else if (observer && keyPath.length) [(NSObject *)target removeObserver:observer forKeyPath:keyPath context:context];
    }
    @catch (NSException *exception) { NSLog(@"[CCTVHost] playback teardown %@ raised %@: %@", what, exception.name, exception.reason); }
}

// A history restore can replay up to 350 ms but must never skip dialogue.
// Scrubbing, quality changes and explicit restarts use exact seeking.
static inline CMTime MediaPlaybackHistoryTolerance(void) {
    return CMTimeMake(210,600);
}

static inline BOOL MediaPlaybackHasWarmBuffer(AVPlayerItem *item, float rate) {
    if(!isfinite(rate)||rate<=0||item.playbackBufferEmpty)return NO;
    CMTime current=item.currentTime;
    if(!CMTIME_IS_NUMERIC(current))return NO;
    double required=MAX(1.5,1.5*rate);
    for(NSValue *value in item.loadedTimeRanges){
        CMTimeRange range=value.CMTimeRangeValue;
        if(!CMTimeRangeContainsTime(range,current))continue;
        double ahead=CMTimeGetSeconds(CMTimeSubtract(CMTimeRangeGetEnd(range),current));
        if(isfinite(ahead)&&ahead>=required)return YES;
    }
    return NO;
}

static inline void MediaPlaybackResumeAVPlayer(AVPlayer *player, AVPlayerItem *observed, BOOL frameReady) {
    AVPlayerItem *item=player.currentItem;
    if(!item||player.timeControlStatus==AVPlayerTimeControlStatusPlaying)return;
    if(item==observed && item.status==AVPlayerItemStatusReadyToPlay &&
       player.timeControlStatus==AVPlayerTimeControlStatusPaused && frameReady &&
       !player.externalPlaybackActive && !player.automaticallyWaitsToMinimizeStalling){
        float rate=MediaPlaybackDefaultRate(player);
        if(MediaPlaybackHasWarmBuffer(item,rate)){
            [player playImmediatelyAtRate:rate];
            return;
        }
    }
    [player play];
}
