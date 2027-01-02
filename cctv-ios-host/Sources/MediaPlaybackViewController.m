#import "HostStreamPolicy.h"
#import "HostAudioSessionCoordinator.h"
#import "MediaPlaybackAVSession.h"
#import "MediaPlaybackBackdrop.h"
#import "ForADMSource.h"
#import "MediaPlaybackWaveView.h"
#import "HostGlassBackdropView.h"
#import "PlaybackOverlayController.h"
#import "MediaDescriptor.h"
#import "MediaCapabilityRegistry.h"
#import "MediaKeyRequest.h"
#import "PlaybackCoordinator.h"
#import "MediaPlaybackViewController.h"
#import "MediaPlaybackViewController+Enhancements.h"
#import "HostPlaybackStallRecovery.h"
#import <CommonCrypto/CommonCryptor.h>
#import "HostPlaybackProgress.h"
#import "MediaAPIClient.h"
#import "MediaWebViewController.h"
#import <WebKit/WebKit.h>
#import "MediaEpisodeSelectionViewController.h"
#import "MediaPlaybackHeaders.h"
#import "MediaPlaybackEpisodeFormatter.h"
#import "MediaPlaybackRoutePanelView.h"
#import "MediaPlaybackQualityPanelView.h"
#import "MediaPlaybackSniffFetch.h"
#import "MediaPlaybackDecodeRouter.h"
#import "HostPlaybackAndResourceCoordinators.h"
#import "HostPlaybackSession.h"
#import "MediaPlaybackCicadaAdapter.h"
#import "MediaPlaybackCicadaControls.h"
#import "MediaPlaybackMPVAdapter.h"
#import "MediaPlaybackFullscreenHost.h"
#import "MediaProtocolCapabilities.h"
#import "HostSubtitleOverlayView.h"
#import "MediaPlaybackBufferPolicy.h"
#import "HostMemoryBudgetCoordinator.h"
#import "HostTheme.h"
#import "RuntimeDiagnostics.h"
#import "MediaPlaybackStateStore.h"
#import "MediaPlaybackSettingsCoordinator.h"
#import "MediaSourceHealthStore.h"
#import "ResourcePlayabilityStore.h"
#import "MediaAdaptationMonitor.h"
#import "TVBoxCatalogStore.h"
#import "PyHost.h"
#import "HostPictureInPictureCoordinator.h"
#import "LocalMediaStore.h"
#import "HostPlaybackNetworkMonitor.h"
#import <AVKit/AVKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <objc/runtime.h>
// HostStylePillButton 会把标题字体写死为 14pt 固定字体；调用点再套一层按
// Dynamic Type 缩放的同字号字体，默认字号下外观不变。
static void MediaPlaybackApplyScaledPillFont(UIButton *button) {
    button.titleLabel.font=[[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]];
    button.titleLabel.adjustsFontForContentSizeCategory=YES;
}
static void *CCTVPlayerItemStatusContext = &CCTVPlayerItemStatusContext;
static void *CCTVPlayerTimeControlContext = &CCTVPlayerTimeControlContext;
static void *CCTVPlayerLayerReadyContext = &CCTVPlayerLayerReadyContext;
static void *CCTVPlayerControllerReadyContext = &CCTVPlayerControllerReadyContext;
static NSUInteger const CCTVAutomaticRouteFallbackLimit = 16;
typedef NS_ENUM(NSInteger, MediaPlaybackPanMode) {
    MediaPlaybackPanModeNone,
    MediaPlaybackPanModeSeek,
    MediaPlaybackPanModeBrightness,
    MediaPlaybackPanModeVolume,
    MediaPlaybackPanModeUnsupported
};
static NSString *MediaPlaybackFailureKind(NSError *error, AVPlayerItemErrorLogEvent *networkError) {
    if (networkError.errorStatusCode >= 400) return @"upstream_http_error";
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut: return @"network_timeout";
            case NSURLErrorNotConnectedToInternet: return @"offline";
            case NSURLErrorResourceUnavailable: return @"resource_unavailable";
            case NSURLErrorFileDoesNotExist: return @"media_not_found";
            case NSURLErrorNoPermissionsToReadFile: return @"access_denied";
            default: return @"network_error";
        }
    }
    if([error.domain containsString:@"CoreMedia"])return @"media_stream_error";
    if([error.domain containsString:@"AVFoundation"]&&error.code==-11828)return @"media_open_failed";
    return @"player_error";
}
static NSString *MediaPlaybackFailureMessage(NSError *error, AVPlayerItemErrorLogEvent *networkError) {
    if (networkError.errorStatusCode >= 400)
        return [NSString stringWithFormat:@"上游媒体请求失败（HTTP %ld）· 请重试获取地址或切换线路", (long)networkError.errorStatusCode];
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut: return @"媒体请求超时 · 请检查网络或切换线路";
            case NSURLErrorResourceUnavailable: return @"此线路没有返回可用媒体资源 · 请重试或切换线路";
            case NSURLErrorFileDoesNotExist: return @"媒体地址已失效或不存在 · 请重试获取或切换线路";
            case NSURLErrorNoPermissionsToReadFile: return @"来源拒绝访问媒体 · 请重新获取播放地址或切换线路";
            case NSURLErrorNotConnectedToInternet: return @"当前网络不可用 · 恢复网络后重试";
            default: break;
        }
    }
    if([error.domain containsString:@"AVFoundation"]&&error.code==-11828)
        return @"iOS 无法打开这条媒体流 · 来源可能返回了不可解码内容或失效的清单/分片，请重试解析或切换线路";
    return [NSString stringWithFormat:@"媒体载入失败 · %@", error.localizedDescription.length ? error.localizedDescription : @"请重试或切换线路"];
}
static MediaAPIClient *MediaPlaybackClientForSource(NSDictionary *source) {
    id manifest=source[@"manifest"];
    id rawOptions=[manifest isKindOfClass:NSDictionary.class]?manifest[@"options"]:nil;
    if(!rawOptions)rawOptions=source[@"options"];
    NSDictionary *options=[rawOptions isKindOfClass:NSDictionary.class]?rawOptions:nil;
    if(!options&&[rawOptions isKindOfClass:NSString.class]){
        NSData *data=[rawOptions dataUsingEncoding:NSUTF8StringEncoding];
        id decoded=data.length<=65536?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
        if([decoded isKindOfClass:NSDictionary.class])options=decoded;
    }
    id rawTimeout=options[@"playTimeoutMs"];
    NSInteger timeout=15000;
    if([rawTimeout isKindOfClass:NSNumber.class])timeout=[rawTimeout integerValue];
    else if([rawTimeout isKindOfClass:NSString.class]){
        NSString *text=[rawTimeout stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSScanner *scanner=[NSScanner scannerWithString:text];long long parsed=0;
        if(text.length&&[scanner scanLongLong:&parsed]&&scanner.isAtEnd&&parsed>0)timeout=parsed;
    }
    if(timeout<=0)timeout=15000;
    if(!rawTimeout&&CCTVADMDataYQK(source[@"url"]))timeout=35000;
    timeout=MIN(120000,MAX(1000,timeout));
    NSURL *scriptURL=[source[@"url"] isKindOfClass:NSString.class]?[NSURL URLWithString:source[@"url"]]:nil;
    if([scriptURL.host.lowercaseString isEqual:@"raw.githubusercontent.com"]&&[scriptURL.path.lowercaseString isEqual:@"/joeshu/for-adm/master/cctvhost/yqk.js"])timeout=MAX(timeout,60000);
    NSString *catalogID=[source[@"catalogID"] isKindOfClass:NSString.class]?source[@"catalogID"]:([source[@"tvboxCatalogID"] isKindOfClass:NSString.class]?source[@"tvboxCatalogID"]:@"");MediaAPIClient *client=MediaSourceUsesNativeCatalogAPI(source)?[[MediaAPIClient alloc] initWithTVBoxSource:source?:@{}]:[[MediaAPIClient alloc] initWithPort:[source[@"port"] integerValue] catalogID:catalogID];
    client.playTimeoutMilliseconds=timeout;
    return client;
}
static NSString *MediaPlaybackSelectedParserID(NSDictionary *context) {
    NSDictionary *source=[context[@"source"] isKindOfClass:NSDictionary.class]?context[@"source"]:@{};NSString *sourceID=[source[@"id"] isKindOfClass:NSString.class]?source[@"id"]:([source[@"api"] isKindOfClass:NSString.class]?source[@"api"]:@"default");
    NSString *catalogID=[source[@"catalogID"] isKindOfClass:NSString.class]?source[@"catalogID"]:([source[@"tvboxCatalogID"] isKindOfClass:NSString.class]?source[@"tvboxCatalogID"]:@"");catalogID=[catalogID stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(!catalogID.length)return @"";
    NSString *selected=[context[@"parserID"] isKindOfClass:NSString.class]?context[@"parserID"]:@"";if(!selected.length)selected=[NSUserDefaults.standardUserDefaults stringForKey:[NSString stringWithFormat:@"cctv.media.parser.%@",sourceID]]?:@"";
    for(NSDictionary *parser in [TVBoxCatalogStore playbackParsersForCatalogID:catalogID])if([parser[@"id"] isEqual:selected])return selected;return @"";
}
static NSDictionary *MediaPlaybackDiagnosticSourceFields(NSURL *url) {
    if(!RuntimeDiagnostics.shared.enabled||!url)return @{};
    NSString *host=url.host.lowercaseString?:@"";
    BOOL loopback=[host isEqualToString:@"127.0.0.1"]||[host isEqualToString:@"localhost"]||[host isEqualToString:@"::1"];
    NSURLComponents *parts=[NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];NSMutableOrderedSet<NSString *> *names=[NSMutableOrderedSet orderedSet];BOOL hasSignedParameter=NO;
    for(NSURLQueryItem *item in parts.queryItems?:@[]){NSString *name=item.name.lowercaseString?:@"";if(!name.length)continue;if(names.count<24)[names addObject:item.name];NSString *compact=[[name stringByReplacingOccurrencesOfString:@"_" withString:@""] stringByReplacingOccurrencesOfString:@"-" withString:@""];if([name hasPrefix:@"x-amz-"]||[name hasPrefix:@"x-oss-"]||[compact containsString:@"token"]||[compact containsString:@"sign"]||[compact containsString:@"auth"]||[compact containsString:@"ticket"]||[compact containsString:@"secret"]||[compact containsString:@"credential"]||[compact containsString:@"policy"]||[compact containsString:@"expires"]||[compact containsString:@"expire"]||[compact containsString:@"deadline"]||[compact containsString:@"hdnea"]||[compact hasSuffix:@"key"]||[@[@"key",@"keyid",@"apikey",@"hash",@"st",@"e"] containsObject:compact])hasSignedParameter=YES;}
    return @{@"source_scheme":url.scheme.lowercaseString?:@"",@"source_host":host,@"source_port":url.port?:@0,@"source_extension":url.pathExtension.lowercaseString?:@"",@"source_is_loopback":@(loopback),@"playback_parameter_count":@(parts.queryItems.count),@"playback_parameter_names":names.array,@"playback_has_signed_parameter":@(hasSignedParameter)};
}
static void MediaPlaybackAddAccessLogFields(NSMutableDictionary *fields, AVPlayerItem *item) {
    if (!fields || !item || !RuntimeDiagnostics.shared.enabled) return;
    fields[@"preferred_forward_buffer_seconds"]=@(MAX(0,item.preferredForwardBufferDuration));
    fields[@"playback_likely_to_keep_up"]=@(item.isPlaybackLikelyToKeepUp);
    double position=CMTimeGetSeconds(item.currentTime),buffered=0;
    if(isfinite(position))for(NSValue *value in item.loadedTimeRanges){CMTimeRange range=value.CMTimeRangeValue;double start=CMTimeGetSeconds(range.start),end=CMTimeGetSeconds(CMTimeRangeGetEnd(range));if(isfinite(start)&&isfinite(end)&&start<=position+0.1&&end>position)buffered=MAX(buffered,end-position);}
    fields[@"media_buffered_ahead_seconds"]=@(buffered);
    AVPlayerItemAccessLog *accessLog = item.accessLog;
    NSArray<AVPlayerItemAccessLogEvent *> *events = accessLog.events ?: @[];
    fields[@"access_log_event_count"] = @(events.count);
    AVPlayerItemAccessLogEvent *event = events.lastObject;
    if (event) {
        fields[@"media_requests"] = @(MAX(0, event.numberOfMediaRequests));
        fields[@"media_bytes_transferred"] = @(MAX(0, event.numberOfBytesTransferred));
        fields[@"media_stall_count"] = @(MAX(0, event.numberOfStalls));
        fields[@"media_dropped_video_frames"] = @(MAX(0, event.numberOfDroppedVideoFrames));
        double transferDuration = event.transferDuration;
        double observedBitrate = event.observedBitrate;
        double indicatedBitrate = event.indicatedBitrate;
        double startupTime = event.startupTime;
        if (isfinite(transferDuration) && transferDuration >= 0) fields[@"media_transfer_duration_seconds"] = @(transferDuration);
        if (isfinite(observedBitrate) && observedBitrate >= 0) fields[@"media_observed_bitrate_bps"] = @(observedBitrate);
        if (isfinite(indicatedBitrate) && indicatedBitrate >= 0) fields[@"media_indicated_bitrate_bps"] = @(indicatedBitrate);
        if (isfinite(startupTime) && startupTime >= 0) fields[@"media_reported_startup_seconds"] = @(startupTime);
    }
    CGSize size = item.presentationSize;
    if (isfinite(size.width) && isfinite(size.height) && size.width > 0 && size.height > 0) {
        fields[@"video_presentation_width"] = @((NSInteger)llround(size.width));
        fields[@"video_presentation_height"] = @((NSInteger)llround(size.height));
    }
}
static NSURL *MediaPlaybackOriginalSourceURL(NSDictionary *result) {
    NSString *raw=[result[@"originalURL"] isKindOfClass:NSString.class]?result[@"originalURL"]:nil;
    if(!raw.length)raw=[result[@"url"] isKindOfClass:NSString.class]?result[@"url"]:@"";
    return [NSURL URLWithString:raw];
}
static NSDictionary *MediaPlaybackAVAssetHeaders(NSDictionary *result, NSURL *url) {
    NSDictionary *headers=MediaPlaybackHeadersFromResult(result);
    NSString *host=url.host.lowercaseString?:@"";
    BOOL loopback=[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:host];
    // The local service already owns the upstream headers; do not send source
    // credentials back to loopback. Warming and playback must use identical options.
    NSURL *originURL=MediaPlaybackOriginalSourceURL(result)?:url;
    if(loopback){NSMutableDictionary *local=[([originURL.absoluteString isEqualToString:url.absoluteString]?headers:@{}) mutableCopy];NSString *tok=PyHostControlToken();if(tok.length)local[@"X-CCTVHost-Token"]=tok;return local.copy;}
    NSDictionary *scoped=MediaPlaybackHeadersScopedToURL(headers,originURL,url);
    if(!scoped.count)return @{@"User-Agent":@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"};
    return scoped;
}
static NSURL *MediaPlaybackEpisodePageFallbackURL(NSDictionary *episode) {
    NSString *raw=[episode[@"id"] isKindOfClass:NSString.class]?episode[@"id"]:@"";
    if(!raw.length||raw.length>8192||[raw rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound)return nil;
    NSURLComponents *parts=[NSURLComponents componentsWithString:raw];
    if(!parts||![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]||!parts.host.length||parts.user.length||parts.password.length)return nil;
    if(MediaPlaybackResultSupportsNativePlayback(@{@"url":raw}))return nil;
    return parts.URL;
}
static NSData *MediaPlaybackNormalizedAES128KeyData(NSData *rawData, NSString *fallbackHexOrB64) {
    NSString *candidate = nil;
    if (rawData.length == 16) return rawData;
    if (rawData.length > 0 && rawData.length <= 4096) {
        candidate = [[[NSString alloc] initWithData:rawData encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([candidate hasPrefix:@"{"] && [candidate hasSuffix:@"}"]) {
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:rawData options:0 error:NULL];
            if ([obj isKindOfClass:NSDictionary.class]) {
                id k = obj[@"key"] ?: obj[@"data"] ?: obj[@"k"];
                if ([k isKindOfClass:NSString.class]) candidate = [(NSString *)k stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            }
        }
    }
    if (!candidate.length && fallbackHexOrB64.length) {
        candidate = [fallbackHexOrB64 stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (!candidate.length) return rawData;
    NSRange colon = [candidate rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location != NSNotFound && colon.location + 1 < candidate.length) {
        candidate = [candidate substringFromIndex:colon.location + 1];
    }
    if ([candidate.lowercaseString hasPrefix:@"0x"]) candidate = [candidate substringFromIndex:2];
    if (candidate.length == 32) {
        NSMutableData *hexData = [NSMutableData dataWithCapacity:16];
        BOOL validHex = YES;
        for (NSUInteger i = 0; i < 32; i += 2) {
            unsigned int byteVal = 0;
            NSScanner *scanner = [NSScanner scannerWithString:[candidate substringWithRange:NSMakeRange(i, 2)]];
            if (![scanner scanHexInt:&byteVal]) { validHex = NO; break; }
            uint8_t b = (uint8_t)byteVal;
            [hexData appendBytes:&b length:1];
        }
        if (validHex && hexData.length == 16) return hexData.copy;
    }
    if (candidate.length >= 20 && candidate.length <= 28) {
        NSString *b64 = [[candidate stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
        while (b64.length % 4 != 0) b64 = [b64 stringByAppendingString:@"="];
        NSData *dec = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (dec.length == 16) return dec;
    }
    return rawData;
}
@interface MediaPlaybackViewController () <PlaybackSession, UIGestureRecognizerDelegate, AVPlayerViewControllerDelegate, AVPictureInPictureControllerDelegate, MediaPlaybackCicadaAdapterDelegate, AVAssetResourceLoaderDelegate, MediaPlaybackSettingsCoordinatorOwner>
@property(nonatomic,strong) UIScrollView *controlsViewport;
@property(nonatomic,strong) PlaybackOverlayController *controlsOverlay;
@property(nonatomic,strong) HostSubtitleOverlayView *subtitleOverlay;
@property(nonatomic) BOOL lastOverlayPlaying;
@property(nonatomic,strong) NSMutableDictionary<NSValue *,MediaKeyRequest *> *keyRequests;
@property(nonatomic,strong) AVPlayer *player;
@property(nonatomic,strong) AVPlayerViewController *playerController;
@property(nonatomic,strong) UIView *videoView;
@property(nonatomic,strong) MediaPlaybackCicadaControls *cicadaControlsBuilder;
@property(nonatomic) BOOL cicadaScrubbing;
@property(nonatomic) NSUInteger scrubRevision;
@property(nonatomic) BOOL scrubSeekPending;
@property(nonatomic,strong) MediaPlaybackFullscreenHost *cicadaFullscreenHost;
@property(nonatomic) BOOL cicadaFullscreenEntrySettling;
@property(nonatomic,copy) NSArray<NSLayoutConstraint *> *cicadaRenderConstraints;
@property(nonatomic,strong) UILabel *throughputLabel;
@property(nonatomic,strong) UIView *gestureSurface;
@property(nonatomic,strong) UILabel *gestureFeedbackLabel;
@property(nonatomic,strong) UIView *inlineNowPlayingPill;
@property(nonatomic,strong) UILabel *inlineNowPlayingLabel;
@property(nonatomic) NSUInteger gestureFeedbackGeneration;
@property(nonatomic) BOOL gestureRateActive;
@property(nonatomic) BOOL gestureLockActive;
@property(nonatomic,strong) UIButton *screenLockButton;
@property(nonatomic,strong) MediaPlaybackSettingsCoordinator *settingsCoordinator;
@property(nonatomic) float gesturePreviousRate;
@property(nonatomic,strong) UIPanGestureRecognizer *playbackPanGesture;
@property(nonatomic,strong) UITapGestureRecognizer *playbackDoubleTapGesture;
@property(nonatomic,strong) UILongPressGestureRecognizer *playbackLongPressGesture;
@property(nonatomic,strong) MPVolumeView *volumeView;
@property(nonatomic,weak) UISlider *volumeSlider;
@property(nonatomic) CGPoint panStartPoint;
@property(nonatomic) NSTimeInterval panStartTime;
@property(nonatomic) NSTimeInterval panTargetTime;
@property(nonatomic) CGFloat panStartValue;
@property(nonatomic) MediaPlaybackPanMode panMode;
@property(nonatomic) CGFloat videoAspectRatio;
@property(nonatomic) BOOL tallVideoViewportLayout;
@property(nonatomic) CGFloat embeddedVideoAspectRatio;
@property(nonatomic,strong) UIView *controlPanel;
@property(nonatomic,strong) MediaPlaybackRoutePanelView *routePanel;
// 仅作 UISmoke KVC `valueForKey:@"lineButtons"` 兼容别名：指向 routePanel.lineButtons。
@property(nonatomic,strong) UIStackView *lineButtons;
@property(nonatomic,strong) MediaPlaybackQualityPanelView *qualityPanel;
// qualityGroup/qualityLabel/qualityScroll/qualityButtons 仅为 UISmoke KVC
// （`valueForKey:@"qualityButtons"` 触发 selectAlternate:）与既有外部约束别名
// 兼容：均指向 qualityPanel 的同名 readonly 子视图。
@property(nonatomic,strong) UIStackView *qualityGroup;
@property(nonatomic,strong) UILabel *qualityLabel;
@property(nonatomic,strong) UIScrollView *qualityScroll;
@property(nonatomic,strong) UIStackView *qualityButtons;
@property(nonatomic,strong) UILabel *episodeTitle;
@property(nonatomic,strong) MediaPlaybackWaveView *playbackWave;
@property(nonatomic,strong) UIButton *episodeButton;
@property(nonatomic,strong) UIButton *nextEpisodeButton;
@property(nonatomic,strong) UIButton *playbackSpeedButton;
@property(nonatomic,strong) UIStackView *playbackActionRow;
@property(nonatomic,strong) UIButton *skipButton;
@property(nonatomic,strong) UIButton *inlineRetryButton;
@property(nonatomic,strong) UIButton *inlineWebButton;
@property(nonatomic,strong) UIButton *inlineOptionsButton;
@property(nonatomic,strong) MediaAPIClient *client;
@property(nonatomic) NSUInteger generation;
@property(nonatomic,strong,nullable) MediaPlaybackCicadaAdapter *cicadaAdapter;
@property(nonatomic,strong,nullable) WKWebView *hiddenSnifferWebView;
@property(nonatomic,strong,nullable) MediaPlaybackSniffFetch *streamSniffTask;
@property(nonatomic,strong,nullable) MediaAPIClient *hedgedClient;
@property(nonatomic,copy,nullable) NSDictionary *hedgedEpisodeResult;
@property(nonatomic) NSInteger hedgedLineIndex;
@property(nonatomic) NSInteger hedgedEpisodeIndex;
@property(nonatomic) CFTimeInterval hedgedAt;
@property(nonatomic) double cicadaAdapterDownloadBPS; // 适配器上报的下载速度，单位 bit/s（除以 8 得字节/秒）
@property(nonatomic) BOOL cicadaAdapterSoftwareDecodeFallbackAttempted; // 适配器路径已试过软件解码重试
@property(nonatomic) NSUInteger attemptedRoutes;
@property(nonatomic,copy,nullable) NSString *mpvFallbackReason;
- (NSString *)avPlayerPlayingStatusText;
@property(nonatomic) BOOL pendingCicadaOptionsMenuRefresh; // 已尝试的路由位掩码，见路由头文件；存储在 playbackSession 中（自定义存取器转发）
@property(nonatomic,strong) HostPlaybackSession *playbackSession; // 统一播放会话：路由选择经由此对象
@property(nonatomic) NSTimeInterval cicadaPosition;
@property(nonatomic) NSTimeInterval cicadaDuration;
@property(nonatomic) NSInteger lineIndex;
@property(nonatomic) NSInteger episodeIndex;
@property(nonatomic) BOOL resolving;
@property(nonatomic) BOOL observingPlayer;
@property(nonatomic,strong) AVPlayerItem *observedItem;
@property(nonatomic) BOOL landscapeLayout;
@property(nonatomic) BOOL playbackLayoutInitialized;
@property(nonatomic,strong) NSArray<NSLayoutConstraint *> *portraitConstraints;
@property(nonatomic,strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property(nonatomic,strong) NSArray<NSLayoutConstraint *> *embeddedConstraints;
@property(nonatomic,strong) NSArray<NSLayoutConstraint *> *embeddedSurfaceConstraints;
@property(nonatomic,strong) NSArray<NSLayoutConstraint *> *embeddedControlConstraints;
@property(nonatomic) BOOL floatingInlineSurfaceInstalled;
@property(nonatomic,strong) NSLayoutConstraint *videoAspectConstraint;
@property(nonatomic,strong) NSLayoutConstraint *portraitTallViewportHeightConstraint;
@property(nonatomic,strong) NSLayoutConstraint *landscapeTallViewportHeightConstraint;
@property(nonatomic,strong) NSLayoutConstraint *throughputPortraitTopConstraint;
@property(nonatomic,strong) NSLayoutConstraint *throughputViewportTopConstraint;
@property(nonatomic,strong) NSLayoutConstraint *gestureFeedbackPortraitTopConstraint;
@property(nonatomic,strong) NSLayoutConstraint *gestureFeedbackViewportTopConstraint;
@property(nonatomic,strong) CAGradientLayer *videoTopScrim;
@property(nonatomic,strong) NSLayoutConstraint *embeddedTallVideoAspectConstraint;
@property(nonatomic,copy) NSDictionary *pendingEpisodeResult;
@property(nonatomic) NSUInteger pendingEpisodeGeneration;
@property(nonatomic) BOOL pictureInPictureActive;
@property(nonatomic,strong) AVPlayerLayer *videoLayer;
@property(nonatomic) BOOL observingVideoLayer;
@property(nonatomic) BOOL observingPlayerControllerReady;
@property(nonatomic) CFTimeInterval playbackStartedAt;
@property(nonatomic,strong) NSTimer *avFirstFrameTimer;
@property(nonatomic) CFTimeInterval avFirstFrameLastCheck;
@property(nonatomic) NSTimeInterval avFirstFrameActiveWait;
@property(nonatomic) NSUInteger playerGeneration;
@property(nonatomic) BOOL terminalPlaybackOutcomeRecorded;
@property(nonatomic) BOOL pendingScreenExit;
@property(nonatomic) BOOL hasVideoTrack;
@property(nonatomic) BOOL confirmedAudioOnly;
@property(nonatomic) BOOL videoTrackInspectionStarted;
@property(nonatomic) BOOL videoFrameReady;
@property(nonatomic) HostPlaybackProgress progressEvidence;
@property(nonatomic) NSUInteger progressMilestone;
@property(nonatomic) NSUInteger diagnosticStallCount;
@property(nonatomic) BOOL progressSummaryRecorded;
@property(nonatomic,copy) NSString *playbackAttemptID;
@property(nonatomic,copy) NSString *playbackProtocolCapability;
@property(nonatomic) BOOL experimentalProtocolNoticeShown;
@property(nonatomic) BOOL playbackFailureRecorded;
@property(nonatomic) NSInteger lastDiagnosticTimeControlStatus;
@property(nonatomic) BOOL hasDiagnosticTimeControlStatus;
@property(nonatomic) NSInteger selectedAlternateIndex;
@property(nonatomic,strong) NSMutableIndexSet *automaticFallbackTriedLineIndexes;
@property(nonatomic,strong) NSMutableIndexSet *automaticFallbackTriedAlternateIndexes;
@property(nonatomic) BOOL awaitingWebPlaybackReturn;
@property(nonatomic) BOOL episodeWebFallbackAvailable;
@property(nonatomic,copy) NSString *diagnosticTraceID;
@property(nonatomic,copy) NSString *pendingResolutionReason;
@property(nonatomic,strong) UIBarButtonItem *playbackOptionsItem;
@property(nonatomic,strong) UIBarButtonItem *retryItem;
@property(nonatomic,strong) UIBarButtonItem *webFallbackItem;
@property(nonatomic,copy) NSDictionary<NSString *,NSString *> *basePlaybackHeaders; // 经自定义存取器转发至 playbackSession。
@property(nonatomic,strong) id progressTimeObserver;
@property(nonatomic,copy) NSDictionary *resumeEntry;
@property(nonatomic,copy) NSDictionary *pendingPlaybackResumeEntry;
@property(nonatomic,strong) NSNumber *pendingPlaybackSeekTime;
@property(nonatomic,strong) NSNumber *pendingQualitySeekTime;
@property(nonatomic) BOOL pendingQualityRestorePlaybackState;
@property(nonatomic) BOOL pendingQualityWasPlaying;
@property(nonatomic) NSUInteger stallRecoveryAttempts; // KVC 兼容的 playbackSession.retryCount 转发
@property(nonatomic) NSTimeInterval lastPersistedPosition; // KVC 兼容的 playbackSession.resumePosition 转发
@property(nonatomic) BOOL resumePromptPending;
@property(nonatomic) BOOL resumePromptShown;
@property(nonatomic,copy) NSString *skipButtonAction;
@property(nonatomic) NSInteger autoSkippedIntroEpisodeIndex;
@property(nonatomic) NSInteger autoSkippedOutroEpisodeIndex;
@property(nonatomic,copy,nullable) NSDictionary *autoSkipContext;
@property(nonatomic) BOOL previousIdleTimerDisabled;
@property(nonatomic) BOOL idleTimerOverrideActive;
@property(nonatomic) UIBackgroundTaskIdentifier backgroundAutoAdvanceTask;
@property(nonatomic) BOOL isAutoAdvancingEpisode;
@property(nonatomic,strong,nullable) MediaAPIClient *prefetchClient;
@property(nonatomic,strong) AVURLAsset *prefetchedAsset;
@property(nonatomic,copy) NSDictionary *prefetchedAssetHeaders;
@property(nonatomic,copy) NSString *prefetchedAssetIdentity;
@property(nonatomic) CFTimeInterval prefetchedAssetAt;
@property(nonatomic,copy) NSString *prefetchedEpisodeIdentity;
@property(nonatomic) CFTimeInterval prefetchLastAttemptAt;
@property(nonatomic) BOOL startupBufferKickUsed;
// The pending position is consumed before the asynchronous seek finishes.
@property(nonatomic,weak) id restoringPlaybackTarget;
@property(nonatomic) BOOL playbackMemoryConstrained;
@property(nonatomic) BOOL cicadaWasLoading;
@property(nonatomic) BOOL playbackSuspendedForVisibility;
@property(nonatomic) BOOL playbackWantsPlayback;
@property(nonatomic) NSUInteger playbackIntentGeneration;
@property(nonatomic) BOOL ignorePausedTimeControlUntilPlaying;
@property(nonatomic) BOOL hasReportedPlaying;
@property(nonatomic,copy,nullable) NSDictionary *prefetchedEpisodeResult;
@property(nonatomic) NSInteger prefetchedLineIndex;
@property(nonatomic) NSInteger prefetchedEpisodeIndex;
@property(nonatomic) CFTimeInterval prefetchedAt;
@property(nonatomic) BOOL prefetchInFlight;
@property(nonatomic) NSUInteger prefetchGeneration;
@property(nonatomic,copy) NSString *prefetchRequestedIdentity;
@property(nonatomic) NSInteger prefetchRequestedLineIndex;
@property(nonatomic) NSInteger prefetchRequestedEpisodeIndex;
@property(nonatomic,copy) void (^promotedPrefetchCompletion)(id result,NSError *error);
- (void)prefetchNextEpisodeIfNeeded;
- (void)stopObservingCurrentPlayback;
- (void)observePlayerLayerIfAvailable;
- (void)inspectVideoTracksForItem:(AVPlayerItem *)item generation:(NSUInteger)generation;
- (AVPlayerLayer *)playerLayerInLayerTree:(CALayer *)root;
- (void)markFirstVideoFrameReadyForItem:(AVPlayerItem *)item;
- (void)buildQualityButtons;
- (void)updateEstimatedThroughput;
- (BOOL)activeEngineSupportsRateWriting;
- (void)applyDecodeModeChange:(NSString *)mode;
- (void)selectAlternate:(UIButton *)sender;
- (void)setRetryAvailable:(BOOL)available;
- (void)recordPlaybackFailureForItem:(AVPlayerItem *)item error:(NSError *)error stage:(NSString *)stage;
- (void)showTerminalPlaybackFailureWithStatus:(NSString *)statusText outcome:(NSString *)outcome failureKind:(NSString *)failureKind;
- (void)startCicadaPlaybackWithResult:(NSDictionary *)result route:(MediaPlaybackDecodeRoute)route url:(NSURL *)url sourceURL:(NSURL *)sourceURL playerGeneration:(NSUInteger)playerGeneration;
- (void)watchAVPlayerFirstFrameForItem:(AVPlayerItem *)item generation:(NSUInteger)playerGeneration url:(NSURL *)url sourceURL:(NSURL *)sourceURL;
- (BOOL)isApplicationActiveForAVFirstFrameWatchdog;
- (void)teardownCicadaAdapter;
- (void)teardownCicadaAdapterUpdatingUI:(BOOL)updateUI;
- (void)advanceFromCicadaFailureWithError:(NSError *)error;
- (void)handleCicadaFirstFrameTimeoutForAdapter:(id)adapter;
- (void)offerResumeForCicada;
- (void)applyPendingPlaybackSeekForCicada;
- (void)markCicadaFirstFrameReady;
- (void)installCicadaControls;
- (void)togglePictureInPicture;
- (void)handleEnginePictureInPictureDidStart:(NSNotification *)notification;- (void)handleEnginePictureInPictureDidStop:(NSNotification *)notification;
- (void)refreshCicadaControls;
- (void)restoreVideoFromCicadaFullscreen;
- (void)mountCicadaRenderView:(UIView *)renderView inHost:(UIView *)host;
- (BOOL)canEnterCicadaFullscreen;
- (BOOL)isCicadaEngineActive;
- (NSTimeInterval)activeEngineCurrentPosition;
- (NSTimeInterval)activeEngineDuration;
- (void)seekActiveEngineToTime:(NSTimeInterval)time completion:(nullable void (^)(BOOL finished))completion;
- (void)setActiveEngineRate:(float)rate;
- (void)pauseActiveEngine;
- (void)playActiveEngine;
- (void)recordPlaybackAttemptOutcome:(NSString *)outcome failureKind:(NSString *)failureKind httpStatus:(NSInteger)httpStatus terminal:(BOOL)terminal;
- (void)configurePlaybackOptions;
- (void)updatePlaybackLayoutForSize:(CGSize)size;
- (void)handlePlaybackPan:(UIPanGestureRecognizer *)recognizer;
- (void)prepareVolumeSlider;
- (UISlider *)volumeSliderInView:(UIView *)view;
- (NSString *)formatMediaTime:(NSTimeInterval)time;
- (void)persistPlaybackProgress;
- (void)updateSkipButtonForCurrentPosition;
- (void)offerResumeForItem:(AVPlayerItem *)item;
- (void)resetAutomaticFallbackLines;
- (BOOL)tryNextAlternateForAutomaticFallback:(NSString *)reason;
- (BOOL)tryNextLineForAutomaticFallback:(NSString *)reason;
- (void)activateBackgroundAudioSessionIfNeeded;
- (void)beginBackgroundAutoAdvanceTaskIfNeeded;
- (void)endBackgroundAutoAdvanceTaskIfNeeded;
- (void)applicationWillEnterForeground:(NSNotification *)notification;
- (void)updateNowPlayingInfoCenter;
- (void)updateForwardBufferForItem:(AVPlayerItem *)item;
- (void)markAutoSkipFlagsForCurrentPosition;
- (void)setPlaybackRate:(double)rate;
- (void)setVideoGravity:(NSString *)gravity;
- (void)rememberIntroEnd;
- (void)rememberOutroSkip;
- (void)setKeepScreenAwake:(BOOL)enabled;
- (void)copyCurrentStreamDiagnostics;
- (void)openAdaptationMonitor;
- (void)playNextEpisodeManually;
- (void)playPreviousEpisodeManually;
- (void)ensureSubtitleOverlayInstalled;
- (void)loadExternalSubtitlesForResult:(NSDictionary *)result headers:(NSDictionary *)headers;
- (void)playResult:(NSDictionary *)result;
- (void)finishNativeStreamSniffFailureForGeneration:(NSUInteger)playerGeneration;
- (void)resolveAndPlay;
-  (void)updateEpisodeTitle;
-  (void)buildLines;
-  (void)teardownHiddenStreamSniffer;
-  (void)clearCurrentPlayerItem;
-  (void)applyPendingPlaybackSeekForItem:(AVPlayerItem *)item;
-  (void)performSkipAction;
-  (void)clearCurrentPlayerItemPreservingPrefetch:(BOOL)preservePrefetch;
-  (void)openWebPlaybackFallback;
-  (AVURLAsset *)consumePrefetchedAssetForURL:(NSURL *)url headers:(NSDictionary *)headers;
-  (AVURLAsset *)assetForPlaybackURL:(NSURL *)url headers:(NSDictionary *)headers;
-  (NSString *)prefetchIdentityForEpisode:(NSDictionary *)episode;
@end

@interface CCTVSnifferMessageProxy : NSObject <WKScriptMessageHandler, WKNavigationDelegate>
@property(nonatomic,copy) void (^onMessage)(NSString *url);
@end
@implementation CCTVSnifferMessageProxy
- (void)userContentController:(WKUserContentController *)c didReceiveScriptMessage:(WKScriptMessage *)m {if([m.body isKindOfClass:NSString.class]&&[(NSString *)m.body length]&&self.onMessage)self.onMessage((NSString *)m.body);}
- (void)webView:(WKWebView *)w decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))h {NSURL *u=a.request.URL;NSString *s=u.scheme.lowercaseString?:@"";if([s isEqualToString:@"about"]){h(WKNavigationActionPolicyAllow);return;}if(!([s isEqualToString:@"http"]||[s isEqualToString:@"https"])||!u.host.length||u.user.length||u.password.length){h(WKNavigationActionPolicyCancel);return;}NSString *host=[[u.host lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]]?:@"";while([host hasSuffix:@"."])host=[host substringToIndex:host.length-1];if(!host.length||[host isEqualToString:@"localhost"]||[host hasSuffix:@".localhost"]||[host hasSuffix:@".local"]||[host hasSuffix:@".internal"]||[host isEqualToString:@"127.0.0.1"]||[host isEqualToString:@"::1"]||[host isEqualToString:@"0.0.0.0"]||[host hasPrefix:@"127."]||[host hasPrefix:@"10."]||[host hasPrefix:@"169.254."]||[host hasPrefix:@"192.168."]||([host containsString:@":"]&&([host hasPrefix:@"fe80:"]||[host hasPrefix:@"fc"]||[host hasPrefix:@"fd"]))){h(WKNavigationActionPolicyCancel);return;}h(WKNavigationActionPolicyAllow);}
@end

@implementation MediaPlaybackViewController
- (HostPlaybackSession *)playbackSession {if(!_playbackSession)_playbackSession=[[HostPlaybackSession alloc] init];return _playbackSession;}
- (NSUInteger)attemptedRoutes {return self.playbackSession.attemptedRoutes;}
- (void)setAttemptedRoutes:(NSUInteger)attemptedRoutes {self.playbackSession.attemptedRoutes=attemptedRoutes;}
- (NSDictionary<NSString *,NSString *> *)basePlaybackHeaders {return self.playbackSession.requestHeaders;}
- (void)setBasePlaybackHeaders:(NSDictionary<NSString *,NSString *> *)headers {self.playbackSession.requestHeaders=headers;}
- (NSUInteger)stallRecoveryAttempts {return self.playbackSession.retryCount;}
- (void)setStallRecoveryAttempts:(NSUInteger)attempts {self.playbackSession.retryCount=attempts;}
- (NSTimeInterval)lastPersistedPosition {return self.playbackSession.resumePosition;}
- (void)setLastPersistedPosition:(NSTimeInterval)position {self.playbackSession.resumePosition=position;}
@synthesize playbackWantsPlayback = _playbackWantsPlayback;
@synthesize playbackSuspendedForVisibility = _playbackSuspendedForVisibility;
- (void)setPlaybackWantsPlayback:(BOOL)value {
    if(_playbackWantsPlayback!=value)self.playbackIntentGeneration++;
    _playbackWantsPlayback=value;
}
- (void)setPlaybackSuspendedForVisibility:(BOOL)value {
    if(_playbackSuspendedForVisibility!=value)self.playbackIntentGeneration++;
    _playbackSuspendedForVisibility=value;
    if(value)self.ignorePausedTimeControlUntilPlaying=YES;
}
- (BOOL)sessionHasContent {return self.resolving||([self.result[@"url"] isKindOfClass:NSString.class]&&[self.result[@"url"] length]>0)||self.player.currentItem!=nil||self.cicadaAdapter!=nil;}
- (BOOL)sessionWantsPlayback {return self.playbackWantsPlayback&&!self.playbackSuspendedForVisibility&&!self.resumePromptPending;}
- (BOOL)sessionIsPlaying {return self.cicadaAdapter?self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying:self.player.timeControlStatus!=AVPlayerTimeControlStatusPaused;}
- (void)sessionPlay {self.playbackWantsPlayback=YES;self.playbackSuspendedForVisibility=NO;if(!self.resolving&&!self.player.currentItem&&!self.cicadaAdapter&&[self.result[@"url"] length])[self playResult:self.result];else [self playActiveEngine];[self updateNowPlayingInfoCenter];}
- (void)sessionPause {self.playbackWantsPlayback=NO;[self pauseActiveEngine];[self updateNowPlayingInfoCenter];}
- (BOOL)sessionStep:(NSInteger)direction {
    NSInteger next=self.episodeIndex+direction;
    if(next<0||next>=(NSInteger)self.episodes.count)return NO;
    [self persistPlaybackProgress];self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=nil;self.pendingQualityRestorePlaybackState=NO;self.playbackWantsPlayback=YES;self.playbackSuspendedForVisibility=NO;self.episodeIndex=next;self.attemptedRoutes=0;self.basePlaybackHeaders=nil;[self resetAutomaticFallbackLines];[self updateEpisodeTitle];[self resolveAndPlay];return YES;
}
- (void)sessionMediaServicesReset {self.status.text=@"音频服务已重置 · 请重试播放";[self setRetryAvailable:YES];}
- (BOOL)sessionSupportsSkipInterval {double d=[self activeEngineDuration];return isfinite(d)&&d>0;}
- (BOOL)sessionSkipByInterval:(NSTimeInterval)delta {double d=[self activeEngineDuration];if(!isfinite(d)||d<=0)return NO;double target=MIN(d,MAX(0,[self activeEngineCurrentPosition]+delta));[self seekActiveEngineToTime:target completion:^(__unused BOOL f){[self updateNowPlayingInfoCenter];}];return YES;}
- (BOOL)sessionSeekToTime:(NSTimeInterval)time {double d=[self activeEngineDuration];if(!isfinite(d)||d<=0||!isfinite(time))return NO;[self seekActiveEngineToTime:MIN(d,MAX(0,time)) completion:^(__unused BOOL f){[self updateNowPlayingInfoCenter];}];return YES;}
- (BOOL)sessionSetRate:(float)rate {float clamped=isfinite(rate)?MIN(3.0f,MAX(0.5f,rate)):1.0f;[NSUserDefaults.standardUserDefaults setDouble:clamped forKey:@"cctv.mediaPlaybackRate"];if(self.cicadaAdapter)[self.cicadaAdapter setRate:clamped];else if(self.player)self.player.rate=self.playbackWantsPlayback?clamped:0.0f;else return NO;[self updateNowPlayingInfoCenter];return YES;}

- (BOOL)shouldAutorotate {return YES;}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {return UIInterfaceOrientationMaskAllButUpsideDown;}
- (NSDictionary *)currentSeason {
    NSDictionary *detail=[self.context[@"detail"] isKindOfClass:NSDictionary.class]?self.context[@"detail"]:@{};
    NSArray *seasons=[detail[@"seasons"] isKindOfClass:NSArray.class]?detail[@"seasons"]:@[];
    id seasonValue=self.context[@"seasonIndex"];
    if(![seasonValue respondsToSelector:@selector(integerValue)])return @{};
    NSInteger index=[seasonValue integerValue];
    return index>=0&&index<seasons.count&&[seasons[(NSUInteger)index] isKindOfClass:NSDictionary.class]?seasons[(NSUInteger)index]:@{};
}
- (NSArray *)lines {
    NSArray *seasonLines=[self.currentSeason[@"lines"] isKindOfClass:NSArray.class]?self.currentSeason[@"lines"]:@[];
    NSDictionary *detail=[self.context[@"detail"] isKindOfClass:NSDictionary.class]?self.context[@"detail"]:@{};
    NSArray *detailLines=[detail[@"lines"] isKindOfClass:NSArray.class]?detail[@"lines"]:@[];
    NSArray *raw=seasonLines.count?seasonLines:detailLines;
    NSMutableArray *clean=[NSMutableArray arrayWithCapacity:raw.count];for(id line in raw)[clean addObject:[line isKindOfClass:NSDictionary.class]?line:@{}];return clean;
}
- (NSArray *)episodes {
    NSArray *lines=self.lines;
    NSArray *raw=@[];
    if(self.lineIndex>=0&&self.lineIndex<lines.count){NSArray *lineEpisodes=[lines[(NSUInteger)self.lineIndex][@"episodes"] isKindOfClass:NSArray.class]?lines[(NSUInteger)self.lineIndex][@"episodes"]:@[];if(lineEpisodes.count)raw=lineEpisodes;}
    if(!raw.count)raw=[self.currentSeason[@"episodes"] isKindOfClass:NSArray.class]?self.currentSeason[@"episodes"]:@[];
    NSMutableArray *clean=[NSMutableArray arrayWithCapacity:raw.count];for(id episode in raw)[clean addObject:[episode isKindOfClass:NSDictionary.class]?episode:@{}];return clean;
}
- (instancetype)init {if((self=[super init])){_lineIndex=0;_episodeIndex=0;_selectedAlternateIndex=-1;_prefetchedLineIndex=-1;_prefetchedEpisodeIndex=-1;_backgroundAutoAdvanceTask=UIBackgroundTaskInvalid;_settingsCoordinator=[[MediaPlaybackSettingsCoordinator alloc] initWithOwner:self];}return self;}
- (void)viewDidLoad {
    [super viewDidLoad];self.playbackWantsPlayback=YES;self.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();self.view.backgroundColor=HostBackground();self.navigationItem.largeTitleDisplayMode=UINavigationItemLargeTitleDisplayModeNever;
    if(!self.embeddedMode){
        HostGlassBackdropView *cinema=[[HostCinemaBackdropView alloc] initWithFrame:self.view.bounds];
        cinema.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
        [self.view insertSubview:cinema atIndex:0];
    }
    self.autoSkippedIntroEpisodeIndex=-1;self.autoSkippedOutroEpisodeIndex=-1;
    self.diagnosticTraceID=[self.context[@"correlationID"] isKindOfClass:NSString.class]&&[self.context[@"correlationID"] length]?self.context[@"correlationID"]:NSUUID.UUID.UUIDString.lowercaseString;
    self.lineIndex=[self.context[@"lineIndex"] integerValue];self.episodeIndex=[self.context[@"episodeIndex"] integerValue];
    if(self.lineIndex<0||self.lineIndex>=self.lines.count)self.lineIndex=0;
    if(self.episodeIndex<0||self.episodeIndex>=self.episodes.count)self.episodeIndex=0;
    [self resetAutomaticFallbackLines];
    self.title=self.context[@"detail"][@"name"]?:self.context[@"item"][@"name"]?:@"影视播放";self.navigationItem.titleView=[UIView new];
    NSDictionary *source=self.context[@"source"]?:@{};self.client=MediaPlaybackClientForSource(source);
    [self configurePlaybackOptions];

    self.videoView=[UIView new];self.videoView.translatesAutoresizingMaskIntoConstraints=NO;self.videoView.backgroundColor=UIColor.blackColor;self.videoView.layer.cornerRadius=10;self.videoView.clipsToBounds=YES;[self.view addSubview:self.videoView];
    self.playerController=[AVPlayerViewController new];self.playerController.delegate=self;[HostPictureInPictureCoordinator configureAutoPictureInPictureForPlayerController:self.playerController];[self addChildViewController:self.playerController];self.playerController.view.translatesAutoresizingMaskIntoConstraints=NO;[self.videoView addSubview:self.playerController.view];[self.playerController didMoveToParentViewController:self];
    [NSLayoutConstraint activateConstraints:@[[self.playerController.view.leadingAnchor constraintEqualToAnchor:self.videoView.leadingAnchor],[self.playerController.view.trailingAnchor constraintEqualToAnchor:self.videoView.trailingAnchor],[self.playerController.view.topAnchor constraintEqualToAnchor:self.videoView.topAnchor],[self.playerController.view.bottomAnchor constraintEqualToAnchor:self.videoView.bottomAnchor]]];
    [self installCicadaControls];
    self.videoTopScrim=[CAGradientLayer layer];self.videoTopScrim.colors=@[(id)UIColor.clearColor.CGColor,(id)UIColor.clearColor.CGColor];self.videoTopScrim.locations=@[@0.0,@1.0];self.videoTopScrim.startPoint=CGPointMake(0.5,0);self.videoTopScrim.endPoint=CGPointMake(0.5,1);self.videoTopScrim.hidden=YES;self.videoTopScrim.opacity=0.0f;self.videoTopScrim.name=@"media-playback-top-scrim";[self.videoView.layer addSublayer:self.videoTopScrim];
    self.throughputLabel=[UILabel new];self.throughputLabel.translatesAutoresizingMaskIntoConstraints=NO;self.throughputLabel.text=@"测速中";self.throughputLabel.textColor=UIColor.whiteColor;self.throughputLabel.font=HostMonospacedDigitFont(11,UIFontWeightSemibold,UIFontTextStyleCaption2);self.throughputLabel.textAlignment=NSTextAlignmentCenter;self.throughputLabel.backgroundColor=[UIColor colorWithWhite:0 alpha:0.68];self.throughputLabel.layer.cornerRadius=11;self.throughputLabel.layer.borderWidth=0.5;self.throughputLabel.layer.borderColor=[UIColor colorWithWhite:1 alpha:0.22].CGColor;self.throughputLabel.clipsToBounds=YES;self.throughputLabel.userInteractionEnabled=NO;self.throughputLabel.accessibilityIdentifier=@"media-playback-throughput";self.throughputLabel.hidden=YES;self.throughputLabel.alpha=0.0;[self.videoView addSubview:self.throughputLabel];self.throughputPortraitTopConstraint=[self.throughputLabel.topAnchor constraintEqualToAnchor:self.videoView.safeAreaLayoutGuide.topAnchor constant:8];self.throughputViewportTopConstraint=[self.throughputLabel.topAnchor constraintEqualToAnchor:self.videoView.topAnchor constant:10];self.throughputViewportTopConstraint.active=NO;[NSLayoutConstraint activateConstraints:@[self.throughputPortraitTopConstraint,[self.throughputLabel.trailingAnchor constraintEqualToAnchor:self.videoView.trailingAnchor constant:-10],[self.throughputLabel.heightAnchor constraintGreaterThanOrEqualToConstant:24],[self.throughputLabel.widthAnchor constraintGreaterThanOrEqualToConstant:68]]];
    self.gestureFeedbackLabel=[UILabel new];self.gestureFeedbackLabel.translatesAutoresizingMaskIntoConstraints=NO;self.gestureFeedbackLabel.hidden=YES;self.gestureFeedbackLabel.numberOfLines=2;self.gestureFeedbackLabel.textAlignment=NSTextAlignmentCenter;self.gestureFeedbackLabel.textColor=UIColor.whiteColor;self.gestureFeedbackLabel.font=[[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]];self.gestureFeedbackLabel.adjustsFontForContentSizeCategory=YES;HostStyleVideoOverlayGlassContainer(self.gestureFeedbackLabel,16.0);self.gestureFeedbackLabel.isAccessibilityElement=NO;UIView *gestureSurface=self.videoView;[gestureSurface addSubview:self.gestureFeedbackLabel];self.gestureFeedbackPortraitTopConstraint=[self.gestureFeedbackLabel.topAnchor constraintEqualToAnchor:self.videoView.safeAreaLayoutGuide.topAnchor constant:8];self.gestureFeedbackViewportTopConstraint=[self.gestureFeedbackLabel.topAnchor constraintEqualToAnchor:gestureSurface.topAnchor constant:16];self.gestureFeedbackViewportTopConstraint.active=NO;[NSLayoutConstraint activateConstraints:@[[self.gestureFeedbackLabel.centerXAnchor constraintEqualToAnchor:gestureSurface.centerXAnchor],self.gestureFeedbackPortraitTopConstraint,[self.gestureFeedbackLabel.heightAnchor constraintGreaterThanOrEqualToConstant:36],[self.gestureFeedbackLabel.widthAnchor constraintLessThanOrEqualToAnchor:gestureSurface.widthAnchor constant:-24],[self.gestureFeedbackLabel.widthAnchor constraintGreaterThanOrEqualToConstant:112]]];
    self.inlineNowPlayingPill=[UIView new];self.inlineNowPlayingPill.translatesAutoresizingMaskIntoConstraints=NO;self.inlineNowPlayingPill.hidden=YES;self.inlineNowPlayingPill.alpha=0.0;self.inlineNowPlayingPill.userInteractionEnabled=NO;self.inlineNowPlayingPill.backgroundColor=[UIColor colorWithWhite:0 alpha:.72];self.inlineNowPlayingPill.layer.cornerRadius=9;self.inlineNowPlayingPill.layer.cornerCurve=kCACornerCurveContinuous;self.inlineNowPlayingPill.isAccessibilityElement=YES;self.inlineNowPlayingPill.accessibilityIdentifier=@"media-inline-now-playing";self.inlineNowPlayingPill.accessibilityHint=@"滚动影片详情时仍显示当前播放集数";[self.videoView addSubview:self.inlineNowPlayingPill];
    self.inlineNowPlayingLabel=[UILabel new];self.inlineNowPlayingLabel.translatesAutoresizingMaskIntoConstraints=NO;self.inlineNowPlayingLabel.font=[UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];self.inlineNowPlayingLabel.textColor=UIColor.whiteColor;self.inlineNowPlayingLabel.numberOfLines=1;self.inlineNowPlayingLabel.lineBreakMode=NSLineBreakByTruncatingTail;self.inlineNowPlayingLabel.isAccessibilityElement=NO;[self.inlineNowPlayingPill addSubview:self.inlineNowPlayingLabel];[self.inlineNowPlayingLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [NSLayoutConstraint activateConstraints:@[[self.inlineNowPlayingPill.leadingAnchor constraintEqualToAnchor:self.videoView.leadingAnchor constant:12],[self.inlineNowPlayingPill.trailingAnchor constraintLessThanOrEqualToAnchor:self.videoView.trailingAnchor constant:-12],[self.inlineNowPlayingPill.bottomAnchor constraintEqualToAnchor:self.videoView.bottomAnchor constant:-50],[self.inlineNowPlayingPill.heightAnchor constraintGreaterThanOrEqualToConstant:28],[self.inlineNowPlayingPill.widthAnchor constraintLessThanOrEqualToAnchor:self.videoView.widthAnchor constant:-24],[self.inlineNowPlayingLabel.leadingAnchor constraintEqualToAnchor:self.inlineNowPlayingPill.leadingAnchor constant:9],[self.inlineNowPlayingLabel.trailingAnchor constraintEqualToAnchor:self.inlineNowPlayingPill.trailingAnchor constant:-9],[self.inlineNowPlayingLabel.topAnchor constraintEqualToAnchor:self.inlineNowPlayingPill.topAnchor constant:5],[self.inlineNowPlayingLabel.bottomAnchor constraintEqualToAnchor:self.inlineNowPlayingPill.bottomAnchor constant:-5]]];
    self.screenLockButton=[UIButton buttonWithType:UIButtonTypeSystem];self.screenLockButton.translatesAutoresizingMaskIntoConstraints=NO;[self.screenLockButton setImage:[UIImage systemImageNamed:@"lock.open"] forState:UIControlStateNormal];HostStyleVideoOverlayGlassButton(self.screenLockButton,18.0);HostInstallPressFeedback(self.screenLockButton);self.screenLockButton.accessibilityIdentifier=@"media-playback-lock-button";self.screenLockButton.accessibilityLabel=@"锁定或解锁播放画面手势";self.screenLockButton.accessibilityValue=@"未锁定";self.screenLockButton.accessibilityHint=@"点按锁定画面手势";self.screenLockButton.hidden=self.embeddedMode;[self.screenLockButton addTarget:self action:@selector(toggleGestureLock) forControlEvents:UIControlEventTouchUpInside];[gestureSurface addSubview:self.screenLockButton];
    [NSLayoutConstraint activateConstraints:@[[self.screenLockButton.leadingAnchor constraintEqualToAnchor:self.videoView.safeAreaLayoutGuide.leadingAnchor constant:12],[self.screenLockButton.centerYAnchor constraintEqualToAnchor:self.videoView.centerYAnchor],[self.screenLockButton.widthAnchor constraintEqualToConstant:44],[self.screenLockButton.heightAnchor constraintEqualToConstant:44]]];
    self.gestureSurface=gestureSurface;
    UITapGestureRecognizer *singleTap=[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleControlsOverlay:)];singleTap.delegate=self;singleTap.cancelsTouchesInView=NO;[gestureSurface addGestureRecognizer:singleTap];
    self.playbackDoubleTapGesture=[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePlaybackDoubleTap:)];self.playbackDoubleTapGesture.numberOfTapsRequired=2;[singleTap requireGestureRecognizerToFail:self.playbackDoubleTapGesture];self.playbackDoubleTapGesture.cancelsTouchesInView=NO;self.playbackDoubleTapGesture.delaysTouchesBegan=NO;[gestureSurface addGestureRecognizer:self.playbackDoubleTapGesture];
    self.playbackLongPressGesture=[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handlePlaybackLongPress:)];self.playbackLongPressGesture.minimumPressDuration=0.48;self.playbackLongPressGesture.cancelsTouchesInView=NO;self.playbackLongPressGesture.allowableMovement=18;[gestureSurface addGestureRecognizer:self.playbackLongPressGesture];
    self.playbackPanGesture=[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePlaybackPan:)];self.playbackPanGesture.delegate=self;self.playbackPanGesture.cancelsTouchesInView=NO;self.playbackPanGesture.maximumNumberOfTouches=1;[gestureSurface addGestureRecognizer:self.playbackPanGesture];

    self.controlPanel=[UIView new];self.controlPanel.translatesAutoresizingMaskIntoConstraints=NO;HostStyleGlassCard(self.controlPanel,18);[self.view addSubview:self.controlPanel];
    UIView *panelViewport=self.controlPanel;
    if(!self.embeddedMode){
        self.controlsViewport=[UIScrollView new];self.controlsViewport.translatesAutoresizingMaskIntoConstraints=NO;self.controlsViewport.alwaysBounceVertical=NO;self.controlsViewport.showsHorizontalScrollIndicator=NO;[self.view addSubview:self.controlsViewport];[self.controlsViewport addSubview:self.controlPanel];panelViewport=self.controlsViewport;
        [NSLayoutConstraint activateConstraints:@[[self.controlPanel.leadingAnchor constraintEqualToAnchor:self.controlsViewport.contentLayoutGuide.leadingAnchor],[self.controlPanel.trailingAnchor constraintEqualToAnchor:self.controlsViewport.contentLayoutGuide.trailingAnchor],[self.controlPanel.topAnchor constraintEqualToAnchor:self.controlsViewport.contentLayoutGuide.topAnchor],[self.controlPanel.bottomAnchor constraintEqualToAnchor:self.controlsViewport.contentLayoutGuide.bottomAnchor],[self.controlPanel.widthAnchor constraintEqualToAnchor:self.controlsViewport.frameLayoutGuide.widthAnchor]]];
        NSLayoutConstraint *preferredHeight=[self.controlsViewport.heightAnchor constraintEqualToAnchor:self.controlPanel.heightAnchor];preferredHeight.priority=UILayoutPriorityDefaultHigh;preferredHeight.active=YES;
    }

    self.routePanel=[MediaPlaybackRoutePanelView new];self.routePanel.translatesAutoresizingMaskIntoConstraints=NO;[self.controlPanel addSubview:self.routePanel];self.lineButtons=self.routePanel.lineButtons;
    self.qualityPanel=[MediaPlaybackQualityPanelView new];self.qualityPanel.translatesAutoresizingMaskIntoConstraints=NO;[self.controlPanel addSubview:self.qualityPanel];self.qualityGroup=self.qualityPanel.qualityGroup;self.qualityLabel=self.qualityPanel.qualityLabel;self.qualityScroll=self.qualityPanel.qualityScroll;self.qualityButtons=self.qualityPanel.qualityButtons;
    self.episodeTitle=[UILabel new];self.episodeTitle.translatesAutoresizingMaskIntoConstraints=NO;self.episodeTitle.font=[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];self.episodeTitle.adjustsFontForContentSizeCategory=YES;self.episodeTitle.textColor=HostText();self.episodeTitle.numberOfLines=2;self.episodeTitle.accessibilityHint=@"双击画面左侧或右侧可前后跳转 10 秒；按住画面可临时使用 3 倍速";[self.controlPanel addSubview:self.episodeTitle];
    self.playbackWave=[MediaPlaybackWaveView attachToTitle:self.episodeTitle];
    self.status=[UILabel new];self.status.translatesAutoresizingMaskIntoConstraints=NO;self.status.textColor=HostSecondaryText();self.status.font=[UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];self.status.numberOfLines=3;self.status.adjustsFontForContentSizeCategory=YES;[self.controlPanel addSubview:self.status];
    self.spinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];self.spinner.translatesAutoresizingMaskIntoConstraints=NO;[self.controlPanel addSubview:self.spinner];
    self.episodeButton=[UIButton buttonWithType:UIButtonTypeSystem];self.episodeButton.translatesAutoresizingMaskIntoConstraints=NO;[self.episodeButton setTitle:@"选择分集" forState:UIControlStateNormal];HostStylePillButton(self.episodeButton,YES);MediaPlaybackApplyScaledPillFont(self.episodeButton);[self.episodeButton addTarget:self action:@selector(openEpisodeSelection) forControlEvents:UIControlEventTouchUpInside];
    self.nextEpisodeButton=[UIButton buttonWithType:UIButtonTypeSystem];self.nextEpisodeButton.translatesAutoresizingMaskIntoConstraints=NO;[self.nextEpisodeButton setTitle:@"下一集 ⏭" forState:UIControlStateNormal];HostStylePillButton(self.nextEpisodeButton,NO);MediaPlaybackApplyScaledPillFont(self.nextEpisodeButton);self.nextEpisodeButton.accessibilityIdentifier=@"media-playback-next-episode";self.nextEpisodeButton.accessibilityLabel=@"播放下一集";[self.nextEpisodeButton addTarget:self action:@selector(playNextEpisodeManually) forControlEvents:UIControlEventTouchUpInside];self.nextEpisodeButton.hidden=YES;
    self.playbackSpeedButton=[UIButton buttonWithType:UIButtonTypeSystem];self.playbackSpeedButton.translatesAutoresizingMaskIntoConstraints=NO;HostStylePillButton(self.playbackSpeedButton,NO);MediaPlaybackApplyScaledPillFont(self.playbackSpeedButton);self.playbackSpeedButton.accessibilityIdentifier=@"media-playback-speed";self.playbackSpeedButton.accessibilityLabel=@"播放速度";self.playbackSpeedButton.showsMenuAsPrimaryAction=YES;double initialRate=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"] doubleValue]:1.0;NSString *initialRateLabel=fabs(initialRate*10-round(initialRate*10))<0.001?[NSString stringWithFormat:@"%.1f×",initialRate]:[NSString stringWithFormat:@"%.2f×",initialRate];[self.playbackSpeedButton setTitle:initialRateLabel forState:UIControlStateNormal];self.playbackSpeedButton.accessibilityValue=[NSString stringWithFormat:@"当前速度 %@",initialRateLabel];self.playbackSpeedButton.menu=[self.settingsCoordinator playbackRateMenu];
    self.playbackActionRow=[UIStackView new];self.playbackActionRow.translatesAutoresizingMaskIntoConstraints=NO;self.playbackActionRow.axis=UILayoutConstraintAxisHorizontal;self.playbackActionRow.alignment=UIStackViewAlignmentFill;self.playbackActionRow.spacing=8;[self.controlPanel addSubview:self.playbackActionRow];
    self.skipButton=[UIButton buttonWithType:UIButtonTypeSystem];self.skipButton.translatesAutoresizingMaskIntoConstraints=NO;self.skipButton.titleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];self.skipButton.titleLabel.adjustsFontForContentSizeCategory=YES;HostStylePillButton(self.skipButton,YES);MediaPlaybackApplyScaledPillFont(self.skipButton);[self.skipButton addTarget:self action:@selector(performSkipAction) forControlEvents:UIControlEventTouchUpInside];self.skipButton.hidden=YES;
    self.inlineRetryButton=[UIButton buttonWithType:UIButtonTypeSystem];self.inlineRetryButton.translatesAutoresizingMaskIntoConstraints=NO;HostStylePillButton(self.inlineRetryButton,YES);MediaPlaybackApplyScaledPillFont(self.inlineRetryButton);[self.inlineRetryButton setTitle:@"重试" forState:UIControlStateNormal];[self.inlineRetryButton addTarget:self action:@selector(retryCurrentEpisode) forControlEvents:UIControlEventTouchUpInside];self.inlineRetryButton.hidden=YES;self.inlineRetryButton.accessibilityLabel=@"重试当前影片";self.inlineRetryButton.accessibilityHint=@"重新加载当前影片的播放线路";
    self.inlineWebButton=[UIButton buttonWithType:UIButtonTypeSystem];self.inlineWebButton.translatesAutoresizingMaskIntoConstraints=NO;HostStylePillButton(self.inlineWebButton,NO);MediaPlaybackApplyScaledPillFont(self.inlineWebButton);[self.inlineWebButton setTitle:@"网页尝试" forState:UIControlStateNormal];[self.inlineWebButton addTarget:self action:@selector(openWebPlaybackFallback) forControlEvents:UIControlEventTouchUpInside];self.inlineWebButton.hidden=YES;self.inlineWebButton.accessibilityLabel=@"尝试网页播放";self.inlineWebButton.accessibilityHint=@"在不支持原生播放时改用网页播放";
    self.inlineOptionsButton=[UIButton buttonWithType:UIButtonTypeSystem];self.inlineOptionsButton.translatesAutoresizingMaskIntoConstraints=NO;UIImageSymbolConfiguration *optSymCfg=[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];UIImage *optIcon=[[UIImage systemImageNamed:@"slider.horizontal.3" withConfiguration:optSymCfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];if(optIcon)[self.inlineOptionsButton setImage:optIcon forState:UIControlStateNormal];[self.inlineOptionsButton setTitle:@"更多" forState:UIControlStateNormal];HostStylePillButton(self.inlineOptionsButton,NO);MediaPlaybackApplyScaledPillFont(self.inlineOptionsButton);self.inlineOptionsButton.tintColor=HostAccent();self.inlineOptionsButton.imageEdgeInsets=UIEdgeInsetsMake(0,-3,0,3);self.inlineOptionsButton.titleEdgeInsets=UIEdgeInsetsMake(0,3,0,-3);self.inlineOptionsButton.accessibilityLabel=@"播放设置";self.inlineOptionsButton.menu=self.playbackOptionsItem.menu;self.inlineOptionsButton.showsMenuAsPrimaryAction=YES;[self.playbackSpeedButton.widthAnchor constraintGreaterThanOrEqualToConstant:78].active=YES;[self.playbackSpeedButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.playbackActionRow addArrangedSubview:self.skipButton];if(self.embeddedMode){[self.playbackActionRow addArrangedSubview:self.inlineRetryButton];[self.playbackActionRow addArrangedSubview:self.inlineWebButton];[self.playbackActionRow addArrangedSubview:self.nextEpisodeButton];[self.playbackActionRow addArrangedSubview:self.inlineOptionsButton];}else{[self.playbackActionRow addArrangedSubview:self.episodeButton];[self.playbackActionRow addArrangedSubview:self.nextEpisodeButton];}[self.playbackActionRow addArrangedSubview:self.playbackSpeedButton];

    self.videoAspectRatio=16.0/9.0;self.videoAspectConstraint=[self.videoView.heightAnchor constraintEqualToAnchor:self.videoView.widthAnchor multiplier:0.5625];
    self.videoAspectConstraint.priority=UILayoutPriorityRequired;NSLayoutConstraint *videoAspect=self.videoAspectConstraint;
    self.portraitTallViewportHeightConstraint=[self.videoView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor multiplier:0.50];self.portraitTallViewportHeightConstraint.priority=UILayoutPriorityDefaultHigh;
    self.landscapeTallViewportHeightConstraint=[self.videoView.heightAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.heightAnchor multiplier:0.86];self.landscapeTallViewportHeightConstraint.priority=UILayoutPriorityDefaultHigh;
    self.portraitConstraints=@[
        [self.routePanel.topAnchor constraintEqualToAnchor:self.controlPanel.topAnchor constant:10],
        [self.routePanel.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:12],
        [self.routePanel.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-12],
        [self.routePanel.heightAnchor constraintEqualToConstant:44],
        [self.qualityGroup.topAnchor constraintEqualToAnchor:self.routePanel.bottomAnchor constant:4],
        [self.qualityGroup.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:16],
        [self.qualityGroup.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-16],
        [self.videoView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.videoView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.videoView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        videoAspect,
        [self.videoView.heightAnchor constraintLessThanOrEqualToAnchor:self.view.heightAnchor multiplier:0.56],
        [panelViewport.topAnchor constraintEqualToAnchor:self.videoView.bottomAnchor constant:12],
        [panelViewport.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [panelViewport.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [panelViewport.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [self.episodeTitle.topAnchor constraintEqualToAnchor:self.qualityGroup.bottomAnchor constant:8],
        [self.episodeTitle.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:16],
        [self.episodeTitle.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-40],
        [self.status.topAnchor constraintEqualToAnchor:self.episodeTitle.bottomAnchor constant:6],
        [self.status.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:16],
        [self.status.trailingAnchor constraintEqualToAnchor:self.spinner.leadingAnchor constant:-8],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.status.centerYAnchor],
        [self.spinner.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-16],
        [self.playbackActionRow.topAnchor constraintEqualToAnchor:self.status.bottomAnchor constant:12],
        [self.playbackActionRow.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:16],
        [self.playbackActionRow.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-16],
        [self.playbackActionRow.bottomAnchor constraintEqualToAnchor:self.controlPanel.bottomAnchor constant:-14],
        [self.episodeButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [self.skipButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]
    ];
    NSLayoutConstraint *landscapeWidth=[self.videoView.widthAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.widthAnchor multiplier:0.68];
    NSLayoutConstraint *landscapePanelWidth=[panelViewport.widthAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.widthAnchor multiplier:0.34];
    self.landscapeConstraints=@[
        [self.videoView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:8],
        [self.videoView.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
        landscapeWidth,
        videoAspect,
        [self.videoView.heightAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.heightAnchor multiplier:0.94],
        [panelViewport.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.videoView.trailingAnchor constant:8],
        [panelViewport.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [panelViewport.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
        landscapePanelWidth,
        [panelViewport.heightAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.heightAnchor multiplier:0.94],
        [self.routePanel.topAnchor constraintEqualToAnchor:self.controlPanel.topAnchor constant:10],
        [self.routePanel.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:10],
        [self.routePanel.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-10],
        [self.routePanel.heightAnchor constraintEqualToConstant:44],
        [self.qualityGroup.topAnchor constraintEqualToAnchor:self.routePanel.bottomAnchor constant:4],
        [self.qualityGroup.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:14],
        [self.qualityGroup.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-14],
        [self.episodeTitle.topAnchor constraintEqualToAnchor:self.qualityGroup.bottomAnchor constant:8],
        [self.episodeTitle.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:14],
        [self.episodeTitle.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-38],
        [self.status.topAnchor constraintEqualToAnchor:self.episodeTitle.bottomAnchor constant:6],
        [self.status.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:14],
        [self.status.trailingAnchor constraintEqualToAnchor:self.spinner.leadingAnchor constant:-8],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.status.centerYAnchor],
        [self.spinner.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-12],
        [self.playbackActionRow.topAnchor constraintEqualToAnchor:self.status.bottomAnchor constant:10],
        [self.playbackActionRow.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:12],
        [self.playbackActionRow.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-12],
        [self.playbackActionRow.bottomAnchor constraintEqualToAnchor:self.controlPanel.bottomAnchor constant:-12],
        [self.episodeButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [self.skipButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]
    ];
    if(self.embeddedMode){
        self.view.backgroundColor=UIColor.clearColor;self.videoView.layer.cornerRadius=14;self.episodeTitle.hidden=NO;self.episodeTitle.numberOfLines=1;self.episodeTitle.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];self.routePanel.hidden=YES;self.episodeButton.hidden=YES;self.controlPanel.layer.cornerRadius=15;
        // Keep the controls compact when the video surface is pinned above
        // the scrolling detail content, especially when no alternate stream exists.
        [self.status setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
        [self.status setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
        self.embeddedSurfaceConstraints=@[
            [self.videoView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [self.videoView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [self.videoView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],videoAspect,
            [self.controlPanel.topAnchor constraintEqualToAnchor:self.videoView.bottomAnchor constant:8],
            [self.controlPanel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [self.controlPanel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
            [self.controlPanel.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
        ];
        self.embeddedControlConstraints=@[
            [self.qualityGroup.topAnchor constraintEqualToAnchor:self.controlPanel.topAnchor constant:11],
            [self.qualityGroup.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:14],
            [self.qualityGroup.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-14],
            [self.episodeTitle.topAnchor constraintEqualToAnchor:self.qualityGroup.bottomAnchor constant:4],
            [self.episodeTitle.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:14],
            [self.episodeTitle.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-38],
            [self.status.topAnchor constraintEqualToAnchor:self.episodeTitle.bottomAnchor constant:4],
            [self.status.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:14],
            [self.status.trailingAnchor constraintEqualToAnchor:self.spinner.leadingAnchor constant:-6],
            [self.spinner.centerYAnchor constraintEqualToAnchor:self.status.centerYAnchor],
            [self.spinner.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-14],
            [self.playbackActionRow.topAnchor constraintEqualToAnchor:self.status.bottomAnchor constant:8],
            [self.playbackActionRow.leadingAnchor constraintEqualToAnchor:self.controlPanel.leadingAnchor constant:12],
            [self.playbackActionRow.trailingAnchor constraintEqualToAnchor:self.controlPanel.trailingAnchor constant:-12],
            [self.playbackActionRow.bottomAnchor constraintEqualToAnchor:self.controlPanel.bottomAnchor constant:-10],
            [self.playbackActionRow.heightAnchor constraintGreaterThanOrEqualToConstant:44],
            [self.inlineOptionsButton.widthAnchor constraintGreaterThanOrEqualToConstant:54],
            [self.inlineOptionsButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
            [self.inlineRetryButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
            [self.inlineWebButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]
        ];
        self.embeddedConstraints=[self.embeddedSurfaceConstraints arrayByAddingObjectsFromArray:self.embeddedControlConstraints];
        [NSLayoutConstraint activateConstraints:self.embeddedConstraints];
    }else [self updatePlaybackLayoutForSize:self.view.bounds.size];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleEnginePictureInPictureDidStart:) name:HostEnginePictureInPictureDidStartNotification object:nil];[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleEnginePictureInPictureDidStop:) name:HostEnginePictureInPictureDidStopNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillEnterForeground:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [self buildLines];[self buildQualityButtons];[self updateEpisodeTitle];self.pendingEpisodeResult=self.result;self.pendingEpisodeGeneration=self.generation;
}
- (void)viewDidLayoutSubviews {[super viewDidLayoutSubviews];[self updatePlaybackLayoutForSize:self.view.bounds.size];if([self.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class])[(MediaPlaybackMPVAdapter *)self.cicadaAdapter syncRenderSurfaceGeometry];self.videoTopScrim.frame=CGRectZero;self.videoTopScrim.hidden=YES;if(!self.observingVideoLayer)[self observePlayerLayerIfAvailable];}
- (void)installFloatingInlineSurfaceInHost:(UIView *)videoHost controlsStack:(UIStackView *)controlsStack {
    if(!self.embeddedMode||self.floatingInlineSurfaceInstalled||!videoHost||!controlsStack||!self.isViewLoaded)return;
    self.floatingInlineSurfaceInstalled=YES;
    [NSLayoutConstraint deactivateConstraints:self.embeddedSurfaceConstraints?:@[]];
    self.videoAspectConstraint.active=NO;self.embeddedTallVideoAspectConstraint.active=NO;
    self.view.translatesAutoresizingMaskIntoConstraints=NO;[self.view removeFromSuperview];[videoHost addSubview:self.view];
    [NSLayoutConstraint activateConstraints:@[[self.view.leadingAnchor constraintEqualToAnchor:videoHost.leadingAnchor],[self.view.trailingAnchor constraintEqualToAnchor:videoHost.trailingAnchor],[self.view.topAnchor constraintEqualToAnchor:videoHost.topAnchor],[self.view.bottomAnchor constraintEqualToAnchor:videoHost.bottomAnchor],[self.videoView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],[self.videoView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],[self.videoView.topAnchor constraintEqualToAnchor:self.view.topAnchor],[self.videoView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]]];
    [self.controlPanel removeFromSuperview];[controlsStack insertArrangedSubview:self.controlPanel atIndex:0];
    self.inlineNowPlayingLabel.text=self.episodeTitle.text;self.inlineNowPlayingPill.accessibilityLabel=self.episodeTitle.accessibilityLabel?:self.episodeTitle.text;self.inlineNowPlayingPill.hidden=NO;self.inlineNowPlayingPill.alpha=0.0;
}
- (CGFloat)preferredInlineVideoHeightForWidth:(CGFloat)width maximumHeight:(CGFloat)maximumHeight {
    if(!isfinite(width)||width<=0)return 0;
    CGFloat ratio=isfinite(self.videoAspectRatio)&&self.videoAspectRatio>0.1?self.videoAspectRatio:16.0/9.0;
    CGFloat height=width/ratio;
    CGFloat comfortableHeight=width/(16.0/9.0);
    height=MAX(comfortableHeight,height);
    if(isfinite(maximumHeight)&&maximumHeight>0)height=MIN(height,maximumHeight);
    return MAX(160,height);
}
- (void)showGestureFeedback:(NSString *)text {
    NSString *prefix=@"";
    if([text containsString:@"亮度"])prefix=@"☀︎ ";
    else if([text containsString:@"音量"])prefix=@"🔊 ";
    else if([text containsString:@"倍速"]||[text containsString:@"原速"])prefix=@"⚡ ";
    else if([text containsString:@"快进"]||[text containsString:@"+10"])prefix=@"⏩ ";
    else if([text containsString:@"后退"]||[text containsString:@"−10"])prefix=@"⏪ ";
    self.gestureFeedbackLabel.text=[NSString stringWithFormat:@"   %@%@   ",prefix,text?:@""];if(!self.embeddedMode)self.screenLockButton.alpha=1.0;
    self.gestureFeedbackLabel.layer.borderWidth=0.5;
    self.gestureFeedbackLabel.layer.borderColor=[UIColor colorWithWhite:1 alpha:0.22].CGColor;
    // A new gesture can arrive while the previous feedback is fading out.
    if(!self.gestureFeedbackLabel.hidden && self.gestureFeedbackLabel.alpha==0){
        [self.gestureFeedbackLabel.layer removeAnimationForKey:@"opacity"];self.gestureFeedbackLabel.alpha=1;
    }
    if(self.gestureFeedbackLabel.hidden){
        self.gestureFeedbackLabel.alpha=0;self.gestureFeedbackLabel.transform=CGAffineTransformMakeScale(0.92,0.92);
        self.gestureFeedbackLabel.hidden=NO;
        if(UIAccessibilityIsReduceMotionEnabled()){self.gestureFeedbackLabel.alpha=1.0;self.gestureFeedbackLabel.transform=CGAffineTransformIdentity;}
        else{[UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState animations:^{self.gestureFeedbackLabel.alpha=1.0;self.gestureFeedbackLabel.transform=CGAffineTransformIdentity;} completion:nil];}
    }
    NSUInteger generation=++self.gestureFeedbackGeneration;__weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory)?1500:850)*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        MediaPlaybackViewController *owner=weakSelf;if(!owner||owner.gestureFeedbackGeneration!=generation)return;
        [UIView animateWithDuration:0.20 animations:^{owner.gestureFeedbackLabel.alpha=0;if(owner.videoFrameReady&&!owner.gestureLockActive)owner.screenLockButton.alpha=0.0;} completion:^(BOOL finished){if(finished&&owner.gestureFeedbackGeneration==generation){owner.gestureFeedbackLabel.hidden=YES;owner.gestureFeedbackLabel.alpha=1.0;}}];
    });
}
- (void)toggleGestureLock {
    self.gestureLockActive=!self.gestureLockActive;
    if(!self.gestureLockActive)[self.controlsOverlay show];
    [self.screenLockButton setImage:[UIImage systemImageNamed:self.gestureLockActive?@"lock.fill":@"lock.open"] forState:UIControlStateNormal];
    HostStyleVideoOverlayGlassContainerWithTint(self.screenLockButton,18.0,self.gestureLockActive?[HostAccent() colorWithAlphaComponent:0.55]:[UIColor colorWithWhite:0.08 alpha:0.42]);
    self.screenLockButton.accessibilityValue=self.gestureLockActive?@"已锁定":@"未锁定";self.screenLockButton.accessibilityHint=self.gestureLockActive?@"点按解锁画面手势":@"点按锁定画面手势";self.screenLockButton.accessibilityTraits=UIAccessibilityTraitButton|(self.gestureLockActive?UIAccessibilityTraitSelected:0);
    self.controlPanel.userInteractionEnabled=!self.gestureLockActive;
    self.controlPanel.alpha=self.gestureLockActive?0.35:1.0;
    self.controlPanel.accessibilityElementsHidden=self.gestureLockActive;
    [self refreshCicadaControls];
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,self.screenLockButton);
    if(!UIAccessibilityIsReduceMotionEnabled()){[UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.65 initialSpringVelocity:0.5 options:UIViewAnimationOptionBeginFromCurrentState animations:^{self.screenLockButton.transform=CGAffineTransformMakeScale(1.15,1.15);} completion:^(BOOL finished){[UIView animateWithDuration:0.18 animations:^{self.screenLockButton.transform=CGAffineTransformIdentity;}];}];}
    [self showGestureFeedback:self.gestureLockActive?@"画面手势已锁定":@"画面手势已解锁"];
}
- (void)handlePlaybackDoubleTap:(UITapGestureRecognizer *)recognizer {
    if(self.gestureLockActive){[self showGestureFeedback:@"画面已锁定 · 点按左侧锁图标解锁"];return;}
    if(recognizer.state!=UIGestureRecognizerStateRecognized||(!self.cicadaAdapter&&(!self.player.currentItem||!self.observedItem||self.player.currentItem!=self.observedItem)))return;
    CGPoint point=[recognizer locationInView:self.videoView];CGFloat width=CGRectGetWidth(self.videoView.bounds);if(width<=0||point.y>CGRectGetHeight(self.videoView.bounds)*0.84||(point.x>width*0.32&&point.x<width*0.68))return;
    NSTimeInterval current=[self activeEngineCurrentPosition],duration=[self activeEngineDuration];if(!isfinite(current)||current<0)return;
    NSTimeInterval delta=point.x<width*0.5?-10.0:10.0;NSTimeInterval target=MAX(0,current+delta);if(isfinite(duration)&&duration>0)target=MIN(target,duration);
    [self seekActiveEngineToTime:target completion:nil];[self updateSkipButtonForCurrentPosition];[self showGestureFeedback:[NSString stringWithFormat:@"%@ · %@",delta<0?@"−10 秒":@"+10 秒",[self formatMediaTime:target]]];
    [RuntimeDiagnostics.shared recordEvent:@"playback_gesture_seek" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"delta_seconds":@(delta),@"target_seconds_bucket":@((NSInteger)(target/30)*30)}];
}
- (void)handlePlaybackLongPress:(UILongPressGestureRecognizer *)recognizer {
    if(self.gestureLockActive)return;
    if(recognizer.state==UIGestureRecognizerStateBegan){BOOL playing=[self isCicadaEngineActive]?self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying:self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying;if((!self.cicadaAdapter&&!self.player.currentItem)||!playing||self.gestureRateActive)return;self.gesturePreviousRate=self.cicadaAdapter?(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0):(self.player.rate>0?self.player.rate:1.0f);self.gestureRateActive=YES;if(self.cicadaAdapter)[self.cicadaAdapter setRate:3.0f];else self.player.rate=3.0f;[self showGestureFeedback:@"按住 3× 倍速播放"];[RuntimeDiagnostics.shared recordEvent:@"playback_gesture_rate_started" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex)}];return;}
    if((recognizer.state==UIGestureRecognizerStateEnded||recognizer.state==UIGestureRecognizerStateCancelled||recognizer.state==UIGestureRecognizerStateFailed)&&self.gestureRateActive){float previous=self.gesturePreviousRate;self.gestureRateActive=NO;if(self.cicadaAdapter)[self.cicadaAdapter setRate:previous];else if(self.player.currentItem){MediaPlaybackSetDefaultRate(self.player,previous);if(self.player.rate>0)self.player.rate=previous;}[self showGestureFeedback:@"已恢复原速"];[RuntimeDiagnostics.shared recordEvent:@"playback_gesture_rate_ended" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex)}];}
}
- (UISlider *)volumeSliderInView:(UIView *)view {
    if([view isKindOfClass:UISlider.class])return (UISlider *)view;
    for(UIView *child in view.subviews){UISlider *slider=[self volumeSliderInView:child];if(slider)return slider;}
    return nil;
}
- (void)prepareVolumeSlider {
    if(self.volumeSlider)return;
    if(!self.volumeView){self.volumeView=[[MPVolumeView alloc] initWithFrame:CGRectMake(-160,-80,120,40)];self.volumeView.showsRouteButton=NO;self.volumeView.showsVolumeSlider=YES;self.volumeView.alpha=0.01;self.volumeView.accessibilityElementsHidden=YES;[self.view addSubview:self.volumeView];}
    [self.volumeView sizeToFit];[self.volumeView layoutIfNeeded];self.volumeSlider=[self volumeSliderInView:self.volumeView];
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UIView *control=touch.view;
    while(control&&control!=self.videoView){if([control isKindOfClass:UIControl.class]||control==self.cicadaControlsBuilder.view)return NO;control=control.superview;}
    if(gestureRecognizer!=self.playbackPanGesture)return YES;
    UIView *candidate=touch.view;BOOL belongsToVideo=NO;
    while(candidate){if(candidate==self.gestureSurface){belongsToVideo=YES;break;}if([candidate isKindOfClass:UIControl.class])return NO;candidate=candidate.superview;}
    if(!belongsToVideo)return NO;
    CGPoint point=[touch locationInView:self.gestureSurface];return point.y<CGRectGetHeight(self.gestureSurface.bounds)*0.84;
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if(gestureRecognizer!=self.playbackPanGesture)return YES;
    CGPoint velocity=[(UIPanGestureRecognizer *)gestureRecognizer velocityInView:self.gestureSurface];
    if(self.embeddedMode)return fabs(velocity.x)>fabs(velocity.y)*1.25;
    return YES;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if(gestureRecognizer==self.playbackPanGesture)return otherGestureRecognizer==self.playbackDoubleTapGesture||otherGestureRecognizer==self.playbackLongPressGesture;
    if(otherGestureRecognizer==self.playbackPanGesture)return gestureRecognizer==self.playbackDoubleTapGesture||gestureRecognizer==self.playbackLongPressGesture;
    return NO;
}
- (void)handlePlaybackPan:(UIPanGestureRecognizer *)recognizer {
    if(!self.gestureSurface||self.gestureRateActive||self.gestureLockActive)return;
    CGPoint translation=[recognizer translationInView:self.gestureSurface];CGSize size=self.gestureSurface.bounds.size;
    if(recognizer.state==UIGestureRecognizerStateBegan){
        self.panMode=MediaPlaybackPanModeNone;self.panStartPoint=[recognizer locationInView:self.gestureSurface];self.panStartValue=0;
        NSTimeInterval current=[self activeEngineCurrentPosition];self.panStartTime=isfinite(current)&&current>=0?current:0;self.panTargetTime=self.panStartTime;return;
    }
    if(recognizer.state==UIGestureRecognizerStateChanged){
        if(self.panMode==MediaPlaybackPanModeNone&&hypot(translation.x,translation.y)>=10){
            if(fabs(translation.x)>=fabs(translation.y)){
                NSTimeInterval duration=[self activeEngineDuration];
                if((!self.cicadaAdapter&&!self.player.currentItem)||!isfinite(duration)||duration<=0){self.panMode=MediaPlaybackPanModeUnsupported;[self showGestureFeedback:@"直播内容不支持拖动进度"];return;}
                self.panMode=MediaPlaybackPanModeSeek;
            }else if(self.embeddedMode){self.panMode=MediaPlaybackPanModeUnsupported;return;}
            else if(self.panStartPoint.x<size.width*0.5){self.panMode=MediaPlaybackPanModeBrightness;self.panStartValue=UIScreen.mainScreen.brightness;}
            else{self.panMode=MediaPlaybackPanModeVolume;[self prepareVolumeSlider];if(!self.volumeSlider){self.panMode=MediaPlaybackPanModeUnsupported;[self showGestureFeedback:@"音量手势暂不可用"];return;}self.panStartValue=self.volumeSlider.value;}
        }
        if(self.panMode==MediaPlaybackPanModeSeek){
            NSTimeInterval duration=[self activeEngineDuration],range=MIN(180.0,MAX(30.0,duration*0.25));self.panTargetTime=MIN(duration,MAX(0,self.panStartTime+translation.x/MAX(1,size.width)*range));
            NSTimeInterval delta=self.panTargetTime-self.panStartTime;[self showGestureFeedback:[NSString stringWithFormat:@"%@ %@ / %@ (%@%.0fs)",delta<0?@"后退至":@"快进至",[self formatMediaTime:self.panTargetTime],[self formatMediaTime:duration],delta>=0?@"+":@"",delta]];
        }else if(self.panMode==MediaPlaybackPanModeBrightness){
            CGFloat value=MIN(1.0,MAX(0.0,self.panStartValue-translation.y/MAX(1,size.height)*0.8));UIScreen.mainScreen.brightness=value;[self showGestureFeedback:[NSString stringWithFormat:@"亮度 %.0f%%",value*100.0]];
        }else if(self.panMode==MediaPlaybackPanModeVolume&&self.volumeSlider){
            CGFloat value=MIN(self.volumeSlider.maximumValue,MAX(self.volumeSlider.minimumValue,self.panStartValue-translation.y/MAX(1,size.height)*0.8));self.volumeSlider.value=value;[self.volumeSlider sendActionsForControlEvents:UIControlEventValueChanged];[self showGestureFeedback:[NSString stringWithFormat:@"音量 %.0f%%",value*100.0]];
        }
        return;
    }
    if(recognizer.state==UIGestureRecognizerStateEnded){
        if(self.panMode==MediaPlaybackPanModeSeek&&fabs(self.panTargetTime-self.panStartTime)>=0.75){
            NSTimeInterval delta=self.panTargetTime-self.panStartTime;[self seekActiveEngineToTime:self.panTargetTime completion:nil];[self updateSkipButtonForCurrentPosition];
            [RuntimeDiagnostics.shared recordEvent:@"playback_gesture_swipe_seek" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"delta_seconds":@(delta),@"target_seconds_bucket":@((NSInteger)(self.panTargetTime/30)*30)}];
        }
        self.panMode=MediaPlaybackPanModeNone;return;
    }
    if(recognizer.state==UIGestureRecognizerStateCancelled||recognizer.state==UIGestureRecognizerStateFailed)self.panMode=MediaPlaybackPanModeNone;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];self.pendingScreenExit=NO;self.pictureInPictureExitPending=NO;[HostPictureInPictureCoordinator releaseActivePiPOwner:self];[self resumeAfterVisibilityChange];[self installInlineStatsHUDIfNeeded];[self becomeFirstResponder];
    if(!self.idleTimerOverrideActive){self.previousIdleTimerDisabled=UIApplication.sharedApplication.idleTimerDisabled;self.idleTimerOverrideActive=YES;}
    BOOL keepAwake=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaKeepScreenAwake"]?[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaKeepScreenAwake"]:YES;UIApplication.sharedApplication.idleTimerDisabled=keepAwake;
    if(self.awaitingWebPlaybackReturn){[self.spinner stopAnimating];self.status.text=@"网页播放已关闭 · 可尝试原生播放，或重新选择线路和分集";self.status.accessibilityLabel=self.status.text;[self setRetryAvailable:YES];[self recordPlaybackAttemptOutcome:@"webview_returned" failureKind:nil httpStatus:0 terminal:YES];}
}
- (void)resumeAfterVisibilityChange {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self resumeAfterVisibilityChange];});return;}
    if(!self.isViewLoaded)return;
    NSDictionary *pending=self.pendingEpisodeResult;NSUInteger pendingGeneration=self.pendingEpisodeGeneration;self.pendingEpisodeResult=nil;self.pendingEpisodeGeneration=0;
    BOOL pendingGenerationMatches=pending&&pendingGeneration==self.generation;
    if(pending||self.playbackSuspendedForVisibility)[RuntimeDiagnostics.shared recordEvent:@"inline_playback_visibility_resume_checked" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"has_pending_episode":@(pending!=nil),@"pending_generation_matches":@(pendingGenerationMatches),@"playback_wants_playback":@(self.playbackWantsPlayback),@"suspended_for_visibility":@(self.playbackSuspendedForVisibility),@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex)}];
    if(pendingGenerationMatches){self.playbackSuspendedForVisibility=NO;[self playResult:pending];return;}
    if(self.awaitingWebPlaybackReturn||!self.playbackSuspendedForVisibility)return;
    if([PlaybackCoordinator shared].currentSession!=(id<PlaybackSession>)self||self.playbackFailureRecorded)return;
    self.playbackSuspendedForVisibility=NO;
    if(self.player&&!self.cicadaAdapter&&self.playerController.player!=self.player)self.playerController.player=self.player;
    if(self.cicadaAdapter){if(self.pendingPlaybackSeekTime){[self applyPendingPlaybackSeekForCicada];return;}if(self.resumePromptPending){[self offerResumeForCicada];return;}}
    if(self.playbackWantsPlayback&&!self.resolving&&(self.player.currentItem||self.cicadaAdapter))[self playActiveEngine];
}
- (void)viewWillDisappear:(BOOL)animated {
    [self persistPlaybackProgress];
    self.pendingScreenExit=self.isMovingFromParentViewController||self.isBeingDismissed||self.navigationController.isBeingDismissed||self.parentViewController.isMovingFromParentViewController||self.parentViewController.isBeingDismissed;
    // 仅真正离页时恢复 idleTimer；被网页播放模态页覆盖时恢复会让屏幕在播放中熄灭。
    if(self.pendingScreenExit&&self.idleTimerOverrideActive){UIApplication.sharedApplication.idleTimerDisabled=self.previousIdleTimerDisabled;self.idleTimerOverrideActive=NO;}
    [super viewWillDisappear:animated];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if(!self.pendingScreenExit)return;
    // 画中画进行中时页面离场不应杀掉播放：先挂起清理并由协调器强持有，等 PiP 停止或新宿主接管时再执行。
    if(self.pictureInPictureActive||[HostPictureInPictureCoordinator isPictureInPictureActiveForOwner:self playerController:self.playerController engine:self.cicadaAdapter]){self.pictureInPictureExitPending=YES;__weak typeof(self) w=self;[HostPictureInPictureCoordinator retainActivePiPOwner:self teardownPrevious:^{MediaPlaybackViewController *o=w;if(!o)return;o.pictureInPictureExitPending=NO;[o teardownAfterScreenExit];[o teardownCicadaAdapter];}];return;}
    [self teardownAfterScreenExit];[self teardownCicadaAdapter];
}
- (void)teardownAfterScreenExit {
    [HostPictureInPictureCoordinator releaseActivePiPOwner:self];[[PlaybackCoordinator shared] releaseSession:(id<PlaybackSession>)self];
    [self restoreVideoFromCicadaFullscreen];self.pendingScreenExit=NO;[self endBackgroundAutoAdvanceTaskIfNeeded];[self teardownHiddenStreamSniffer];[self teardownEnhancements];
    [self.controlsOverlay invalidate];[self.settingsCoordinator invalidateSleepTimer];
    self.generation++;[self.client cancel];[self.hedgedClient cancel];self.hedgedClient=nil;self.resolving=NO;
    self.awaitingWebPlaybackReturn=NO;self.pendingEpisodeResult=nil;self.pendingEpisodeGeneration=0;
    [HostPictureInPictureCoordinator stopAuxiliaryPictureInPictureForOwner:self];[HostPictureInPictureCoordinator clearPendingPiPAfterSwitchForOwner:self];[self.spinner stopAnimating];[self clearCurrentPlayerItem];
    [self.prefetchedAsset cancelLoading];self.prefetchedAsset=nil;self.prefetchedAssetHeaders=nil;
    if(self.observingPlayer){MediaPlaybackGuardedTeardown(@"timeControlStatus",self.player,self,@"timeControlStatus",CCTVPlayerTimeControlContext,nil);self.observingPlayer=NO;} self.player=nil;for(MediaKeyRequest *request in self.keyRequests.allValues)[request cancel];[self.keyRequests removeAllObjects];self.prefetchClient=nil;self.prefetchedEpisodeResult=nil;self.hedgedEpisodeResult=nil;self.prefetchedEpisodeIdentity=@"";self.prefetchRequestedIdentity=@"";self.prefetchedAssetIdentity=nil;self.prefetchedAssetAt=0;self.prefetchedAt=0;self.hedgedAt=0;
    [RuntimeDiagnostics.shared recordEvent:@"playback_screen_requests_cancelled" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"request_generation":@(self.generation),@"player_generation":@(self.playerGeneration)}];
    if(self.playbackAttemptID.length){[RuntimeDiagnostics.shared recordEvent:@"playback_screen_closed" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID,@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"correlation_id":self.diagnosticTraceID?:@""}];[self recordPlaybackAttemptOutcome:@"screen_closed" failureKind:nil httpStatus:0 terminal:YES];}
}
- (void)playerViewControllerDidStartPictureInPicture:(AVPlayerViewController *)playerViewController {self.pictureInPictureActive=YES;[HostPictureInPictureCoordinator setPlayerControllerPiPActive:YES forOwner:self];[self.settingsCoordinator refreshMenus];}
- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)c {self.pictureInPictureActive=YES;[HostPictureInPictureCoordinator setPlayerControllerPiPActive:YES forOwner:self];[self.settingsCoordinator refreshMenus];}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)c {__strong typeof(self) keepAlive=self;self.pictureInPictureActive=NO;[HostPictureInPictureCoordinator setPlayerControllerPiPActive:NO forOwner:self];[self.settingsCoordinator refreshMenus];if(self.pictureInPictureExitPending){self.pictureInPictureExitPending=NO;[self teardownAfterScreenExit];[self teardownCicadaAdapter];}[HostPictureInPictureCoordinator releaseActivePiPOwner:keepAlive];}
- (BOOL)isPictureInPictureActive {return self.pictureInPictureActive||[HostPictureInPictureCoordinator isPictureInPictureActiveForOwner:self playerController:self.playerController engine:self.cicadaAdapter];}
- (void)handleEnginePictureInPictureDidStart:(NSNotification *)notification {if(notification.object&&notification.object!=self.cicadaAdapter)return;self.pictureInPictureActive=YES;[self.settingsCoordinator refreshMenus];[self refreshCicadaControls];}
- (void)handleEnginePictureInPictureDidStop:(NSNotification *)notification {if(notification.object&&notification.object!=self.cicadaAdapter)return;__strong typeof(self) keepAlive=self;self.pictureInPictureActive=NO;[self.settingsCoordinator refreshMenus];[self refreshCicadaControls];if(self.pictureInPictureExitPending){self.pictureInPictureExitPending=NO;[self teardownAfterScreenExit];[self teardownCicadaAdapter];}else{[self handleMPVPictureInPictureFailureNotification:notification];}[HostPictureInPictureCoordinator releaseActivePiPOwner:keepAlive];}
- (void)playerViewControllerDidStopPictureInPicture:(AVPlayerViewController *)playerViewController {__strong typeof(self) keepAlive=self;self.pictureInPictureActive=NO;[HostPictureInPictureCoordinator setPlayerControllerPiPActive:NO forOwner:self];[self.settingsCoordinator refreshMenus];if(self.pictureInPictureExitPending){self.pictureInPictureExitPending=NO;[self teardownAfterScreenExit];[self teardownCicadaAdapter];}[HostPictureInPictureCoordinator releaseActivePiPOwner:keepAlive];}
- (void)playerViewController:(AVPlayerViewController *)playerViewController restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))completionHandler {
    UIViewController *navTarget=self.embeddedMode?self.parentViewController:self;
    if(navTarget&&self.navigationController&&[self.navigationController.viewControllers containsObject:navTarget]){[self.navigationController popToViewController:navTarget animated:YES];if(completionHandler)completionHandler(YES);return;}
    if(completionHandler)completionHandler(NO);
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if(!self.embeddedMode){
        UINavigationBar *bar=self.navigationController.navigationBar;
        if(bar){
            NSDictionary *titleAttributes=@{NSForegroundColorAttributeName:HostText(),NSFontAttributeName:[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold]};
            UINavigationBarAppearance *scrolled=[UINavigationBarAppearance new];[scrolled configureWithDefaultBackground];scrolled.backgroundEffect=nil;scrolled.backgroundColor=UIAccessibilityIsReduceTransparencyEnabled()?HostCard():UIColor.clearColor;scrolled.titleTextAttributes=titleAttributes;scrolled.largeTitleTextAttributes=titleAttributes;scrolled.shadowColor=UIColor.clearColor;
            UINavigationBarAppearance *edge=[UINavigationBarAppearance new];[edge configureWithTransparentBackground];edge.titleTextAttributes=titleAttributes;edge.largeTitleTextAttributes=titleAttributes;edge.backgroundColor=UIColor.clearColor;edge.shadowColor=UIColor.clearColor;
            self.navigationItem.standardAppearance=scrolled;self.navigationItem.scrollEdgeAppearance=edge;self.navigationItem.compactAppearance=scrolled;if(@available(iOS 15.0,*))self.navigationItem.compactScrollEdgeAppearance=edge;self.navigationItem.largeTitleDisplayMode=UINavigationItemLargeTitleDisplayModeNever;bar.translucent=YES;bar.tintColor=HostAccent();
        }
    }
    [self setNeedsUpdateOfSupportedInterfaceOrientations];
}
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {[super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];[coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context){[self updatePlaybackLayoutForSize:size];} completion:nil];}
- (void)updatePlaybackLayoutForSize:(CGSize)size {
    if(size.width<=0||size.height<=0)return;
    if(self.floatingInlineSurfaceInstalled)return;
    BOOL tallVideo=self.videoAspectRatio>0.0&&self.videoAspectRatio<0.95;
    if(self.embeddedMode){
        BOOL aspectChanged=tallVideo&&fabs(self.videoAspectRatio-self.embeddedVideoAspectRatio)>0.05;
        if(self.playbackLayoutInitialized&&self.tallVideoViewportLayout==tallVideo&&!aspectChanged)return;
        self.playbackLayoutInitialized=YES;self.tallVideoViewportLayout=tallVideo;self.embeddedVideoAspectRatio=self.videoAspectRatio;
        self.videoAspectConstraint.active=NO;self.embeddedTallVideoAspectConstraint.active=NO;
        if(tallVideo){CGFloat multiplier=MIN(1.25,1.0/MAX(0.5,self.videoAspectRatio));self.embeddedTallVideoAspectConstraint=[self.videoView.heightAnchor constraintEqualToAnchor:self.videoView.widthAnchor multiplier:multiplier];self.embeddedTallVideoAspectConstraint.priority=UILayoutPriorityRequired;self.embeddedTallVideoAspectConstraint.active=YES;}
        else self.videoAspectConstraint.active=YES;
        [self.view setNeedsLayout];return;
    }
    BOOL landscape=size.width>size.height;
    // 横屏控制栏高度紧张：大字体下标题/状态多行会顶出安全区，横屏时收窄行数，竖屏恢复。
    self.episodeTitle.numberOfLines=landscape?1:2;self.status.numberOfLines=landscape?2:3;
    if(self.playbackLayoutInitialized&&self.landscapeLayout==landscape&&self.tallVideoViewportLayout==tallVideo)return;
    self.playbackLayoutInitialized=YES;self.landscapeLayout=landscape;self.videoView.layer.cornerRadius=landscape?10:0;self.throughputPortraitTopConstraint.active=!landscape;self.throughputViewportTopConstraint.active=landscape;self.gestureFeedbackPortraitTopConstraint.active=!landscape;self.gestureFeedbackViewportTopConstraint.active=landscape;
    [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];[NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
    [NSLayoutConstraint deactivateConstraints:@[self.videoAspectConstraint,self.portraitTallViewportHeightConstraint,self.landscapeTallViewportHeightConstraint]];
    [NSLayoutConstraint activateConstraints:landscape?self.landscapeConstraints:self.portraitConstraints];
    if(tallVideo){self.videoAspectConstraint.active=NO;[NSLayoutConstraint activateConstraints:@[landscape?self.landscapeTallViewportHeightConstraint:self.portraitTallViewportHeightConstraint]];}
    else [NSLayoutConstraint activateConstraints:@[self.videoAspectConstraint]];
    self.tallVideoViewportLayout=tallVideo;
    [self.view setNeedsLayout];
}
- (void)playInlineResult:(NSDictionary *)result context:(NSDictionary *)context {
    if(!NSThread.isMainThread){NSDictionary *resultCopy=[result copy],*contextCopy=[context copy];dispatch_async(dispatch_get_main_queue(),^{[self playInlineResult:resultCopy context:contextCopy];});return;}
    self.playbackWantsPlayback=YES;self.playbackSuspendedForVisibility=NO;
    if(self.isViewLoaded){[self persistPlaybackProgress];self.generation++;[self.client cancel];self.prefetchGeneration++;[self.prefetchClient cancel];self.prefetchInFlight=NO;self.prefetchedEpisodeResult=nil;self.prefetchedLineIndex=-1;self.prefetchedEpisodeIndex=-1;self.resolving=NO;self.pendingEpisodeResult=nil;self.pendingEpisodeGeneration=0;[self.spinner stopAnimating];}
    NSString *previousSourceID=[self.context[@"source"][@"id"] description]?:@"",*nextSourceID=[context[@"source"][@"id"] description]?:@"";self.context=[context copy]?:@{};self.lineIndex=[self.context[@"lineIndex"] integerValue];self.episodeIndex=[self.context[@"episodeIndex"] integerValue];self.pendingEpisodeResult=nil;self.pendingEpisodeGeneration=0;[self resetAutomaticFallbackLines];
    if(!self.isViewLoaded){self.result=[result copy];self.pendingEpisodeResult=self.result;self.pendingEpisodeGeneration=self.generation;return;}
    if(!self.client||![previousSourceID isEqual:nextSourceID]){[self.client cancel];self.client=MediaPlaybackClientForSource(self.context[@"source"]?:@{});self.prefetchGeneration++;[self.prefetchClient cancel];self.prefetchClient=nil;}self.basePlaybackHeaders=nil;self.selectedAlternateIndex=-1;self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=nil;self.pendingPlaybackResumeEntry=nil;self.pendingQualityRestorePlaybackState=NO;self.resumePromptPending=NO;self.resumePromptShown=NO;self.stallRecoveryAttempts=0;self.attemptedRoutes=0;[self buildLines];if(self.lineIndex<0||self.lineIndex>=self.lines.count)self.lineIndex=0;if(self.episodeIndex<0||self.episodeIndex>=self.episodes.count)self.episodeIndex=0;[self updateEpisodeTitle];[HostPictureInPictureCoordinator clearPendingPiPAfterSwitchForOwner:self];self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];
    [self playResult:result];
}
- (void)dealloc {
    // teardownAfterScreenExit 释放会话；防止 dealloc 前未经过离场清理
    // （画中画延迟销毁、导航栈重建、内嵌子控制器未触发 viewDidDisappear 等）
    // 时锁屏 Now Playing 信息与全局播放所有权残留。此时 coordinator 的弱引用
    // 尚未在 super -dealloc 阶段被运行时置空，仍能匹配并清空 nowPlayingInfo。
    [[PlaybackCoordinator shared] releaseSession:(id<PlaybackSession>)self];
    [self teardownEnhancements];
    [self endBackgroundAutoAdvanceTaskIfNeeded];
    [self teardownHiddenStreamSniffer];
    [self.controlsOverlay invalidate];
    [self.settingsCoordinator invalidateSleepTimer];
    self.generation++;
    self.playerGeneration++;
    for(MediaKeyRequest *request in self.keyRequests.allValues)[request cancel];[self.keyRequests removeAllObjects];
    [self persistPlaybackProgress];
    if(self.progressTimeObserver&&self.player){MediaPlaybackGuardedTeardown(@"timeObserver",self.player,nil,nil,NULL,self.progressTimeObserver);self.progressTimeObserver=nil;}
    if(self.idleTimerOverrideActive){BOOL previousIdleTimerDisabled=self.previousIdleTimerDisabled;if(NSThread.isMainThread)UIApplication.sharedApplication.idleTimerDisabled=previousIdleTimerDisabled;else dispatch_async(dispatch_get_main_queue(),^{UIApplication.sharedApplication.idleTimerDisabled=previousIdleTimerDisabled;});}
    if(self.observingPlayer){MediaPlaybackGuardedTeardown(@"timeControlStatus",self.player,self,@"timeControlStatus",CCTVPlayerTimeControlContext,nil);}
    [self.streamSniffTask cancel];self.streamSniffTask=nil;
    [self stopObservingCurrentPlayback];
    [NSNotificationCenter.defaultCenter removeObserver:self];[self.client cancel];[self.hedgedClient cancel];self.hedgedClient=nil;self.prefetchGeneration++;[self.prefetchClient cancel];[self.prefetchedAsset cancelLoading];[self.player pause];[self teardownCicadaAdapterUpdatingUI:NO];NSURL *su=objc_getAssociatedObject(self,@"cctv.scopedURL");if(su){[su stopAccessingSecurityScopedResource];objc_setAssociatedObject(self,@"cctv.scopedURL",nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);}
}
- (void)updateEstimatedThroughput {
    if(!self.throughputLabel||self.embeddedMode||self.throughputLabel.hidden)return;
    if(self.cicadaAdapter){double bytesPerSecond=self.cicadaAdapterDownloadBPS/8.0;NSString *speed=isfinite(bytesPerSecond)&&bytesPerSecond>0?(bytesPerSecond>=1024.0*1024.0?[NSString stringWithFormat:@"%.1f MB/s",bytesPerSecond/1024.0/1024.0]:[NSString stringWithFormat:@"%.0f KB/s",bytesPerSecond/1024.0]):@"等待网络";NSString *text=self.playbackFailureRecorded?@"测速暂停":speed;self.throughputLabel.text=[NSString stringWithFormat:@"  %@  ",text];self.throughputLabel.accessibilityLabel=text;return;}
    AVPlayerItemAccessLogEvent *event=self.player.currentItem.accessLog.events.lastObject;
    double bitsPerSecond=event.observedBitrate;
    NSString *text= self.playbackFailureRecorded ? @"测速暂停" : (isfinite(bitsPerSecond)&&bitsPerSecond>0 ? (bitsPerSecond/8.0>=1024.0*1024.0 ? [NSString stringWithFormat:@"估算 %.1f MB/s",bitsPerSecond/8.0/1024.0/1024.0] : [NSString stringWithFormat:@"估算 %.0f KB/s",bitsPerSecond/8.0/1024.0]) : (self.player.timeControlStatus==AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate?@"等待网络":@"测速中"));
    self.throughputLabel.text=[NSString stringWithFormat:@"  %@  ",text];self.throughputLabel.accessibilityLabel=text;
}
- (void)stopObservingCurrentPlayback {
    [self.avFirstFrameTimer invalidate];self.avFirstFrameTimer=nil;
    // 每秒回调的 time observer 在此统一移除（dealloc / clearCurrentPlayerItem /
    // viewDidDisappear 离场清理均经此路径）；新 item 由
    // installProgressObserverIfNeeded 重装。dealloc 另有显式移除，幂等。
    if(self.progressTimeObserver&&self.player){MediaPlaybackGuardedTeardown(@"timeObserver",self.player,nil,nil,NULL,self.progressTimeObserver);self.progressTimeObserver=nil;}
    if(self.playbackAttemptID.length&&!self.progressSummaryRecorded){
        self.progressSummaryRecorded=YES;
        [RuntimeDiagnostics.shared recordEvent:@"playback_progress_summary" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID,@"correlation_id":self.diagnosticTraceID?:@"",@"first_frame_observed":@(self.videoFrameReady),@"observed_playing_seconds":@(_progressEvidence.observed),@"progress_samples":@(_progressEvidence.samples),@"stall_notifications":@(self.diagnosticStallCount)}];
    }
    AVPlayerItem *item=self.observedItem;
    if(self.observingPlayerControllerReady){MediaPlaybackGuardedTeardown(@"controllerReadyForDisplay",self.playerController,self,@"readyForDisplay",CCTVPlayerControllerReadyContext,nil);self.observingPlayerControllerReady=NO;}
    if(self.observingVideoLayer&&self.videoLayer){MediaPlaybackGuardedTeardown(@"layerReadyForDisplay",self.videoLayer,self,@"readyForDisplay",CCTVPlayerLayerReadyContext,nil);self.observingVideoLayer=NO;}
    self.videoLayer=nil;
    if(item){MediaPlaybackGuardedTeardown(@"itemStatus",item,self,@"status",CCTVPlayerItemStatusContext,nil);[NSNotificationCenter.defaultCenter removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:item];[NSNotificationCenter.defaultCenter removeObserver:self name:AVPlayerItemPlaybackStalledNotification object:item];[NSNotificationCenter.defaultCenter removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:item];self.observedItem=nil;}
}
- (void)installProgressObserverIfNeeded {
    if(!self.player||self.progressTimeObserver)return;__weak typeof(self) weakSelf=self;__block CFTimeInterval lastFullTick=0;
    self.progressTimeObserver=[self.player addPeriodicTimeObserverForInterval:CMTimeMake(1,10) queue:dispatch_get_main_queue() usingBlock:^(CMTime time){
        MediaPlaybackViewController *owner=weakSelf;if(!owner||!owner.observedItem||owner.observedItem!=owner.player.currentItem)return;
        NSTimeInterval position=CMTimeGetSeconds(time);if(!isfinite(position)||position<0)return;
        [owner.subtitleOverlay updateForPlaybackTime:position];
        CFTimeInterval now=CACurrentMediaTime();if(now-lastFullTick<0.95)return;lastFullTick=now;
        [owner updateEstimatedThroughput];if(owner.videoFrameReady&&owner.player.timeControlStatus==AVPlayerTimeControlStatusPlaying)[owner.playbackWave pulse];
        HostPlaybackProgressSample(&owner->_progressEvidence,now,position,owner.player.rate,owner.videoFrameReady&&owner.player.timeControlStatus==AVPlayerTimeControlStatusPlaying&&!owner.pendingPlaybackSeekTime);
        NSUInteger milestone=owner->_progressEvidence.observed>=30?30:(owner->_progressEvidence.observed>=5?5:0);
        if(milestone>owner.progressMilestone){owner.progressMilestone=milestone;[RuntimeDiagnostics.shared recordEvent:@"playback_progress_confirmed" category:@"playback" fields:@{@"playback_attempt_id":owner.playbackAttemptID?:@"",@"correlation_id":owner.diagnosticTraceID?:@"",@"observed_playing_seconds":@(owner->_progressEvidence.observed),@"progress_samples":@(owner->_progressEvidence.samples),@"milestone_seconds":@(milestone)}];}
        if(position<owner.lastPersistedPosition)owner.lastPersistedPosition=position;if(position-owner.lastPersistedPosition>=10.0){[owner persistPlaybackProgress];owner.lastPersistedPosition=position;}
        if(owner.videoFrameReady&&owner->_progressEvidence.observed>=2)[owner updateForwardBufferForItem:owner.observedItem];
        if(owner.videoFrameReady&&owner->_progressEvidence.observed>=2)[owner prefetchNextEpisodeIfNeeded];
        [owner updateSkipButtonForCurrentPosition];
    }];
}
- (BOOL)isRestoringPlaybackPosition {
    id target=self.restoringPlaybackTarget;
    return target && (target==self.observedItem || target==self.cicadaAdapter);
}
- (void)persistPlaybackProgress {
    if([self isRestoringPlaybackPosition])return;
    if(!self.context)return;
    if(!self.videoFrameReady&&!self.confirmedAudioOnly)return; // M11：无首帧/纯音频证据，不建历史
    if(self.resumePromptPending||self.pendingPlaybackSeekTime)return; // M11：续播确认前/seek 未完成，不覆盖旧进度
    NSTimeInterval position,duration;
    if(self.cicadaAdapter){position=self.cicadaAdapter.currentPosition;duration=self.cicadaAdapter.duration;}
    else{AVPlayerItem *item=self.observedItem;if(!item||item!=self.player.currentItem||item.status!=AVPlayerItemStatusReadyToPlay)return;position=CMTimeGetSeconds(self.player.currentTime);duration=[item.asset statusOfValueForKey:@"duration" error:NULL]==AVKeyValueStatusLoaded?CMTimeGetSeconds(item.duration):0;}
    if(!isfinite(position)||position<0)return;if(!isfinite(duration)||duration<0)duration=0;
    [MediaPlaybackStateStore recordContext:self.context lineIndex:self.lineIndex episodeIndex:self.episodeIndex position:position duration:duration completed:NO];
    self.lastPersistedPosition=position;[self reportRemotePlaybackProgress:position duration:duration paused:NO completed:NO];
}
- (void)activateBackgroundAudioSessionIfNeeded {
    [[HostAudioSessionCoordinator shared] activateMoviePlaybackSessionForOwner:@"vod" error:NULL];
}
- (void)beginBackgroundAutoAdvanceTaskIfNeeded {
    UIApplication *app=UIApplication.sharedApplication;
    if(self.backgroundAutoAdvanceTask!=UIBackgroundTaskInvalid){[app endBackgroundTask:self.backgroundAutoAdvanceTask];self.backgroundAutoAdvanceTask=UIBackgroundTaskInvalid;}
    __weak typeof(self) weakSelf=self;
    self.backgroundAutoAdvanceTask=[app beginBackgroundTaskWithName:@"cctv.media.autoAdvanceEpisode" expirationHandler:^{
        MediaPlaybackViewController *owner=weakSelf;if(!owner)return;
        [owner endBackgroundAutoAdvanceTaskIfNeeded];
    }];
}
- (void)endBackgroundAutoAdvanceTaskIfNeeded {
    if(self.backgroundAutoAdvanceTask==UIBackgroundTaskInvalid)return;
    UIBackgroundTaskIdentifier task=self.backgroundAutoAdvanceTask;
    self.backgroundAutoAdvanceTask=UIBackgroundTaskInvalid;
    [UIApplication.sharedApplication endBackgroundTask:task];
}
- (void)updateNowPlayingInfoCenter {
    if([PlaybackCoordinator.shared currentSession]!=(id<PlaybackSession>)self)return;
    NSString *seriesTitle=[self.context[@"detail"][@"name"] isKindOfClass:NSString.class]?self.context[@"detail"][@"name"]:([self.context[@"item"][@"name"] isKindOfClass:NSString.class]?self.context[@"item"][@"name"]:@"影视播放");
    NSString *episodeTitle=self.title.length?self.title:(self.episodeTitle.text?:seriesTitle);
    NSMutableDictionary *info=[[MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo mutableCopy]?:[NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle]=episodeTitle?:@"";
    info[MPMediaItemPropertyAlbumTitle]=seriesTitle?:@"";
    NSTimeInterval position=[self activeEngineCurrentPosition],duration=[self activeEngineDuration];
    if(isfinite(position)&&position>=0)info[MPNowPlayingInfoPropertyElapsedPlaybackTime]=@(position);
    if(isfinite(duration)&&duration>0)info[MPMediaItemPropertyPlaybackDuration]=@(duration);
    float rate=self.playbackWantsPlayback?(self.cicadaAdapter?self.cicadaAdapter.rate:(self.player?self.player.rate:1.0f)):0.0f;
    info[MPNowPlayingInfoPropertyPlaybackRate]=@(isfinite(rate)?rate:1.0f);
    [HostPictureInPictureCoordinator applyNowPlayingInfo:info artworkURL:[HostPictureInPictureCoordinator posterURLFromContext:self.context]];
}
- (void)applicationDidEnterBackground:(NSNotification *)notification {
    [self persistPlaybackProgress];
    BOOL pipActive=self.pictureInPictureActive||[HostPictureInPictureCoordinator isPictureInPictureActiveForOwner:self playerController:self.playerController engine:self.cicadaAdapter];
    BOOL mpvAutoPiP = (self.cicadaAdapter && [self.cicadaAdapter respondsToSelector:@selector(isPictureInPictureSupported)] && [self.cicadaAdapter isPictureInPictureSupported] && [HostPictureInPictureCoordinator autoPictureInPictureEnabled]);
    BOOL autoPiPEligible=(self.playbackWantsPlayback&&self.viewIfLoaded.window!=nil&&!self.awaitingWebPlaybackReturn&&((self.player&&!self.cicadaAdapter&&self.playerController.allowsPictureInPicturePlayback&&AVPictureInPictureController.isPictureInPictureSupported&&[HostPictureInPictureCoordinator autoPictureInPictureEnabled])||mpvAutoPiP));
    if(!pipActive&&!autoPiPEligible&&![HostPictureInPictureCoordinator allowBackgroundAudioEnabled]){self.playbackSuspendedForVisibility=YES;[self pauseActiveEngine];if(self.player)self.playerController.player=nil;[RuntimeDiagnostics.shared recordEvent:@"playback_paused_when_app_backgrounded" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@"",@"engine":self.cicadaAdapter?@"cicada":@"avplayer"}];return;}
    if(!autoPiPEligible){if(!pipActive&&self.player&&!self.cicadaAdapter)self.playerController.player=nil;}[self activateBackgroundAudioSessionIfNeeded];[self updateNowPlayingInfoCenter];
}
- (void)pauseForBackground {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self pauseForBackground];});return;}
    if(!self.embeddedMode||[self isPictureInPictureActive])return;
    self.playbackSuspendedForVisibility=YES;[self setRetryAvailable:YES];[self persistPlaybackProgress];[self pauseActiveEngine];
    [RuntimeDiagnostics.shared recordEvent:@"inline_playback_paused_when_hidden" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@"",@"reason":@"detail_page_hidden_or_app_background"}];
}
- (void)applicationWillEnterForeground:(NSNotification *)notification {
    if(!self.viewIfLoaded.window||self.pendingScreenExit||self.awaitingWebPlaybackReturn)return;
    if(self.player&&!self.cicadaAdapter&&self.playerController.player!=self.player)self.playerController.player=self.player;
    [HostPictureInPictureCoordinator syncAutoPictureInPictureForOwner:self playerController:self.playerController];
    [self observePlayerLayerIfAvailable];
    if(![notification.name isEqual:UIApplicationDidBecomeActiveNotification]||self.playbackFailureRecorded||!self.playbackSuspendedForVisibility)return;
    if([PlaybackCoordinator shared].currentSession!=(id<PlaybackSession>)self)return;
    [self setRetryAvailable:NO];
    [self resumeAfterVisibilityChange];
}
- (void)offerResumeForItem:(AVPlayerItem *)item {
    NSDictionary *entry=self.pendingPlaybackResumeEntry;if(!entry||self.resumePromptShown||item!=self.observedItem||item!=self.player.currentItem)return;
    NSTimeInterval position=[entry[@"position"] doubleValue];
    // 弹框时已有模态页或视图不在窗口内会丢提示、播放停在暂停态：直接从上次位置继续。
    if(self.presentedViewController||!self.view.window||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive){self.pendingPlaybackResumeEntry=nil;self.resumePromptPending=NO;self.pendingPlaybackSeekTime=@(MAX(0,position));[self applyPendingPlaybackSeekForItem:item];return;}
    self.resumePromptShown=YES;self.resumePromptPending=YES;[self.player pause];
    NSString *episode=entry[@"episodeName"]?:@"上次分集";NSUInteger generation=self.playerGeneration;__weak typeof(self) weakSelf=self;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"继续上次播放？" message:[NSString stringWithFormat:@"%@ · %@",episode,[self formatMediaTime:position]] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"从头播放" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||item!=owner.player.currentItem)return;owner.restoringPlaybackTarget=item;owner.resumePromptPending=NO;owner.pendingPlaybackResumeEntry=nil;owner.playbackSuspendedForVisibility=NO;owner.playbackWantsPlayback=YES;[owner.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished){dispatch_async(dispatch_get_main_queue(),^{if(generation==owner.playerGeneration&&item==owner.player.currentItem){owner.restoringPlaybackTarget=nil;if(!finished){[owner.spinner stopAnimating];owner.pendingQualityRestorePlaybackState=NO;owner.status.text=@"未能定位到请求进度 · 可重试或从头播放";[owner setRetryAvailable:YES];return;}[owner markAutoSkipFlagsForCurrentPosition];MediaPlaybackSetDefaultRate(owner.player,(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0));if(owner.playbackWantsPlayback&&!owner.playbackSuspendedForVisibility&&[PlaybackCoordinator shared].currentSession==(id<PlaybackSession>)owner)[owner playActiveEngine];[RuntimeDiagnostics.shared recordEvent:@"media_resume_declined" category:@"playback" fields:@{@"correlation_id":owner.diagnosticTraceID?:@"",@"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex)}];}});}];}]];
    [alert addAction:[UIAlertAction actionWithTitle:@"继续观看" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action){MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||item!=owner.player.currentItem)return;owner.restoringPlaybackTarget=item;owner.resumePromptPending=NO;owner.pendingPlaybackResumeEntry=nil;owner.playbackSuspendedForVisibility=NO;owner.playbackWantsPlayback=YES;CMTime target=CMTimeMakeWithSeconds(MAX(0,position),600);[owner.player seekToTime:target toleranceBefore:MediaPlaybackHistoryTolerance() toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished){dispatch_async(dispatch_get_main_queue(),^{if(generation==owner.playerGeneration&&item==owner.player.currentItem){owner.restoringPlaybackTarget=nil;if(!finished){[owner.spinner stopAnimating];owner.pendingQualityRestorePlaybackState=NO;owner.status.text=@"未能定位到请求进度 · 可重试或从头播放";[owner setRetryAvailable:YES];return;}[owner markAutoSkipFlagsForCurrentPosition];MediaPlaybackSetDefaultRate(owner.player,(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0));if(owner.playbackWantsPlayback&&!owner.playbackSuspendedForVisibility&&[PlaybackCoordinator shared].currentSession==(id<PlaybackSession>)owner)[owner playActiveEngine];[owner.status setText:@"已从上次进度继续播放"];[RuntimeDiagnostics.shared recordEvent:@"media_resume_accepted" category:@"playback" fields:@{@"correlation_id":owner.diagnosticTraceID?:@"",@"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex)}];}});}];}]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)applyPendingPlaybackSeekForItem:(AVPlayerItem *)item {
    NSNumber *pending=self.pendingPlaybackSeekTime;if(!pending||item!=self.observedItem||item!=self.player.currentItem)return;
    self.pendingPlaybackSeekTime=nil;NSTimeInterval position=MAX(0,pending.doubleValue);NSUInteger generation=self.playerGeneration;__weak typeof(self) weakSelf=self;
    self.restoringPlaybackTarget=item;
    [self.player seekToTime:CMTimeMakeWithSeconds(position,600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished){dispatch_async(dispatch_get_main_queue(),^{MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||item!=owner.player.currentItem)return;owner.restoringPlaybackTarget=nil;if(!finished){[owner.spinner stopAnimating];owner.pendingQualityRestorePlaybackState=NO;owner.status.text=@"未能定位到请求进度 · 可重试或从头播放";[owner setRetryAvailable:YES];return;}[owner markAutoSkipFlagsForCurrentPosition];MediaPlaybackSetDefaultRate(owner.player,(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0));BOOL shouldResume=(!owner.pendingQualityRestorePlaybackState||owner.pendingQualityWasPlaying)&&owner.playbackWantsPlayback;owner.pendingQualityRestorePlaybackState=NO;if(shouldResume){if(!owner.playbackSuspendedForVisibility)[owner playActiveEngine];}else[owner.player pause];[owner updateSkipButtonForCurrentPosition];});}];
}
- (void)resumeActiveEngineIfWantedForGeneration:(NSUInteger)generation {
    if(generation!=self.playerGeneration||!self.cicadaAdapter||!self.playbackWantsPlayback||self.playbackSuspendedForVisibility)return;
    if([PlaybackCoordinator shared].currentSession!=(id<PlaybackSession>)self)return;
    [self playActiveEngine];
}
- (void)offerResumeForCicada {
    NSDictionary *entry=self.pendingPlaybackResumeEntry;if(!entry||self.resumePromptShown||!self.cicadaAdapter)return;
    NSTimeInterval position=[entry[@"position"] doubleValue];
    // 弹框时已有模态页或视图不在窗口内会丢提示、播放停在暂停态：直接从上次位置继续。
    if(self.presentedViewController||!self.view.window||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive){self.pendingPlaybackResumeEntry=nil;self.resumePromptPending=NO;self.pendingPlaybackSeekTime=@(MAX(0,position));[self applyPendingPlaybackSeekForCicada];return;}
    self.resumePromptShown=YES;self.resumePromptPending=YES;[self pauseActiveEngine];
    NSString *episode=entry[@"episodeName"]?:@"上次分集";NSUInteger generation=self.playerGeneration;__weak typeof(self) weakSelf=self;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"继续上次播放？" message:[NSString stringWithFormat:@"%@ · %@",episode,[self formatMediaTime:position]] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"从头播放" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||!owner.cicadaAdapter)return;owner.restoringPlaybackTarget=owner.cicadaAdapter;owner.resumePromptPending=NO;owner.pendingPlaybackResumeEntry=nil;owner.playbackSuspendedForVisibility=NO;owner.playbackWantsPlayback=YES;[owner seekActiveEngineToTime:0 completion:^(BOOL finished){dispatch_async(dispatch_get_main_queue(),^{if(generation==owner.playerGeneration&&owner.cicadaAdapter){owner.restoringPlaybackTarget=nil;if(!finished){[owner.spinner stopAnimating];owner.pendingQualityRestorePlaybackState=NO;owner.playbackWantsPlayback=NO;owner.status.text=@"未能定位到请求进度 · 可重试或从头播放";[owner setRetryAvailable:YES];return;}[owner markAutoSkipFlagsForCurrentPosition];[owner setActiveEngineRate:(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0)];[owner resumeActiveEngineIfWantedForGeneration:generation];[RuntimeDiagnostics.shared recordEvent:@"media_resume_declined" category:@"playback" fields:@{@"correlation_id":owner.diagnosticTraceID?:@"",@"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex)}];}});}];}]];
    [alert addAction:[UIAlertAction actionWithTitle:@"继续观看" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action){MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||!owner.cicadaAdapter)return;owner.restoringPlaybackTarget=owner.cicadaAdapter;owner.resumePromptPending=NO;owner.pendingPlaybackResumeEntry=nil;owner.playbackSuspendedForVisibility=NO;owner.playbackWantsPlayback=YES;[owner seekActiveEngineToTime:MAX(0,position) completion:^(BOOL finished){dispatch_async(dispatch_get_main_queue(),^{if(generation==owner.playerGeneration&&owner.cicadaAdapter){owner.restoringPlaybackTarget=nil;if(!finished){[owner.spinner stopAnimating];owner.pendingQualityRestorePlaybackState=NO;owner.playbackWantsPlayback=NO;owner.status.text=@"未能定位到请求进度 · 可重试或从头播放";[owner setRetryAvailable:YES];return;}[owner markAutoSkipFlagsForCurrentPosition];[owner setActiveEngineRate:(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0)];[owner resumeActiveEngineIfWantedForGeneration:generation];[owner.status setText:@"已从上次进度继续播放"];[RuntimeDiagnostics.shared recordEvent:@"media_resume_accepted" category:@"playback" fields:@{@"correlation_id":owner.diagnosticTraceID?:@"",@"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex)}];}});}];}]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)applyPendingPlaybackSeekForCicada {
    NSNumber *pending=self.pendingPlaybackSeekTime;if(!pending||!self.cicadaAdapter)return;
    self.pendingPlaybackSeekTime=nil;NSTimeInterval position=MAX(0,pending.doubleValue);NSUInteger generation=self.playerGeneration;__weak typeof(self) weakSelf=self;
    self.restoringPlaybackTarget=self.cicadaAdapter;
    [self seekActiveEngineToTime:position completion:^(BOOL finished){dispatch_async(dispatch_get_main_queue(),^{MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||!owner.cicadaAdapter)return;owner.restoringPlaybackTarget=nil;if(!finished){[owner.spinner stopAnimating];owner.pendingQualityRestorePlaybackState=NO;owner.status.text=@"未能定位到请求进度 · 可重试或从头播放";[owner setRetryAvailable:YES];return;}[owner markAutoSkipFlagsForCurrentPosition];[owner setActiveEngineRate:(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0)];BOOL shouldResume=(!owner.pendingQualityRestorePlaybackState||owner.pendingQualityWasPlaying)&&owner.playbackWantsPlayback;owner.pendingQualityRestorePlaybackState=NO;if(shouldResume)[owner playActiveEngine];else[owner pauseActiveEngine];[owner updateSkipButtonForCurrentPosition];});}];
}
- (AVPlayerLayer *)playerLayerInLayerTree:(CALayer *)root {
    if([root isKindOfClass:AVPlayerLayer.class]&&((AVPlayerLayer *)root).player==self.player)return (AVPlayerLayer *)root;
    for(CALayer *child in root.sublayers){AVPlayerLayer *found=[self playerLayerInLayerTree:child];if(found)return found;}
    return nil;
}
- (void)observePlayerLayerIfAvailable {
    if(self.playerController&&!self.observingPlayerControllerReady){self.observingPlayerControllerReady=YES;[self.playerController addObserver:self forKeyPath:@"readyForDisplay" options:NSKeyValueObservingOptionInitial|NSKeyValueObservingOptionNew context:CCTVPlayerControllerReadyContext];}
    AVPlayerLayer *layer=self.playerController.isViewLoaded?[self playerLayerInLayerTree:self.playerController.view.layer]:nil;
    if(layer&&layer!=self.videoLayer){
        if(self.observingVideoLayer){MediaPlaybackGuardedTeardown(@"layerReadyForDisplay",self.videoLayer,self,@"readyForDisplay",CCTVPlayerLayerReadyContext,nil);}
        self.videoLayer=layer;self.observingVideoLayer=YES;
        [layer addObserver:self forKeyPath:@"readyForDisplay" options:NSKeyValueObservingOptionInitial|NSKeyValueObservingOptionNew context:CCTVPlayerLayerReadyContext];
    }
    if(layer.readyForDisplay)[self markFirstVideoFrameReadyForItem:self.observedItem];
}
- (void)inspectVideoTracksForItem:(AVPlayerItem *)item generation:(NSUInteger)generation {
    if(!item||item!=self.observedItem||generation!=self.playerGeneration||self.videoTrackInspectionStarted)return;
    self.videoTrackInspectionStarted=YES;
    AVAsset *asset=item.asset;__weak typeof(self) weakSelf=self;
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks",@"availableMediaCharacteristicsWithMediaSelectionOptions",@"duration"] completionHandler:^{
        NSError *loadError=nil;AVKeyValueStatus loadStatus=[asset statusOfValueForKey:@"tracks" error:&loadError];
        NSArray<AVAssetTrack *> *tracks=loadStatus==AVKeyValueStatusLoaded?[asset tracksWithMediaType:AVMediaTypeVideo]:@[];
        BOOL hasAudio=loadStatus==AVKeyValueStatusLoaded&&[asset tracksWithMediaType:AVMediaTypeAudio].count>0;
        AVAssetTrack *videoTrack=tracks.firstObject;CGSize naturalSize=videoTrack?videoTrack.naturalSize:CGSizeZero;CGAffineTransform preferredTransform=videoTrack?videoTrack.preferredTransform:CGAffineTransformIdentity;NSMutableOrderedSet<NSString *> *codecs=[NSMutableOrderedSet orderedSet];
        if(videoTrack){for(id description in videoTrack.formatDescriptions){CMFormatDescriptionRef format=(__bridge CMFormatDescriptionRef)description;if(CMFormatDescriptionGetMediaType(format)!=kCMMediaType_Video)continue;FourCharCode code=CMFormatDescriptionGetMediaSubType(format);char name[5]={(char)((code>>24)&0xff),(char)((code>>16)&0xff),(char)((code>>8)&0xff),(char)(code&0xff),0};BOOL printable=YES;for(int i=0;i<4;i++)if(name[i]<32||name[i]>126)printable=NO;if(printable)[codecs addObject:[NSString stringWithUTF8String:name]];}}
        dispatch_async(dispatch_get_main_queue(),^{
            MediaPlaybackViewController *owner=weakSelf;if(!owner||generation!=owner.playerGeneration||item!=owner.observedItem||item!=owner.player.currentItem)return;
            owner.playbackOptionsItem.menu=[owner.settingsCoordinator playbackOptionsMenu];
            CGSize presentation=item.presentationSize;CGFloat displayAspect=0;if(presentation.width>0&&presentation.height>0)displayAspect=presentation.width/presentation.height;else if(videoTrack){CGRect transformed=CGRectStandardize(CGRectApplyAffineTransform(CGRectMake(0,0,fabs(naturalSize.width),fabs(naturalSize.height)),preferredTransform));if(transformed.size.width>0&&transformed.size.height>0)displayAspect=fabs(transformed.size.width)/fabs(transformed.size.height);}if(isfinite(displayAspect)&&displayAspect>0.1&&displayAspect<10.0){owner.videoAspectRatio=displayAspect;[owner updatePlaybackLayoutForSize:owner.view.bounds.size];if(owner.onVideoAspectRatioChanged)owner.onVideoAspectRatioChanged(displayAspect);}AVPlayerLayer *layer=owner.videoLayer;BOOL hasVideo=tracks.count>0||presentation.width>0||presentation.height>0||owner.videoFrameReady;owner.hasVideoTrack=hasVideo;owner.confirmedAudioOnly=loadStatus==AVKeyValueStatusLoaded&&!hasVideo&&hasAudio;
            NSMutableDictionary *fields=[@{@"playback_attempt_id":owner.playbackAttemptID?:@"",@"correlation_id":owner.diagnosticTraceID?:@"",@"track_load_status":loadStatus==AVKeyValueStatusLoaded?@"loaded":(loadStatus==AVKeyValueStatusFailed?@"failed":@"unavailable"),@"asset_video_track_count":@(tracks.count),@"video_track_state":hasVideo?@"present_video_track":(loadStatus==AVKeyValueStatusLoaded?@"no_video_track":@"unknown"),@"video_presentation_width":@(MAX(0,(NSInteger)llround(presentation.width))),@"video_presentation_height":@(MAX(0,(NSInteger)llround(presentation.height))),@"video_layer_ready_for_display":@(layer.readyForDisplay),@"video_layer_width":@(MAX(0,(NSInteger)llround(layer.bounds.size.width))),@"video_layer_height":@(MAX(0,(NSInteger)llround(layer.bounds.size.height)))} mutableCopy];
            if(videoTrack){fields[@"video_natural_width"]=@(MAX(0,(NSInteger)llround(fabs(naturalSize.width))));fields[@"video_natural_height"]=@(MAX(0,(NSInteger)llround(fabs(naturalSize.height))));}
            if(codecs.count)fields[@"video_codec_fourcc"]=codecs.array;
            if(loadError){fields[@"track_load_error_domain"]=loadError.domain?:@"";fields[@"track_load_error_code"]=@(loadError.code);}
            [fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(owner.result))];MediaPlaybackAddAccessLogFields(fields,item);[RuntimeDiagnostics.shared recordEvent:@"playback_video_track_inspected" category:@"playback" fields:fields];
            if(owner.videoFrameReady)return;
            if(loadStatus==AVKeyValueStatusLoaded&&!hasVideo&&!hasAudio){
                owner.status.text=@"此线路没有可用视频轨 · 正在尝试其他线路";owner.status.accessibilityLabel=owner.status.text;[owner.spinner startAnimating];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                    MediaPlaybackViewController *current=weakSelf;
                    if(!current||generation!=current.playerGeneration||item!=current.observedItem||item!=current.player.currentItem||current.videoFrameReady)return;
                    [current recordPlaybackAttemptOutcome:@"no_video_track" failureKind:@"no_video_track" httpStatus:0 terminal:NO];
                    if([current tryNextLineForAutomaticFallback:@"no_video_track"])return;
                    current.status.text=@"此资源没有可用视频轨道 · 其他线路已试完";current.status.accessibilityLabel=current.status.text;[current.spinner stopAnimating];[current setRetryAvailable:YES];
                });
            }
            else if(owner.confirmedAudioOnly){owner.status.text=owner.player.timeControlStatus==AVPlayerTimeControlStatusPlaying?@"AVPlayer 正在播放音频":@"音频轨道已确认";[owner.spinner stopAnimating];}
            else if(hasVideo){owner.status.text=@"视频轨道已确认 · 等待画面首帧";if(owner.player.timeControlStatus!=AVPlayerTimeControlStatusPaused)[owner.spinner startAnimating];}
            else owner.status.text=@"已收到媒体 · 正在检测视频轨道";
            owner.status.accessibilityLabel=owner.status.text;
        });
    }];
}
- (NSTimeInterval)bufferedAheadForItem:(AVPlayerItem *)item {
    if(!item)return 0;double position=CMTimeGetSeconds(item.currentTime);if(!isfinite(position))return 0;
    double end=position;
    for(NSValue *value in item.loadedTimeRanges){CMTimeRange range=value.CMTimeRangeValue;double start=CMTimeGetSeconds(range.start),stop=CMTimeGetSeconds(CMTimeRangeGetEnd(range));if(isfinite(start)&&isfinite(stop)&&start<=position+0.1&&stop>position)end=MAX(end,stop);}
    return MAX(0,end-position);
}
- (BOOL)playbackBufferConstrained {return self.playbackMemoryConstrained||NSProcessInfo.processInfo.lowPowerModeEnabled||HostPlaybackNetworkMonitor.shared.isConstrained;}
- (void)updateForwardBufferForItem:(AVPlayerItem *)item {
    if(!item||item!=self.observedItem)return;
    BOOL fast=HostFastStreamStart();
    float currentRate=MediaPlaybackDefaultRate(self.player);
    NSTimeInterval steadyTarget=MediaPlaybackForwardBuffer(self.videoFrameReady,fast,currentRate,self.diagnosticStallCount,[self playbackBufferConstrained]);
    NSTimeInterval target=self->_progressEvidence.observed>=15.0?steadyTarget:MediaPlaybackSmoothForwardBuffer(self.videoFrameReady,fast,self->_progressEvidence.observed,currentRate,self.diagnosticStallCount,[self playbackBufferConstrained]);
    BOOL earlySmoothRamp=(target<=4.0&&self->_progressEvidence.observed>=2.0&&[self bufferedAheadForItem:item]>=1.5&&self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying);if(target>item.preferredForwardBufferDuration&&!earlySmoothRamp&&!MediaPlaybackCanGrowForwardBuffer(self->_progressEvidence.observed,[self bufferedAheadForItem:item],MediaPlaybackGrowthThreshold(item.preferredForwardBufferDuration,target),self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying))return;
    if(fabs(item.preferredForwardBufferDuration-target)>0.1){
        NSTimeInterval previous=item.preferredForwardBufferDuration;item.preferredForwardBufferDuration=target;
        [RuntimeDiagnostics.shared recordEvent:@"playback_buffer_target_changed" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@"",@"from_seconds":@(previous),@"to_seconds":@(target),@"observed_playing_seconds":@(self->_progressEvidence.observed),@"buffered_ahead_seconds":@([self bufferedAheadForItem:item])}];
    }
}
- (void)startAVPlayerFromReadyBufferIfNeeded:(AVPlayerItem *)item {
    if(self.playbackSuspendedForVisibility||!self.playbackWantsPlayback)return;
    float currentRate=MediaPlaybackDefaultRate(self.player);
    if([self isRestoringPlaybackPosition])return;
    if(self.startupBufferKickUsed||!item||item!=self.observedItem||self.player.timeControlStatus!=AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate||self.resumePromptPending||self.pendingPlaybackSeekTime||!self.videoFrameReady||[self bufferedAheadForItem:item]<MAX(1.5,1.5*currentRate))return;
    self.startupBufferKickUsed=YES;
    [self.player playImmediatelyAtRate:currentRate>0?currentRate:1.0f];
}
- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];self.playbackMemoryConstrained=YES;
    // A promoted resolution now belongs to the user's selection; cancelling
    // speculative work must not leave its foreground completion waiting forever.
    if(!self.promotedPrefetchCompletion){self.prefetchGeneration++;[self.prefetchClient cancel];self.prefetchInFlight=NO;}
    [self.prefetchedAsset cancelLoading];self.prefetchedAsset=nil;self.prefetchedAssetHeaders=nil;self.prefetchedEpisodeResult=nil;
    [self updateForwardBufferForItem:self.observedItem];
}
- (void)markFirstVideoFrameReadyForItem:(AVPlayerItem *)item {
    if(!item||item!=self.observedItem||item!=self.player.currentItem||self.videoFrameReady)return;
    self.videoFrameReady=YES;self.hasVideoTrack=YES;self.throughputLabel.hidden=YES;self.throughputLabel.alpha=0.0;self.inlineNowPlayingPill.alpha=0.0;if(!self.gestureLockActive)self.screenLockButton.alpha=0.0;[self.spinner stopAnimating];[self setRetryAvailable:NO];
    [self startAVPlayerFromReadyBufferIfNeeded:item];if([HostPictureInPictureCoordinator consumePendingPiPAfterSwitchForOwner:self])[self togglePictureInPicture];
    HostPlaybackProgressSample(&_progressEvidence,CACurrentMediaTime(),CMTimeGetSeconds(item.currentTime),self.player.rate,0);
    self.status.text=self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying?[self avPlayerPlayingStatusText]:(self.player.timeControlStatus==AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate?@"视频首帧已就绪 · 正在缓冲 · 等待 AVPlayer":@"视频首帧已就绪 · 等待播放");self.status.accessibilityLabel=self.status.text;
    NSMutableDictionary *fields=[@{@"player":@"AVPlayer", @"playback_attempt_id":self.playbackAttemptID?:@"", @"elapsed_ms":@(MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000))), @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];MediaPlaybackAddAccessLogFields(fields,item);[RuntimeDiagnostics.shared recordEvent:@"playback_first_frame_ready" category:@"playback" fields:fields];[self recordPlaybackAttemptOutcome:@"first_frame_ready" failureKind:nil httpStatus:0 terminal:NO];
    NSInteger firstFrameMs=MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000));
    [MediaAdaptationMonitor.shared recordPlaybackAdaptationWithSource:self.context[@"source"] provider:self.context[@"provider"] mediaName:self.context[@"detail"][@"name"]?:self.title episodeName:self.context[@"episodeName"] lineName:self.lineIndex>=0&&self.lineIndex<self.lines.count?self.lines[self.lineIndex][@"name"]:@"" streamURL:self.result[@"url"] originalURL:self.result[@"originalURL"] playerEngine:@"AVPlayer" routeKind:self.result[@"proxy"]?@"local-proxy":@"direct" containerFormat:self.result[@"format"]?:self.result[@"contentType"] videoCodec:[self.result[@"videoCodec"] isKindOfClass:NSString.class]?self.result[@"videoCodec"]:@"" headers:self.basePlaybackHeaders startupMs:firstFrameMs success:YES failureStage:@"" errorMessage:@""];
    if([self.context[@"source"] isKindOfClass:NSDictionary.class])[[ResourcePlayabilityStore shared] recordPlaybackFirstFrameForSource:self.context[@"source"] latencyMs:firstFrameMs];
}
- (void)recordPlaybackAttemptOutcome:(NSString *)outcome failureKind:(NSString *)failureKind httpStatus:(NSInteger)httpStatus terminal:(BOOL)terminal {
    if(!self.playbackAttemptID.length||!outcome.length)return;
    if(self.terminalPlaybackOutcomeRecorded)return;
    if(terminal)self.terminalPlaybackOutcomeRecorded=YES;
    NSURL *sourceURL=MediaPlaybackOriginalSourceURL(self.result);NSString *serviceID=[self.context[@"source"][@"id"] isKindOfClass:NSString.class]?self.context[@"source"][@"id"]:@"";
    NSMutableDictionary *fields=[@{@"protocol_capability":self.playbackProtocolCapability?:@"unknown", @"active_playback_attempt_id":terminal?@"":self.playbackAttemptID, @"active_playback_service_id":terminal?@"":serviceID, @"active_playback_source_host":terminal?@"":(sourceURL.host.lowercaseString?:@""), @"active_playback_outcome":terminal?@"":outcome, @"last_playback_attempt_id":self.playbackAttemptID, @"last_playback_outcome":outcome, @"last_playback_source_host":sourceURL.host.lowercaseString?:@"", @"last_playback_failure_kind":failureKind?:@"", @"last_playback_line_index":@(self.lineIndex), @"last_playback_episode_index":@(self.episodeIndex), @"last_playback_http_status":@(MAX(0,httpStatus))} mutableCopy];
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:(terminal?@"playback_attempt_finished":@"playback_attempt_progressed") fields:fields];
    if(terminal&&failureKind.length){
        BOOL isMPV=[self.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class];
        NSString *engineName=self.cicadaAdapter?(isMPV?(self.cicadaAdapterSoftwareDecodeFallbackAttempted?@"MPV(软解)":@"MPV Universal"):(self.cicadaAdapterSoftwareDecodeFallbackAttempted?@"CicadaPlayer(软解)":@"CicadaPlayer")):@"AVPlayer";
        [MediaAdaptationMonitor.shared recordPlaybackAdaptationWithSource:self.context[@"source"] provider:self.context[@"provider"] mediaName:self.context[@"detail"][@"name"]?:self.title episodeName:self.context[@"episodeName"] lineName:self.lineIndex>=0&&self.lineIndex<self.lines.count?self.lines[self.lineIndex][@"name"]:@"" streamURL:self.result[@"url"] originalURL:self.result[@"originalURL"] playerEngine:engineName routeKind:self.result[@"proxy"]?@"local-proxy":@"direct" containerFormat:self.result[@"format"]?:self.result[@"contentType"] videoCodec:[self.result[@"videoCodec"] isKindOfClass:NSString.class]?self.result[@"videoCodec"]:@"" headers:self.basePlaybackHeaders startupMs:MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000)) success:NO failureStage:failureKind errorMessage:self.status.text];
        if([self.context[@"source"] isKindOfClass:NSDictionary.class])[[ResourcePlayabilityStore shared] recordPlaybackTerminalFailureForSource:self.context[@"source"] failureKind:failureKind];
    }
}
- (void)buildLines {
    // 线路面板纯呈现已抽离至 MediaPlaybackRoutePanelView；本方法保留为门面，
    // 所有既有调用点（含路由回退路径）签名不变，行为等价。
    [self.routePanel rebuildWithLines:self.lines selectedIndex:self.lineIndex target:self action:@selector(selectLine:)];
}
- (void)buildQualityButtons {
    NSArray *alternates=[self.result[@"alternates"] isKindOfClass:NSArray.class]?self.result[@"alternates"]:@[];
    if(!alternates.count){self.selectedAlternateIndex=-1;[self.qualityPanel rebuildWithAlternates:alternates selectedIndex:self.selectedAlternateIndex target:self action:@selector(selectAlternate:)];return;}
    NSString *currentURL=[self.result[@"originalURL"] isKindOfClass:NSString.class]?self.result[@"originalURL"]:([self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@"");
    if(self.selectedAlternateIndex<0||self.selectedAlternateIndex>=alternates.count){self.selectedAlternateIndex=-1;for(NSUInteger index=0;index<alternates.count;index++){NSDictionary *alternate=alternates[index];NSString *original=[alternate[@"originalURL"] isKindOfClass:NSString.class]?alternate[@"originalURL"]:alternate[@"url"];if([original isEqual:currentURL]){self.selectedAlternateIndex=index;break;}}if(self.selectedAlternateIndex<0&&alternates.count==1)self.selectedAlternateIndex=0;}
    [self.qualityPanel rebuildWithAlternates:alternates selectedIndex:self.selectedAlternateIndex target:self action:@selector(selectAlternate:)];
}
- (void)selectAlternate:(UIButton *)sender {
    NSArray *alternates=[self.result[@"alternates"] isKindOfClass:NSArray.class]?self.result[@"alternates"]:@[];if(alternates.count<2||sender.tag<0||sender.tag>=(NSInteger)alternates.count)return;
    NSDictionary *alternate=[alternates[sender.tag] isKindOfClass:NSDictionary.class]?alternates[sender.tag]:nil;if(!alternate)return;NSString *url=[alternate[@"url"] isKindOfClass:NSString.class]?alternate[@"url"]:@"";NSString *originalURL=[alternate[@"originalURL"] isKindOfClass:NSString.class]?alternate[@"originalURL"]:url;if(!url.length)return;
    if(!self.basePlaybackHeaders){NSDictionary *base=[self.result[@"baseHeaders"] isKindOfClass:NSDictionary.class]?self.result[@"baseHeaders"]:MediaPlaybackHeadersFromResult(self.result);self.basePlaybackHeaders=base.copy;}
    NSDictionary *parentResult=self.result;self.selectedAlternateIndex=sender.tag;NSMutableDictionary *selected=[parentResult mutableCopy];selected[@"url"]=url;selected[@"originalURL"]=originalURL;selected[@"selectedAlternateIndex"]=@(self.selectedAlternateIndex);[selected removeObjectForKey:@"headerBytes"];NSMutableDictionary *headers=[MediaPlaybackHeadersScopedToURL(MediaPlaybackHeadersFromResult(parentResult),MediaPlaybackOriginalSourceURL(parentResult),[NSURL URLWithString:originalURL]) mutableCopy];[headers addEntriesFromDictionary:MediaPlaybackHeadersFromResult(alternate)];selected[@"headers"]=headers.copy;[selected removeObjectForKey:@"header"];for(NSString *key in @[@"format",@"mediaType",@"playbackType",@"contentType",@"content_type",@"mimeType",@"mime",@"playbackEngine",@"nativePlayable",@"directMedia",@"requiresWebPlayback",@"parse",@"jx",@"dashRemuxed",@"videoCodec",@"capabilityStatus",@"capabilityReason",@"capabilityReasonMessage"]){[selected removeObjectForKey:key];if(alternate[key]!=nil)selected[key]=alternate[key];}NSURLComponents *alternateParts=[NSURLComponents componentsWithString:url];if(!alternateParts.path.pathExtension.length&&!MediaPlaybackResultSupportsNativePlayback(alternate)&&MediaPlaybackResultSupportsCicada(parentResult)){selected[@"playbackEngine"]=@"cicada";for(NSString *key in @[@"format",@"mediaType",@"playbackType",@"contentType",@"content_type",@"mimeType",@"mime"])if(!selected[key]&&parentResult[key])selected[key]=parentResult[key];}self.result=selected;[self buildQualityButtons];
    [self persistPlaybackProgress];NSTimeInterval current=[self activeEngineCurrentPosition];self.pendingQualitySeekTime=(isfinite(current)&&current>=0)?@(MAX(0,current)):nil;self.pendingQualityWasPlaying=[self isCicadaEngineActive]?self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying:self.player.timeControlStatus!=AVPlayerTimeControlStatusPaused;self.pendingQualityRestorePlaybackState=YES;
    [RuntimeDiagnostics.shared recordEvent:@"playback_quality_selected" category:@"playback" fields:@{@"alternate_index":@(sender.tag),@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"parse_mode":@([selected[@"parse"] integerValue]),@"requires_web_playback":@([selected[@"requiresWebPlayback"] boolValue]),@"native_playable_declared":@([selected[@"nativePlayable"] boolValue]),@"correlation_id":self.diagnosticTraceID?:@""}];self.attemptedRoutes=0;[self playResult:selected];
}
- (void)configurePlaybackOptions {
    UIImage *image=[UIImage systemImageNamed:@"ellipsis.circle"];
    self.playbackOptionsItem=[[UIBarButtonItem alloc] initWithImage:image style:UIBarButtonItemStylePlain target:nil action:nil];
    self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];
    self.playbackOptionsItem.accessibilityLabel=@"播放设置";
    self.navigationItem.rightBarButtonItems=@[self.playbackOptionsItem];
}
- (void)ensureSubtitleOverlayInstalled {
    UIView *target=(!self.cicadaAdapter&&self.playerController.isViewLoaded&&self.playerController.contentOverlayView)?self.playerController.contentOverlayView:self.videoView;if(!target)return;
    HostSubtitleOverlayView *ov=self.subtitleOverlay?:[[HostSubtitleOverlayView alloc] initWithFrame:CGRectZero];ov.translatesAutoresizingMaskIntoConstraints=NO;
    if(ov.superview!=target){[ov removeFromSuperview];[target addSubview:ov];[NSLayoutConstraint activateConstraints:@[[ov.leadingAnchor constraintEqualToAnchor:target.leadingAnchor],[ov.trailingAnchor constraintEqualToAnchor:target.trailingAnchor],[ov.topAnchor constraintEqualToAnchor:target.topAnchor],[ov.bottomAnchor constraintEqualToAnchor:target.bottomAnchor]]];}
    self.subtitleOverlay=ov;
}
- (void)loadExternalSubtitlesForResult:(NSDictionary *)result headers:(NSDictionary *)headers {
    NSArray *subs=[result[@"subtitles"] isKindOfClass:NSArray.class]?result[@"subtitles"]:nil;if(!subs.count){[self.subtitleOverlay clearSubtitles];return;}
    [self ensureSubtitleOverlayInstalled];
    for(id entry in subs){NSString *raw=[entry isKindOfClass:NSDictionary.class]?([entry[@"url"] isKindOfClass:NSString.class]?entry[@"url"]:nil):([entry isKindOfClass:NSString.class]?entry:nil);NSURL *u=raw.length?[NSURL URLWithString:raw]:nil;if(u){[self.subtitleOverlay loadSubtitleURL:u headers:headers completion:nil];return;}}
    [self.subtitleOverlay clearSubtitles];
}
- (void)selectEpisodeAtIndex:(NSInteger)index {
    if(index<0||index>=(NSInteger)self.episodes.count)return;
    [self persistPlaybackProgress];self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=nil;self.pendingQualityRestorePlaybackState=NO;self.playbackWantsPlayback=YES;self.playbackSuspendedForVisibility=NO;
    NSInteger oldIdx=self.episodeIndex;self.episodeIndex=index;self.stallRecoveryAttempts=0;[self resetAutomaticFallbackLines];self.pendingResolutionReason=index>oldIdx?@"manual_next_episode":@"manual_select_episode";
    [self updateEpisodeTitle];[self showGestureFeedback:[NSString stringWithFormat:@"切换至第 %ld 集",(long)self.episodeIndex+1]];[self resolveAndPlay];
}
- (void)playNextEpisodeManually {[self selectEpisodeAtIndex:self.episodeIndex+1];}
- (void)playPreviousEpisodeManually {[self selectEpisodeAtIndex:self.episodeIndex-1];}
- (void)openAdaptationMonitor {
    NSString *srcName=[self.context[@"source"][@"name"] isKindOfClass:NSString.class]?self.context[@"source"][@"name"]:@"当前播放源";
    NSString *mediaName=[self.context[@"detail"][@"name"] isKindOfClass:NSString.class]?self.context[@"detail"][@"name"]:(self.title?:@"当前影片");
    NSString *origURL=[self.result[@"originalURL"] isKindOfClass:NSString.class]?self.result[@"originalURL"]:([self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@"");
    NSString *streamURL=[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@"";
    MediaAdaptationMonitorViewController *monitor=[[MediaAdaptationMonitorViewController alloc] initWithContext:@{
        @"sourceName":srcName,
        @"mediaName":mediaName,
        @"provider":self.context[@"provider"]?:@"",
        @"streamURL":streamURL,
        @"probeURL":origURL.length?origURL:streamURL
    }];
    UINavigationController *nav=[[UINavigationController alloc] initWithRootViewController:monitor];
    nav.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    HostStyleNavigation(nav);
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)copyCurrentStreamDiagnostics {
    BOOL isMPV=[self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]];NSString *engine=self.cicadaAdapter?(isMPV?(self.cicadaAdapterSoftwareDecodeFallbackAttempted?@"MPV (软解)":@"MPV (VideoToolbox 硬解)"):(self.cicadaAdapterSoftwareDecodeFallbackAttempted?@"CicadaPlayer (ffmpeg 软解 cc)":@"CicadaPlayer (硬解)")):@"AVPlayer (Apple 原生)";
    NSURL *origURL=MediaPlaybackOriginalSourceURL(self.result);
    NSString *host=origURL.host?:@"未知";
    NSTimeInterval pos=[self activeEngineCurrentPosition],dur=[self activeEngineDuration];
    NSString *summary=[NSString stringWithFormat:@"片名：%@\n内核：%@\n线路：%ld/%lu · 分集：%ld/%lu\n进度：%@ / %@\n源站域名：%@\n跟踪ID：%@",self.title?:@"未知",engine,(long)self.lineIndex+1,(unsigned long)self.lines.count,(long)self.episodeIndex+1,(unsigned long)self.episodes.count,[self formatMediaTime:pos],[self formatMediaTime:dur],host,self.diagnosticTraceID?:@""];
    UIPasteboard.generalPasteboard.string=summary;
    [self showGestureFeedback:@"已复制播放诊断信息"];
}
- (void)setPlaybackRate:(double)rate {
    rate=MIN(3.0,MAX(0.5,rate));[NSUserDefaults.standardUserDefaults setDouble:rate forKey:@"cctv.mediaPlaybackRate"];[self setActiveEngineRate:(float)rate];
    if(self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying)self.player.rate=(float)rate;
    NSString *rateLabel=fabs(rate*10-round(rate*10))<0.001?[NSString stringWithFormat:@"%.1f×",rate]:[NSString stringWithFormat:@"%.2f×",rate];[self.playbackSpeedButton setTitle:rateLabel forState:UIControlStateNormal];self.playbackSpeedButton.accessibilityValue=[NSString stringWithFormat:@"当前速度 %@",rateLabel];UIMenu *rateMenu=[self.settingsCoordinator playbackRateMenu];self.playbackSpeedButton.menu=rateMenu;self.cicadaControlsBuilder.rateButton.menu=rateMenu;
    self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];
    NSString *rateEngine=self.cicadaAdapter?([self.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?@"mpv":@"cicada"):@"avplayer";
    [RuntimeDiagnostics.shared recordEvent:@"playback_rate_selected" category:@"playback" fields:@{@"rate":@(rate),@"engine":rateEngine,@"correlation_id":self.diagnosticTraceID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex)}];
}
- (BOOL)activeEngineSupportsRateWriting {
    id<CCTVPlaybackEngine> adapter=(id<CCTVPlaybackEngine>)self.cicadaAdapter;
    if(adapter)return [adapter respondsToSelector:@selector(setRate:)];
    // AVPlayer 原生路径：rate 始终可写。
    return YES;
}
- (void)setVideoGravity:(NSString *)gravity {
    if(![@[AVLayerVideoGravityResizeAspect,AVLayerVideoGravityResizeAspectFill,AVLayerVideoGravityResize] containsObject:gravity])return;
    [NSUserDefaults.standardUserDefaults setObject:gravity forKey:@"cctv.mediaVideoGravity"];self.playerController.videoGravity=gravity;[self.cicadaAdapter applyVideoGravity:gravity];self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];
}
- (void)setKeepScreenAwake:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"cctv.mediaKeepScreenAwake"];
    if(self.view.window){if(!self.idleTimerOverrideActive){self.previousIdleTimerDisabled=UIApplication.sharedApplication.idleTimerDisabled;self.idleTimerOverrideActive=YES;}UIApplication.sharedApplication.idleTimerDisabled=enabled;}
    self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];
}
- (NSString *)avPlayerPlayingStatusText {
    if (self.mpvFallbackReason.length) {
        return [NSString stringWithFormat:@"视频首帧已就绪 · AVPlayer 正在播放 · MPV 启动失败：%@", self.mpvFallbackReason];
    }
    return @"视频首帧已就绪 · AVPlayer 正在播放";
}
- (NSString *)diagnoseMPVUnavailableReason {
    if ([[NSUserDefaults standardUserDefaults] objectForKey:@"cctv.mediaDecodeMPVEnabled.v1"] &&
        ![[NSUserDefaults standardUserDefaults] boolForKey:@"cctv.mediaDecodeMPVEnabled.v1"]) {
        return @"MPV 开关已关闭";
    }
    NSString *adapterReason = [MediaPlaybackMPVAdapter unavailableReason];
    // adapterReason 为空表示 MPV 已成功加载：此处并非引擎不可用，而是本次路由选择了 AVPlayer（如格式/用户偏好）。
    return adapterReason.length ? adapterReason : @"MPV 可用 · 本次路由优先 AVPlayer";
}
- (void)applyDecodeModeChange:(NSString *)mode {
    // 解码模式切换：偏好已由协调器写入；清掉旧降级标记并剥离回退写入的 playbackEngine，以新路由重载当前播放。
    self.playbackSuspendedForVisibility=NO;
    self.mpvFallbackReason=nil;
    [self.settingsCoordinator refreshMenus];
    if(self.result){
        NSTimeInterval pos=[self activeEngineCurrentPosition];
        if(isfinite(pos)&&pos>=0){self.pendingQualitySeekTime=@(pos);self.pendingQualityWasPlaying=self.cicadaAdapter?self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying:self.player.rate>0;self.pendingQualityRestorePlaybackState=YES;}
        self.attemptedRoutes=0;
        NSMutableDictionary *fresh=[self.result mutableCopy];
        [fresh removeObjectForKey:@"playbackEngine"];
        [self playResult:fresh.copy];
    }
}
- (UIMenu *)decodeModeMenu {__weak typeof(self) weakSelf=self;NSString *currentDecodeMode=[[NSUserDefaults standardUserDefaults] stringForKey:@"cctv.mediaDecodeMode.v1"]?:@"auto";NSArray *decodeModes=@[@{@"title":@"自动（MPV 优先 → AVPlayer）",@"short":@"自动 · MPV 优先",@"value":@"auto"},@{@"title":@"优先 AVPlayer 原生",@"short":@"优先 AVPlayer",@"value":@"av"},@{@"title":@"旧引擎兼容 · 强制 CicadaPlayer 软解码 (cc)",@"short":@"旧引擎软解",@"value":@"cicada_soft"}];NSMutableArray *decodeActions=[NSMutableArray array];NSString *decodeShort=@"自动 · MPV 优先";
    for(NSDictionary *modeOpt in decodeModes){NSString *val=modeOpt[@"value"];BOOL active=[currentDecodeMode isEqualToString:val];if(active)decodeShort=modeOpt[@"short"];UIAction *decAct=[UIAction actionWithTitle:modeOpt[@"title"] image:nil identifier:nil handler:^(__unused UIAction *a){MediaPlaybackViewController *owner=weakSelf;if(!owner)return;[[NSUserDefaults standardUserDefaults] setObject:val forKey:@"cctv.mediaDecodeMode.v1"];[owner.settingsCoordinator applyDecodeModeChange:val];}];decAct.state=[currentDecodeMode isEqualToString:val]?UIMenuElementStateOn:UIMenuElementStateOff;[decodeActions addObject:decAct];}
    UIMenu *decodeMenu=[UIMenu menuWithTitle:@"解码模式" image:[UIImage systemImageNamed:@"cpu"] identifier:nil options:0 children:decodeActions];decodeMenu.subtitle=decodeShort;return decodeMenu;
}
- (nullable UIMenu *)subtitleSelectionMenu {return [self.settingsCoordinator mediaSelectionMenuForCharacteristic:AVMediaCharacteristicLegible title:@"字幕"];}
- (nullable UIMenu *)audioSelectionMenu {return [self.settingsCoordinator mediaSelectionMenuForCharacteristic:AVMediaCharacteristicAudible title:@"音轨"];}
- (UIAction *)danmakuDisabledAction {UIAction *danmaku=[UIAction actionWithTitle:@"弹幕" image:[UIImage systemImageNamed:@"text.bubble"] identifier:nil handler:^(UIAction *action){}];danmaku.subtitle=@"当前视频未提供弹幕轨道";danmaku.attributes=UIMenuElementAttributesDisabled;return danmaku;}
- (UIAction *)autoPlayNextAction {__weak typeof(self) weakSelf=self;BOOL autoNext=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaAutoPlayNext"]?[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaAutoPlayNext"]:YES;UIAction *autoNextAction=[UIAction actionWithTitle:@"自动连播下一集" image:[UIImage systemImageNamed:@"play.square.stack"] identifier:nil handler:^(UIAction *action){[NSUserDefaults.standardUserDefaults setBool:!autoNext forKey:@"cctv.mediaAutoPlayNext"];[weakSelf.settingsCoordinator refreshMenus];weakSelf.status.text=!autoNext?@"已开启自动连播下一集":@"已关闭自动连播下一集";}];autoNextAction.state=autoNext?UIMenuElementStateOn:UIMenuElementStateOff;return autoNextAction;}
- (UIMenu *)externalSubtitleMenu
{ UIMenu *menu=[self.settingsCoordinator externalSubtitleMenu];NSAssert([menu.identifier isEqualToString:@"media.playback.menu.extsub"],@"外挂字幕菜单标识不应变更");return menu; }
- (void)configureMediaSleepTimerMinutes:(NSInteger)minutes {[self.settingsCoordinator configureMediaSleepTimerMinutes:minutes];}
- (UIMenu *)playbackSleepTimerMenu
{ return [self.settingsCoordinator playbackSleepTimerMenu]; }
- (void)rememberIntroEnd {
    NSTimeInterval position=[self activeEngineCurrentPosition];if(!isfinite(position)||position<5||position>600){self.status.text=@"片头结束位置需在 5 秒到 10 分钟之间";return;}
    [MediaPlaybackStateStore setIntroEnd:position forContext:self.context?:@{}];self.status.text=[NSString stringWithFormat:@"已记住片头结束位置 %.0f 秒",position];[self.playbackOptionsItem setMenu:[self.settingsCoordinator playbackOptionsMenu]];
}
- (void)rememberOutroSkip {
    NSTimeInterval position=[self activeEngineCurrentPosition],duration=[self activeEngineDuration],remaining=duration-position;if(!isfinite(remaining)||remaining<5||remaining>600){self.status.text=@"片尾位置需在结束前 5 秒到 10 分钟之间";return;}
    [MediaPlaybackStateStore setOutroSkip:remaining forContext:self.context?:@{}];self.status.text=[NSString stringWithFormat:@"已记住片尾约 %.0f 秒，可点按跳过按钮切换下一集",remaining];[self.playbackOptionsItem setMenu:[self.settingsCoordinator playbackOptionsMenu]];
}
// 续播/恢复 seek 到已过片头的位置后起播：把本集的自动跳过标记置位，
// 之后用户手动拉回片头区间不再被自动拉走（跳过按钮仍可手动点按）。
// 片尾同理：已在片尾区间内起播时置位，避免刚起播就被切到下一集。
- (void)markAutoSkipFlagsForCurrentPosition {
    NSTimeInterval position=[self activeEngineCurrentPosition],duration=[self activeEngineDuration];
    if(!isfinite(position)||position<0)return;
    NSDictionary *context=self.context?:@{};
    if(![self.autoSkipContext isEqualToDictionary:context]){self.autoSkipContext=[context copy];self.autoSkippedIntroEpisodeIndex=-1;self.autoSkippedOutroEpisodeIndex=-1;}
    NSTimeInterval intro=[MediaPlaybackStateStore introEndForContext:context];
    if(intro>5&&position>=intro-2)self.autoSkippedIntroEpisodeIndex=self.episodeIndex;
    NSTimeInterval outro=[MediaPlaybackStateStore outroSkipForContext:context];
    NSTimeInterval remaining=duration-position;
    if(outro>0&&isfinite(remaining)&&remaining>0&&remaining<=outro&&self.episodeIndex+1<self.episodes.count)self.autoSkippedOutroEpisodeIndex=self.episodeIndex;
}
- (void)updateSkipButtonForCurrentPosition {
    if(!self.skipButton){self.skipButton.hidden=YES;return;}
    if(!self.cicadaAdapter&&(!self.observedItem||self.observedItem!=self.player.currentItem)){self.skipButton.hidden=YES;return;}
    NSTimeInterval position=[self activeEngineCurrentPosition],duration=[self activeEngineDuration];if(!isfinite(position)||position<0){self.skipButton.hidden=YES;return;}
    // 换片后重置本集自动跳过标记，否则同一集号在另一部影片里会被误判为已跳过。
    NSDictionary *context=self.context?:@{};
    if(![self.autoSkipContext isEqualToDictionary:context]){self.autoSkipContext=[context copy];self.autoSkippedIntroEpisodeIndex=-1;self.autoSkippedOutroEpisodeIndex=-1;}
    BOOL autoSkip=[[NSUserDefaults standardUserDefaults] boolForKey:@"cctv.mediaAutoSkipIntroOutro"];
    NSTimeInterval intro=[MediaPlaybackStateStore introEndForContext:self.context?:@{}];if(intro>5&&position<intro-2){self.skipButtonAction=@"intro";if(autoSkip&&self.episodeIndex!=self.autoSkippedIntroEpisodeIndex){self.autoSkippedIntroEpisodeIndex=self.episodeIndex;[self performSkipAction];return;}[self.skipButton setTitle:[NSString stringWithFormat:@"跳过片头 · %@",[self formatMediaTime:intro-position]] forState:UIControlStateNormal];self.skipButton.hidden=NO;return;}
    NSTimeInterval outro=[MediaPlaybackStateStore outroSkipForContext:self.context?:@{}];BOOL hasNext=self.episodeIndex+1<self.episodes.count;NSTimeInterval remaining=duration-position;
    if(outro>0&&isfinite(remaining)&&remaining>0&&remaining<=outro&&hasNext){self.skipButtonAction=@"outro";if(autoSkip&&self.episodeIndex!=self.autoSkippedOutroEpisodeIndex){self.autoSkippedOutroEpisodeIndex=self.episodeIndex;[self performSkipAction];return;}[self.skipButton setTitle:@"跳过片尾 · 下一集" forState:UIControlStateNormal];self.skipButton.hidden=NO;return;}
    self.skipButtonAction=nil;self.skipButton.hidden=YES;
}
- (NSString *)formatMediaTime:(NSTimeInterval)time {NSUInteger value=(NSUInteger)MAX(0,time);return value>=3600?[NSString stringWithFormat:@"%lu:%02lu:%02lu",(unsigned long)(value/3600),(unsigned long)((value%3600)/60),(unsigned long)(value%60)]:[NSString stringWithFormat:@"%02lu:%02lu",(unsigned long)(value/60),(unsigned long)(value%60)];}
- (void)performSkipAction {
    NSString *action=self.skipButtonAction;if([action isEqual:@"intro"]){NSTimeInterval target=[MediaPlaybackStateStore introEndForContext:self.context?:@{}];if(target>0)[self seekActiveEngineToTime:target completion:nil];self.skipButton.hidden=YES;return;}
    if([action isEqual:@"outro"]&&self.episodeIndex+1<self.episodes.count){[self persistPlaybackProgress];self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=nil;self.pendingQualityRestorePlaybackState=NO;self.playbackWantsPlayback=YES;self.playbackSuspendedForVisibility=NO;self.isAutoAdvancingEpisode=YES;[self activateBackgroundAudioSessionIfNeeded];[self beginBackgroundAutoAdvanceTaskIfNeeded];self.episodeIndex++;[self resetAutomaticFallbackLines];self.pendingResolutionReason=@"skip_outro";[self updateEpisodeTitle];[self resolveAndPlay];}
}
- (void)setRetryAvailable:(BOOL)available {
    self.inlineWebButton.hidden=YES;
    if(self.embeddedMode){BOOL nativeFallback=self.awaitingWebPlaybackReturn&&[self.result[@"url"] isKindOfClass:NSString.class];self.inlineRetryButton.hidden=!available;[self.inlineRetryButton setTitle:nativeFallback?@"原生播放":@"重试" forState:UIControlStateNormal];self.inlineRetryButton.accessibilityLabel=nativeFallback?@"尝试原生播放器":@"重试当前影片";return;}
    if(available){BOOL nativeFallback=self.awaitingWebPlaybackReturn&&[self.result[@"url"] isKindOfClass:NSString.class];if(!self.retryItem)self.retryItem=[[UIBarButtonItem alloc] initWithTitle:nativeFallback?@"尝试原生":@"重试" style:UIBarButtonItemStylePlain target:self action:nativeFallback?@selector(tryNativePlayback):@selector(retryCurrentEpisode)];self.retryItem.title=nativeFallback?@"尝试原生":@"重试";self.retryItem.target=self;self.retryItem.action=nativeFallback?@selector(tryNativePlayback):@selector(retryCurrentEpisode);NSMutableArray *items=[NSMutableArray arrayWithObject:self.retryItem];if(self.playbackOptionsItem)[items addObject:self.playbackOptionsItem];self.navigationItem.rightBarButtonItems=items;}
    else self.navigationItem.rightBarButtonItems=self.playbackOptionsItem?@[self.playbackOptionsItem]:@[];
}
- (void)teardownHiddenStreamSniffer {
    [self.streamSniffTask cancel];self.streamSniffTask=nil;
    WKWebView *web=self.hiddenSnifferWebView;self.hiddenSnifferWebView=nil;
    if(web){
        [web stopLoading];
        [web evaluateJavaScript:@"try{document.querySelectorAll('video,audio').forEach(function(e){e.muted=true;e.pause();e.removeAttribute('src');e.load();});}catch(e){}" completionHandler:nil];
        [web.configuration.userContentController removeScriptMessageHandlerForName:@"cctvStreamCaptured"];
        [web.configuration.userContentController removeAllUserScripts];
        [web loadHTMLString:@"" baseURL:nil];
        [web removeFromSuperview];
    }
}
static NSString *MediaPlaybackUnwrapWatchURL(NSString *rawURL) {
    if(![rawURL isKindOfClass:NSString.class]||!rawURL.length)return @"";
    NSURLComponents *parts=[NSURLComponents componentsWithString:rawURL];
    for(NSURLQueryItem *qi in parts.queryItems?:@[]){
        if([@[@"url",@"v",@"vid",@"src",@"target",@"link"] containsObject:qi.name.lowercaseString]&&([qi.value hasPrefix:@"http://"]||[qi.value hasPrefix:@"https://"])){
            return qi.value;
        }
    }
    return rawURL;
}
static BOOL MediaPlaybackIsCommercialVIPURL(NSString *rawURL) {
    NSString *u=MediaPlaybackUnwrapWatchURL(rawURL).lowercaseString?:@"";
    for(NSString *dom in @[@"youku.com",@"qq.com",@"iqiyi.com",@"qiyi.com",@"mgtv.com",@"imgo.tv",@"bilibili.com",@"b23.tv",@"sohu.com",@"le.com",@"letv.com",@"1905.com",@"pptv.com"]){
        if([u containsString:dom])return YES;
    }
    return NO;
}
static NSString *MediaPlaybackPlatformRefererForURL(NSString *rawURL) {
    NSString *u=MediaPlaybackUnwrapWatchURL(rawURL).lowercaseString?:@"";
    if([u containsString:@"youku.com"])return @"https://v.youku.com/";
    if([u containsString:@"qq.com"])return @"https://v.qq.com/";
    if([u containsString:@"iqiyi.com"]||[u containsString:@"qiyi.com"])return @"https://www.iqiyi.com/";
    if([u containsString:@"mgtv.com"]||[u containsString:@"imgo.tv"])return @"https://www.mgtv.com/";
    if([u containsString:@"bilibili.com"]||[u containsString:@"b23.tv"])return @"https://www.bilibili.com/";
    if([u containsString:@"sohu.com"])return @"https://tv.sohu.com/";
    if([u containsString:@"le.com"]||[u containsString:@"letv.com"])return @"https://www.le.com/";
    return @"";
}
static NSString *MediaPlaybackExtractNativeStreamFromHTML(NSString *body) {
    if(![body isKindOfClass:NSString.class]||!body.length)return @"";
    NSString *unescaped=[[[body stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"] stringByReplacingOccurrencesOfString:@"\\u002f" withString:@"/"] stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    NSDictionary *jsonObj=[NSJSONSerialization JSONObjectWithData:[unescaped dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if([jsonObj isKindOfClass:NSDictionary.class]){
        NSString *ju=[jsonObj[@"url"] isKindOfClass:NSString.class]?jsonObj[@"url"]:([jsonObj[@"playUrl"] isKindOfClass:NSString.class]?jsonObj[@"playUrl"]:([jsonObj[@"data"] isKindOfClass:NSDictionary.class]&&[jsonObj[@"data"][@"url"] isKindOfClass:NSString.class]?jsonObj[@"data"][@"url"]:nil));
        if([ju hasPrefix:@"http://"]||[ju hasPrefix:@"https://"]){
            NSString *lowJu=ju.lowercaseString;
            if([lowJu containsString:@".m3u8"]||[lowJu containsString:@".mp4"]||[lowJu containsString:@".flv"]||[lowJu containsString:@".mpd"])return ju;
        }
    }
    if([unescaped containsString:@"player_"]||[unescaped containsString:@"MacPlayerConfig"]||[unescaped containsString:@"videoInfo"]||[unescaped containsString:@"ConFig"]){
        static NSRegularExpression *paRe = nil;
        static dispatch_once_t paOnce;
        dispatch_once(&paOnce, ^{
            paRe = [NSRegularExpression regularExpressionWithPattern:@"(?:player_[a-zA-Z0-9_]+|MacPlayerConfig|videoInfo|playInfo|ConFig)\\s*=\\s*(\\{[^\\n;]+\\})" options:NSRegularExpressionCaseInsensitive error:NULL];
        });
        NSTextCheckingResult *paM=[paRe firstMatchInString:unescaped options:0 range:NSMakeRange(0,unescaped.length)];
        if(paM&&paM.numberOfRanges>1){
            NSString *jStr=[unescaped substringWithRange:[paM rangeAtIndex:1]];
            NSDictionary *paObj=[NSJSONSerialization JSONObjectWithData:[jStr dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            NSString *u=[paObj isKindOfClass:NSDictionary.class]?([paObj[@"url"] isKindOfClass:NSString.class]?paObj[@"url"]:([paObj[@"playUrl"] isKindOfClass:NSString.class]?paObj[@"playUrl"]:nil)):nil;
            if(u.length){
                NSInteger enc=[paObj[@"encrypt"] respondsToSelector:@selector(integerValue)]?[paObj[@"encrypt"] integerValue]:0;
                if(enc==1)u=[u stringByRemovingPercentEncoding]?:u;
                else if(enc==2||enc==3){
                    NSData *b64=[[NSData alloc] initWithBase64EncodedString:u options:NSDataBase64DecodingIgnoreUnknownCharacters];
                    NSString *dec=b64?[[NSString alloc] initWithData:b64 encoding:NSUTF8StringEncoding]:nil;
                    if(dec.length)u=[dec stringByRemovingPercentEncoding]?:dec;
                }
                u=[u stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                if([u hasPrefix:@"//"])u=[@"https:" stringByAppendingString:u];
                if([u hasPrefix:@"http://"]||[u hasPrefix:@"https://"])return u;
            }
        }
    }
    static NSRegularExpression *directStreamRe;
    static NSRegularExpression *czzyCipherRe;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        directStreamRe=[NSRegularExpression regularExpressionWithPattern:@"['\"](https?://[^'\"\\s<>]+\\.(?:m3u8|mp4|flv|mpd)(?:\\?[^'\"\\s<>]*)?)['\"]" options:NSRegularExpressionCaseInsensitive error:NULL];
        czzyCipherRe=[NSRegularExpression regularExpressionWithPattern:@"['\"]([A-Za-z0-9+/=]{64,4096})['\"][\\s\\S]{0,480}?CryptoJS\\.enc\\.Utf8\\.parse\\(['\"]([^'\"]{16})['\"]\\)[\\s\\S]{0,240}?CryptoJS\\.enc\\.(?:Utf8|Hex)\\.parse\\(['\"]([^'\"]{16,32})['\"]\\)" options:0 error:NULL];
    });
    NSTextCheckingResult *dm=[directStreamRe firstMatchInString:unescaped options:0 range:NSMakeRange(0,unescaped.length)];
    if(dm&&dm.numberOfRanges>1)return [unescaped substringWithRange:[dm rangeAtIndex:1]];
    if([unescaped containsString:@"CryptoJS"]&&czzyCipherRe){
        NSTextCheckingResult *cm=[czzyCipherRe firstMatchInString:unescaped options:0 range:NSMakeRange(0,unescaped.length)];
        if(cm&&cm.numberOfRanges>3){
            NSString *b64=[unescaped substringWithRange:[cm rangeAtIndex:1]];
            NSString *keyStr=[unescaped substringWithRange:[cm rangeAtIndex:2]];
            NSString *ivStr=[unescaped substringWithRange:[cm rangeAtIndex:3]];
            NSData *cipherData=[[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
            NSData *keyData=[keyStr dataUsingEncoding:NSUTF8StringEncoding];
            NSMutableData *ivData=nil;
            if(ivStr.length==16)ivData=[[ivStr dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
            else if(ivStr.length==32){
                ivData=[NSMutableData dataWithCapacity:16];
                for(NSUInteger i=0;i<32;i+=2){
                    unsigned int byteVal=0;
                    [[NSScanner scannerWithString:[ivStr substringWithRange:NSMakeRange(i,2)]] scanHexInt:&byteVal];
                    uint8_t b=(uint8_t)byteVal;[ivData appendBytes:&b length:1];
                }
            }
            if(cipherData.length&&keyData.length==16&&ivData.length==16){
                NSMutableData *outData=[NSMutableData dataWithLength:cipherData.length+kCCBlockSizeAES128];
                size_t moved=0;
                if(CCCrypt(kCCDecrypt,kCCAlgorithmAES128,kCCOptionPKCS7Padding,keyData.bytes,16,ivData.bytes,cipherData.bytes,cipherData.length,outData.mutableBytes,outData.length,&moved)==kCCSuccess&&moved>0){
                    outData.length=moved;
                    NSString *plain=[[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
                    if(plain.length){
                        plain=[plain stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                        NSTextCheckingResult *pm=[directStreamRe firstMatchInString:plain options:0 range:NSMakeRange(0,plain.length)];
                        if(pm&&pm.numberOfRanges>1)return [plain substringWithRange:[pm rangeAtIndex:1]];
                    }
                }
            }
        }
    }
    return @"";
}
static void MediaPlaybackResolveVIPNativeStream(NSString *watchURL, NSString *vodTitle, NSInteger episodeIndex, NSString *episodeName, void (^completion)(NSString *streamURL)) {
    NSString *unwrapped=MediaPlaybackUnwrapWatchURL(watchURL);
    NSString *low=unwrapped.lowercaseString?:@"";
    if(!unwrapped.length||[low containsString:@".test"]||[low containsString:@".example"]||[low containsString:@"fixture-"]||[low containsString:@"/fixture/"]||[low containsString:@"127.0.0.1"]){
        if(completion)dispatch_async(dispatch_get_main_queue(),^{completion(@"");});
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        NSURLSessionConfiguration *cfg=[NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest=3.2;cfg.timeoutIntervalForResource=4.0;
        NSURLSession *sess=[NSURLSession sessionWithConfiguration:cfg];
        __block NSString *foundStream=@"";
        NSString *encoded=[unwrapped stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]]?:@"";
        dispatch_group_t pGroup=dispatch_group_create();NSMutableArray<NSURLSessionDataTask *> *pTasks=[NSMutableArray array];
        for(NSString *prefix in @[@"https://zy.qiaoji8.com/neibu.php?url=",@"https://zy.qiaoji8.com/gouzi.php?url=",@"https://zy.qiaoji8.com/xiafan.php?url="]){
            NSURL *pURL=[NSURL URLWithString:[prefix stringByAppendingString:encoded]];
            if(!pURL)continue;
            NSMutableURLRequest *pReq=[NSMutableURLRequest requestWithURL:pURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.0];
            [pReq setValue:@"okhttp/4.9.1" forHTTPHeaderField:@"User-Agent"];
            dispatch_group_enter(pGroup);
            NSURLSessionDataTask *pTask=[sess dataTaskWithRequest:pReq completionHandler:^(NSData *d,NSURLResponse *r,NSError *e){
                if(!e&&d.length&&d.length<=2*1024*1024){
                    NSString *txt=[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                    NSString *cand=MediaPlaybackExtractNativeStreamFromHTML(txt);
                    if(cand.length&&![cand.lowercaseString containsString:@"lzcdn"]){
                        @synchronized(sess){if(!foundStream.length)foundStream=cand;}
                    }
                }
                dispatch_group_leave(pGroup);
            }];
            [pTask resume];[pTasks addObject:pTask];
        }
        if(dispatch_group_wait(pGroup,dispatch_time(DISPATCH_TIME_NOW,(int64_t)(3.0*NSEC_PER_SEC)))!=0){for(NSURLSessionDataTask *t in pTasks)[t cancel];}
        NSString *cleanTitle=[[vodTitle?:@"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] stringByReplacingOccurrencesOfString:@"《" withString:@""];
        cleanTitle=[cleanTitle stringByReplacingOccurrencesOfString:@"》" withString:@""];
        BOOL hasFound=NO;@synchronized(sess){hasFound=foundStream.length>0;}
        if(!hasFound&&cleanTitle.length>=2&&![@[@"影片",@"未知",@"影视播放"] containsObject:cleanTitle]){
            NSString *kw=[cleanTitle stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]?:@"";
            dispatch_group_t cGroup=dispatch_group_create();NSMutableArray<NSURLSessionDataTask *> *cTasks=[NSMutableArray array];
            for(NSString *cms in @[@"https://caiji.dyttzyapi.com/api.php/provide/vod/",@"https://bfzyapi.com/api.php/provide/vod/",@"https://360zy.com/api.php/provide/vod/",@"https://api.ffzyapi.com/api.php/provide/vod/",@"https://suoniapi.com/api.php/provide/vod/",@"https://ikunzyapi.com/api.php/provide/vod/"]){
                NSURL *cURL=[NSURL URLWithString:[NSString stringWithFormat:@"%@?ac=detail&wd=%@",cms,kw]];
                if(!cURL)continue;
                dispatch_group_enter(cGroup);
                NSURLSessionDataTask *cTask=[sess dataTaskWithURL:cURL completionHandler:^(NSData *d,NSURLResponse *r,NSError *e){
                    if(!e&&d.length&&d.length<=2*1024*1024){
                        NSDictionary *obj=[NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
                        NSArray *rows=[obj isKindOfClass:NSDictionary.class]&&[obj[@"list"] isKindOfClass:NSArray.class]?obj[@"list"]:@[];
                        for(NSDictionary *item in rows){
                            if(![item isKindOfClass:NSDictionary.class])continue;
                            NSString *vName=[item[@"vod_name"] isKindOfClass:NSString.class]?item[@"vod_name"]:@"";
                            if(![vName containsString:cleanTitle]&&![cleanTitle containsString:vName])continue;
                            NSString *playRaw=[item[@"vod_play_url"] isKindOfClass:NSString.class]?item[@"vod_play_url"]:@"";
                            NSString *matchedURL=nil;
                            for(NSString *grp in [playRaw componentsSeparatedByString:@"$$$"]){
                                NSMutableArray<NSString *> *m3u8s=[NSMutableArray array];
                                for(NSString *ep in [grp componentsSeparatedByString:@"#"]){
                                    NSArray *parts=[ep componentsSeparatedByString:@"$"];
                                    NSString *u=[parts.lastObject stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                                    if(([u hasPrefix:@"http://"]||[u hasPrefix:@"https://"])&&([u.lowercaseString containsString:@".m3u8"]||[u.lowercaseString containsString:@".mp4"])&&![u.lowercaseString containsString:@"lzcdn"]){
                                        [m3u8s addObject:u];
                                    }
                                }
                                if(m3u8s.count){
                                    NSUInteger idx=(episodeIndex>=0&&(NSUInteger)episodeIndex<m3u8s.count)?(NSUInteger)episodeIndex:0;
                                    matchedURL=m3u8s[idx];break;
                                }
                            }
                            if(matchedURL.length){
                                @synchronized(sess){if(!foundStream.length)foundStream=matchedURL;}
                                break;
                            }
                        }
                    }
                    dispatch_group_leave(cGroup);
                }];
                [cTask resume];[cTasks addObject:cTask];
            }
            if(dispatch_group_wait(cGroup,dispatch_time(DISPATCH_TIME_NOW,(int64_t)(4.0*NSEC_PER_SEC)))!=0){for(NSURLSessionDataTask *t in cTasks)[t cancel];}
        }
        [sess finishTasksAndInvalidate];
        NSString *finalStream=nil;
        @synchronized(sess){finalStream=[foundStream copy];}
        dispatch_async(dispatch_get_main_queue(),^{if(completion)completion(finalStream?:@"");});
    });
}
- (void)sniffNativeStreamFromPageResult:(NSDictionary *)result playerGeneration:(NSUInteger)playerGeneration {
    [self teardownHiddenStreamSniffer];
    NSString *raw=[result[@"url"] isKindOfClass:NSString.class]?result[@"url"]:@"";
    NSURL *targetURL=[NSURL URLWithString:raw];
    if(!targetURL){
        NSMutableDictionary *direct=[result mutableCopy]?:[NSMutableDictionary dictionary];
        direct[@"_nativeSniffed"]=@YES;direct[@"requiresWebPlayback"]=@NO;direct[@"parse"]=@0;direct[@"jx"]=@0;
        [self playResult:direct.copy];return;
    }
    NSString *targetScheme=targetURL.scheme.lowercaseString;
    if(!targetURL.host.length||(![targetScheme isEqual:@"http"]&&![targetScheme isEqual:@"https"])){
        [self finishNativeStreamSniffFailureForGeneration:playerGeneration];return;
    }
    self.status.text=@"正在后台提取原生流地址…";self.status.accessibilityLabel=self.status.text;[self.spinner startAnimating];
    NSMutableDictionary *headers=[MediaPlaybackHeadersFromResult(result) mutableCopy]?:[NSMutableDictionary dictionary];
    NSString *platformRef=MediaPlaybackPlatformRefererForURL(raw);
    if(platformRef.length&&!headers[@"Referer"])headers[@"Referer"]=platformRef;
    __weak typeof(self) weakSelf=self;
    __block BOOL vipResolutionPending=NO;
    __block BOOL sniffResolved=NO;
    __block BOOL webSnifferStarted=NO;
    void (^deliverSniffedURL)(NSString *) = ^(NSString *found) {
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||owner.playerGeneration!=playerGeneration||sniffResolved||!found.length)return;
        if(![found hasPrefix:@"http://"]&&![found hasPrefix:@"https://"])return;
        {NSString *foundExt=[NSURL URLWithString:found].pathExtension.lowercaseString?:@"";if([@[@"html",@"htm",@"shtml",@"php",@"asp",@"aspx",@"jsp"] containsObject:foundExt])return;}
        sniffResolved=YES;WKWebView *activeWeb=owner.hiddenSnifferWebView;
        void (^finishDelivery)(NSString *) = ^(NSString *cookieHeader) {
            MediaPlaybackViewController *strongOwner=weakSelf;if(!strongOwner||strongOwner.playerGeneration!=playerGeneration)return;
            [strongOwner teardownHiddenStreamSniffer];
            NSMutableDictionary *resolved=[result mutableCopy]?:[NSMutableDictionary dictionary];
            resolved[@"url"]=found;resolved[@"originalURL"]=found;resolved[@"_nativeSniffed"]=@YES;resolved[@"requiresWebPlayback"]=@NO;resolved[@"parse"]=@0;resolved[@"jx"]=@0;resolved[@"directMedia"]=@YES;resolved[@"nativePlayable"]=@YES;
            NSMutableDictionary *mergedHeaders=[headers mutableCopy]?:[NSMutableDictionary dictionary];
            if(!mergedHeaders[@"Referer"]&&raw.length)mergedHeaders[@"Referer"]=raw;
            if(cookieHeader.length&&!mergedHeaders[@"Cookie"]&&!mergedHeaders[@"cookie"])mergedHeaders[@"Cookie"]=cookieHeader;
            if(mergedHeaders.count)resolved[@"headers"]=mergedHeaders.copy;
            [strongOwner playResult:resolved.copy];
        };
        if(activeWeb&&activeWeb.configuration.websiteDataStore.httpCookieStore){
            NSString *host=[NSURL URLWithString:found].host.lowercaseString?:@"";
            [activeWeb.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies){NSMutableArray *pairs=[NSMutableArray array];for(NSHTTPCookie *c in cookies){NSString *d=c.domain.lowercaseString?:@"";if([d hasPrefix:@"."])d=[d substringFromIndex:1];if(host.length&&d.length&&([host isEqual:d]||[host hasSuffix:[@"." stringByAppendingString:d]]))[pairs addObject:[NSString stringWithFormat:@"%@=%@",c.name,c.value]];}dispatch_async(dispatch_get_main_queue(),^{finishDelivery(pairs.count?[pairs componentsJoinedByString:@"; "]:nil);});}];
        }else{finishDelivery(nil);}
    };
    BOOL shouldAttemptNativeStreamResolver=MediaPlaybackIsCommercialVIPURL(raw)||[result[@"parse"] integerValue]>0||[result[@"requiresWebPlayback"] boolValue];
    if(shouldAttemptNativeStreamResolver&&[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.allowPublicMediaResolvers"]){
        NSString *vodTitle=[self.context[@"detail"][@"name"] isKindOfClass:NSString.class]&&[self.context[@"detail"][@"name"] length]?self.context[@"detail"][@"name"]:([self.context[@"item"][@"name"] isKindOfClass:NSString.class]?self.context[@"item"][@"name"]:@"");
        NSArray *eps=self.episodes;NSDictionary *curEp=(self.episodeIndex>=0&&self.episodeIndex<(NSInteger)eps.count)?eps[(NSUInteger)self.episodeIndex]:nil;
        NSString *epName=[curEp[@"name"] isKindOfClass:NSString.class]?curEp[@"name"]:@"";
        vipResolutionPending=YES;
        MediaPlaybackResolveVIPNativeStream(raw,vodTitle,self.episodeIndex,epName,^(NSString *vipStream){
            MediaPlaybackViewController *owner=weakSelf;
            if(!owner||owner.playerGeneration!=playerGeneration||sniffResolved)return;
            vipResolutionPending=NO;
            if(!vipStream.length){
                if(!owner.streamSniffTask&&!owner.hiddenSnifferWebView)[owner finishNativeStreamSniffFailureForGeneration:playerGeneration];
                return;
            }
            deliverSniffedURL(vipStream);
        });
    }
    NSMutableURLRequest *req=[NSMutableURLRequest requestWithURL:targetURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.5];
    for(NSString *k in headers)[req setValue:headers[k] forHTTPHeaderField:k];
    if(![req valueForHTTPHeaderField:@"User-Agent"])[req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
    void (^launchHiddenWebSniffer)(void) = ^{
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||owner.playerGeneration!=playerGeneration||sniffResolved||webSnifferStarted)return;
        webSnifferStarted=YES;
        WKWebViewConfiguration *cfg=[WKWebViewConfiguration new];cfg.websiteDataStore=WKWebsiteDataStore.nonPersistentDataStore;cfg.allowsInlineMediaPlayback=YES;cfg.mediaTypesRequiringUserActionForPlayback=WKAudiovisualMediaTypeNone;
        CCTVSnifferMessageProxy *proxy=[CCTVSnifferMessageProxy new];proxy.onMessage=^(NSString *capturedURL){deliverSniffedURL(capturedURL);};[cfg.userContentController addScriptMessageHandler:proxy name:@"cctvStreamCaptured"];
        NSDictionary *adSrc=[owner.context[@"source"] isKindOfClass:NSDictionary.class]?owner.context[@"source"]:@{};
        NSString *adCatalogID=[adSrc[@"catalogID"] isKindOfClass:NSString.class]?adSrc[@"catalogID"]:([adSrc[@"tvboxCatalogID"] isKindOfClass:NSString.class]?adSrc[@"tvboxCatalogID"]:nil);
        NSArray<NSString *> *adDomains=[TVBoxCatalogStore adBlockDomainsForCatalogID:adCatalogID];
        if(adDomains.count){NSData *adData=[NSJSONSerialization dataWithJSONObject:adDomains options:0 error:NULL];NSString *adJSON=adData.length?[[NSString alloc] initWithData:adData encoding:NSUTF8StringEncoding]:@"[]";[cfg.userContentController addUserScript:[[WKUserScript alloc] initWithSource:[NSString stringWithFormat:@"window.__cctvAdDomains=%@;",adJSON] injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]];}
        NSString *ruleJSON=[TVBoxCatalogStore adBlockContentRuleListJSONForCatalogID:adCatalogID];
        if(ruleJSON.length){static NSString *cachedRuleJSON=nil;static WKContentRuleList *cachedRuleList=nil;__weak WKUserContentController *weakUCC=cfg.userContentController;if(cachedRuleList&&[cachedRuleJSON isEqualToString:ruleJSON]){[weakUCC addContentRuleList:cachedRuleList];}else{[WKContentRuleListStore.defaultStore compileContentRuleListForIdentifier:@"cctv.tvbox.ads" encodedContentRuleList:ruleJSON completionHandler:^(WKContentRuleList *ruleList,NSError *ruleErr){if(ruleList){cachedRuleJSON=[ruleJSON copy];cachedRuleList=ruleList;[weakUCC addContentRuleList:ruleList];}}];}}
        NSString *hookSource=@"(function(){if(window.__cctvHooked)return;window.__cctvHooked=true;window.__cctvCapturedStreamURL='';function muteAll(){try{document.querySelectorAll('video,audio').forEach(function(v){v.muted=true;v.defaultMuted=true;v.volume=0;});}catch(e){}}function isCfgAd(u){try{const ds=window.__cctvAdDomains;if(Array.isArray(ds)&&ds.length){const h=new URL(u,location.href).hostname.toLowerCase();for(let i=0;i<ds.length;i++){const d=ds[i];if(h===d||h.endsWith('.'+d))return true;}}}catch(e){}return false;}function isAdURL(u){return /(?:doubleclick|googlesyndication|adsystem|adservice|cnzz|hm\\.baidu|miaozhen|tanx)\\./i.test(u)||isCfgAd(u);}function emit(full){if(!full||isAdURL(full))return;if(window.__cctvCapturedStreamURL===full)return;window.__cctvCapturedStreamURL=full;try{if(window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.cctvStreamCaptured)window.webkit.messageHandlers.cctvStreamCaptured.postMessage(full);}catch(e){}}function check(u){muteAll();if(typeof u==='string'&&/https?:\\/\\/[^\\s'\"]+\\.(?:m3u8|mp4|flv|mpd)(?:\\?[^\\s'\"]*)?/i.test(u)){try{emit(new URL(u,location.href).href);}catch(e){emit(u);}}}document.addEventListener('play',muteAll,true);const origOpen=XMLHttpRequest.prototype.open;XMLHttpRequest.prototype.open=function(m,u){check(u);return origOpen.apply(this,arguments);};if(window.fetch){const origFetch=window.fetch;window.fetch=function(i){check(typeof i==='string'?i:(i&&i.url));return origFetch.apply(this,arguments);};}try{const d=Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype,'src');if(d&&d.set)Object.defineProperty(HTMLMediaElement.prototype,'src',{set:function(v){check(v);return d.set.call(this,v);}});const origSetAttr=Element.prototype.setAttribute;Element.prototype.setAttribute=function(k,v){if(typeof k==='string'&&/^(?:src|data-src)$/i.test(k))check(v);return origSetAttr.apply(this,arguments);};}catch(e){}})();";
        WKUserScript *hookScript=[[WKUserScript alloc] initWithSource:hookSource injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO];
        [cfg.userContentController addUserScript:hookScript];
        WKWebView *hiddenWeb=[[WKWebView alloc] initWithFrame:CGRectMake(0,0,1,1) configuration:cfg];
        hiddenWeb.navigationDelegate=proxy;
        hiddenWeb.hidden=YES;hiddenWeb.alpha=0.0;hiddenWeb.userInteractionEnabled=NO;
        if(headers[@"User-Agent"])hiddenWeb.customUserAgent=headers[@"User-Agent"];
        [owner.view addSubview:hiddenWeb];owner.hiddenSnifferWebView=hiddenWeb;[hiddenWeb loadRequest:req];
        NSString *js=@"(function scan(w){if(!w)return '';try{if(w.__cctvCapturedStreamURL&&/^https?:/i.test(w.__cctvCapturedStreamURL))return w.__cctvCapturedStreamURL;}catch(e){}let out=[];try{const v=w.document&&w.document.querySelector('video,source');if(v&&(v.currentSrc||v.src)&&/^https?:/i.test(v.currentSrc||v.src))return v.currentSrc||v.src;for(const k of Object.keys(w)){if(!/^player_[a-z0-9_]+$/i.test(k)&&!['videoInfo','playInfo','MacPlayerConfig','ConFig','art','dp'].includes(k))continue;const p=w[k];if(!p||typeof p!=='object')continue;let u=p.url||p.playUrl||(p.option&&p.option.url);if(typeof u!=='string')continue;try{if(+p.encrypt===1)u=decodeURIComponent(u);else if(+p.encrypt===2||+p.encrypt===3)u=decodeURIComponent(atob(u));u=new URL(u,w.location.href).href;}catch(e){continue;}if(/^https?:/i.test(u))out.push(u);}for(let i=0;w.frames&&i<w.frames.length;i++){try{const sub=scan(w.frames[i]);if(sub)return sub;}catch(e){}}}catch(e){}out=[...new Set(out)];return out.length>=1?out[0]:'';})(window)";
        NSString *clickJS=[result[@"click"] isKindOfClass:NSString.class]?result[@"click"]:@"";
        if(clickJS.length)dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.9*NSEC_PER_SEC)),dispatch_get_main_queue(),^{MediaPlaybackViewController *inner=weakSelf;if(inner&&inner.playerGeneration==playerGeneration&&!sniffResolved&&inner.hiddenSnifferWebView)[inner.hiddenSnifferWebView evaluateJavaScript:clickJS completionHandler:nil];});
        for(NSNumber *delayObj in @[@0.45,@1.2,@2.4,@4.0,@5.6,@7.2,@8.8]){
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delayObj.doubleValue*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
                MediaPlaybackViewController *inner=weakSelf;if(!inner||inner.playerGeneration!=playerGeneration||sniffResolved||!inner.hiddenSnifferWebView)return;
                [inner.hiddenSnifferWebView evaluateJavaScript:js completionHandler:^(id val,NSError *jsErr){NSString *found=[val isKindOfClass:NSString.class]?val:@"";if(found.length)deliverSniffedURL(found);}];
            });
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(10.0*NSEC_PER_SEC)),dispatch_get_main_queue(),^{MediaPlaybackViewController *inner=weakSelf;if(!inner||inner.playerGeneration!=playerGeneration||sniffResolved||!inner.hiddenSnifferWebView)return;[inner teardownHiddenStreamSniffer];if(!vipResolutionPending)[inner finishNativeStreamSniffFailureForGeneration:playerGeneration];});
    };
    MediaPlaybackSniffFetch *sniffFetcher=[MediaPlaybackSniffFetch new];self.streamSniffTask=sniffFetcher;
    // Hedged sniffing: if HTTP lightweight fetch takes > 800ms, race hidden WKWebView in parallel.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.8*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||owner.playerGeneration!=playerGeneration||sniffResolved||!owner.streamSniffTask)return;
        launchHiddenWebSniffer();
    });
    [sniffFetcher startWithRequest:req completion:^(NSData *data,NSURLResponse *response,NSError *err){
        NSString *extracted=@"";
        if(err){
            dispatch_async(dispatch_get_main_queue(),^{
                MediaPlaybackViewController *owner=weakSelf;
                if(!owner||owner.playerGeneration!=playerGeneration||sniffResolved)return;
                owner.streamSniffTask=nil;
                if(!webSnifferStarted&&!vipResolutionPending)[owner finishNativeStreamSniffFailureForGeneration:playerGeneration];
            });
            return;
        }
        NSString *mime=response.MIMEType.lowercaseString?:@"";
        if([mime hasPrefix:@"video/"]||[mime hasPrefix:@"audio/"]||[mime containsString:@"mpegurl"]||[mime containsString:@"dash+xml"]){
            extracted=response.URL.absoluteString?:raw;
        }
        if(!extracted.length&&data.length){
            NSString *body=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if(!body){NSStringEncoding gbk=CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);body=[[NSString alloc] initWithData:data encoding:gbk];}
            if(body.length){
                extracted=MediaPlaybackExtractNativeStreamFromHTML(body);
            }
        }
        dispatch_async(dispatch_get_main_queue(),^{
            MediaPlaybackViewController *owner=weakSelf;
            if(!owner||owner.playerGeneration!=playerGeneration||sniffResolved)return;
            owner.streamSniffTask=nil;
            if(extracted.length){
                deliverSniffedURL(extracted);
                return;
            }
            launchHiddenWebSniffer();
        });
    }];
}
- (void)finishNativeStreamSniffFailureForGeneration:(NSUInteger)playerGeneration {
    if(playerGeneration!=self.playerGeneration)return;
    if([self tryNextLineForAutomaticFallback:@"web_stream_sniff_failed"])return;
    [self.spinner stopAnimating];
    self.status.text=[self.playbackProtocolCapability isEqualToString:@"experimental"]?@"该线路未解析出可播放媒体 · 协议为实验支持，可能无法播放 · 请重试或切换线路":@"该线路未解析出可播放媒体 · 请重试或切换线路";self.status.accessibilityLabel=self.status.text;
    [self setRetryAvailable:YES];
    [self recordPlaybackAttemptOutcome:@"failed" failureKind:@"web_stream_sniff_failed" httpStatus:0 terminal:YES];
}
- (void)clearCurrentPlayerItem {
    [self clearCurrentPlayerItemPreservingPrefetch:NO];
}
- (void)clearCurrentPlayerItemPreservingPrefetch:(BOOL)preservePrefetch {
    [self teardownHiddenStreamSniffer];
    self.playerGeneration++;
    if(!preservePrefetch){self.prefetchGeneration++;[self.prefetchClient cancel];self.prefetchInFlight=NO;self.promotedPrefetchCompletion=nil;}
    AVPlayerItem *oldItem=self.player.currentItem;
    [self.player pause];self.playerController.player=nil;
    [self stopObservingCurrentPlayback];
    [oldItem cancelPendingSeeks];[oldItem.asset cancelLoading];
    [self.player replaceCurrentItemWithPlayerItem:nil];
    [self.subtitleOverlay clearSubtitles];
    [self teardownCicadaAdapter];self.hasVideoTrack=NO;self.confirmedAudioOnly=NO;self.videoFrameReady=NO;
}
- (void)updateEpisodeTitle {
    NSArray *episodes=self.episodes;NSDictionary *episode=self.episodeIndex>=0&&self.episodeIndex<episodes.count?episodes[self.episodeIndex]:nil;
    NSString *name=[episode[@"name"] isKindOfClass:NSString.class]?episode[@"name"]:@"";name=[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *spokenNumber=MediaPlaybackEpisodeNumber(name);NSString *number=spokenNumber.length?[NSString stringWithFormat:@"第 %@ 集",spokenNumber]:((episodes.count&&self.episodeIndex>=0)?[NSString stringWithFormat:@"第 %ld 集",(long)self.episodeIndex+1]:(self.episodeIndex<0?@"请选择分集":@"当前分集"));
    NSString *title=name.length&&!MediaPlaybackEpisodeNamesMatch(name,number)?[NSString stringWithFormat:@"%@ · %@",number,name]:number;
    NSString *visibleTitle=[NSString stringWithFormat:@"正在播放 · %@",title];
    self.episodeTitle.text=visibleTitle;self.episodeTitle.accessibilityLabel=visibleTitle;
    self.inlineNowPlayingLabel.text=visibleTitle;self.inlineNowPlayingPill.accessibilityLabel=visibleTitle;self.inlineNowPlayingPill.hidden=!self.floatingInlineSurfaceInstalled;self.inlineNowPlayingPill.alpha=0.0;
    // Keep the selected episode visible in both the playback bar and the
    // navigation title; the series title alone is ambiguous during playback.
    self.title=title;
    NSString *line=self.lineIndex>=0&&self.lineIndex<self.lines.count?([self.lines[self.lineIndex][@"name"] isKindOfClass:NSString.class]?self.lines[self.lineIndex][@"name"]:@""):@"";
    NSString *label=line.length?[NSString stringWithFormat:@"选集 · %@ · %lu 集",line,(unsigned long)episodes.count]:@"选集";
    [self.episodeButton setTitle:label forState:UIControlStateNormal];self.episodeButton.enabled=episodes.count>0;self.episodeButton.alpha=episodes.count?1.0:0.55;self.nextEpisodeButton.hidden=(self.episodeIndex+1>=(NSInteger)episodes.count);[self updateSkipButtonForCurrentPosition];
    NSMutableDictionary *updatedContext=[self.context mutableCopy]?:[NSMutableDictionary dictionary];updatedContext[@"lineIndex"]=@(self.lineIndex);updatedContext[@"episodeIndex"]=@(self.episodeIndex);
    NSDictionary *selectedLine=self.lineIndex>=0&&self.lineIndex<self.lines.count?self.lines[self.lineIndex]:@{};updatedContext[@"lineID"]=[selectedLine[@"id"] description]?:@"";updatedContext[@"episodeID"]=[episode[@"id"] description]?:@"";updatedContext[@"episodeName"]=name?:@"";self.context=updatedContext;
    [self updateNowPlayingInfoCenter];
    if(self.onEpisodeSelectionChanged)self.onEpisodeSelectionChanged(self.context);
}
- (void)openEpisodeSelection {
    if(!self.lines.count)return;
    self.generation++;[self.client cancel];[self.hedgedClient cancel];self.hedgedClient=nil;self.prefetchGeneration++;[self.prefetchClient cancel];self.prefetchInFlight=NO;self.promotedPrefetchCompletion=nil;[self teardownHiddenStreamSniffer];if(self.resolving){self.resolving=NO;[self.spinner stopAnimating];self.status.text=@"解析已取消 · 请选择分集";self.status.accessibilityLabel=self.status.text;}
    MediaEpisodeSelectionViewController *page=[MediaEpisodeSelectionViewController new];page.item=self.context[@"item"]?:@{};page.source=self.context[@"source"]?:@{};page.provider=self.context[@"provider"]?:@"";page.detail=self.context[@"detail"]?:@{};page.correlationID=self.diagnosticTraceID;page.parserID=MediaPlaybackSelectedParserID(self.context);page.selectedLineIndex=self.lineIndex;page.selectedEpisodeIndex=self.episodeIndex;page.selectedSeasonIndex=MAX(0,[self.context[@"seasonIndex"] integerValue]);page.selectionUpdatesPlayer=YES;page.client=MediaPlaybackClientForSource(page.source);
    __weak typeof(self) weakSelf=self;page.onSelectEpisode=^(NSDictionary *result,NSDictionary *context){MediaPlaybackViewController *owner=weakSelf;if(!owner)return;[owner persistPlaybackProgress];owner.generation++;[owner.client cancel];[owner.hedgedClient cancel];owner.hedgedClient=nil;owner.prefetchGeneration++;[owner.prefetchClient cancel];owner.prefetchInFlight=NO;owner.promotedPrefetchCompletion=nil;owner.resolving=NO;owner.stallRecoveryAttempts=0;owner.basePlaybackHeaders=nil;owner.playbackWantsPlayback=YES;owner.ignorePausedTimeControlUntilPlaying=YES;owner.context=context;owner.lineIndex=[context[@"lineIndex"] integerValue];owner.episodeIndex=[context[@"episodeIndex"] integerValue];owner.pendingEpisodeResult=result;owner.pendingEpisodeGeneration=owner.generation;owner.attemptedRoutes=0;[owner resetAutomaticFallbackLines];[owner buildLines];if(owner.lineIndex<0||owner.lineIndex>=owner.lines.count)owner.lineIndex=0;if(owner.episodeIndex<0||owner.episodeIndex>=owner.episodes.count)owner.episodeIndex=0;[owner updateEpisodeTitle];};page.onPlaybackReturn=^{MediaPlaybackViewController *owner=weakSelf;if(owner)[owner resumeAfterVisibilityChange];};
    [self.navigationController pushViewController:page animated:YES];
}
- (void)playResult:(NSDictionary *)result {
    if(![result isKindOfClass:NSDictionary.class])return;
    NSString *previousURL=[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@"";
    NSString *incomingURL=[result[@"url"] isKindOfClass:NSString.class]?result[@"url"]:@"";
    if(![incomingURL isEqualToString:previousURL]){self.attemptedRoutes=0;[self.hedgedClient cancel];self.mpvFallbackReason=nil;self.hedgedClient=nil;self.hedgedEpisodeResult=nil;self.hedgedLineIndex=-1;self.hedgedEpisodeIndex=-1;self.hedgedAt=0;}
    self.result=[result copy];
    if(!self.playbackWantsPlayback||self.playbackSuspendedForVisibility){self.resolving=NO;[self clearCurrentPlayerItem];[self.spinner stopAnimating];self.status.text=self.playbackSuspendedForVisibility?@"媒体已准备 · 页面暂不可见，等待播放命令":@"媒体已准备 · 当前暂停";self.status.accessibilityLabel=self.status.text;[self updateNowPlayingInfoCenter];return;}
    // 新解析结果（URL 变化）开始时清零回退链状态；同 URL 重放不复位，
    // 由 resolveAndPlay / 画质切换 / 分集选择处的显式复位负责。
    NSString *decodeModePref=[[NSUserDefaults standardUserDefaults] stringForKey:@"cctv.mediaDecodeMode.v1"]?:@"auto";
    BOOL forceSoftDecode=[decodeModePref isEqualToString:@"cicada_soft"]||[result[@"preferSoftwareDecode"] boolValue];
    [self teardownHiddenStreamSniffer];
    self.cicadaAdapterSoftwareDecodeFallbackAttempted=forceSoftDecode;self.resolving=NO;self.awaitingWebPlaybackReturn=NO;[self clearCurrentPlayerItem];NSUInteger playerGeneration=self.playerGeneration;self.videoTrackInspectionStarted=NO;self.lastPersistedPosition=0;if(!self.embeddedMode)self.throughputLabel.text=@"  测速中  ";
    self.progressEvidence=(HostPlaybackProgress){0};self.progressMilestone=0;self.progressSummaryRecorded=NO;self.diagnosticStallCount=0;self.cicadaWasLoading=NO;self.hasReportedPlaying=NO;self.playbackAttemptID=NSUUID.UUID.UUIDString.lowercaseString;self.terminalPlaybackOutcomeRecorded=NO;self.playbackFailureRecorded=NO;self.result=result;
    NSString *raw=[result[@"url"] isKindOfClass:NSString.class]?result[@"url"]:@"";NSURL *url=[NSURL URLWithString:raw];NSURL *sourceURL=MediaPlaybackOriginalSourceURL(result);NSString *serviceID=[self.context[@"source"][@"id"] isKindOfClass:NSString.class]?self.context[@"source"][@"id"]:@"";
    MediaProtocolCapabilityStatus protocolStatus=MediaProtocolCapabilityStatusForURL(sourceURL?:url);
    self.playbackProtocolCapability=MediaProtocolCapabilityStatusName(protocolStatus);
    NSMutableDictionary *protocolFields=[@{@"protocol_capability":self.playbackProtocolCapability, @"playback_attempt_id":self.playbackAttemptID?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];
    NSString *protocolName=MediaProtocolIdentifierForURL(sourceURL?:url);if(protocolName.length)protocolFields[@"protocol"]=protocolName;
    [RuntimeDiagnostics.shared recordEvent:@"protocol_capability" category:@"playback" fields:protocolFields];
    if(protocolStatus==MediaProtocolCapabilityStatusExperimental&&!self.experimentalProtocolNoticeShown){self.experimentalProtocolNoticeShown=YES;NSUInteger noticeGeneration=self.playerGeneration;dispatch_async(dispatch_get_main_queue(),^{if(!self.view.window||self.isBeingDismissed||noticeGeneration!=self.playerGeneration)return;NSString *statusBeforeNotice=self.status.text?:@"";self.status.text=@"该协议为实验支持，可能无法播放";self.status.accessibilityLabel=self.status.text;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(3*NSEC_PER_SEC)),dispatch_get_main_queue(),^{if(noticeGeneration==self.playerGeneration&&[self.status.text isEqualToString:@"该协议为实验支持，可能无法播放"]){self.status.text=statusBeforeNotice;self.status.accessibilityLabel=statusBeforeNotice;}});});}
    NSMutableDictionary *attemptFields=[@{@"playback_attempt_id":self.playbackAttemptID, @"protocol_capability":self.playbackProtocolCapability?:@"unknown", @"active_playback_attempt_id":self.playbackAttemptID, @"active_playback_service_id":serviceID, @"active_playback_source_host":sourceURL.host.lowercaseString?:@"", @"active_playback_outcome":@"in_progress", @"last_playback_attempt_id":self.playbackAttemptID, @"last_playback_outcome":@"in_progress", @"last_playback_source_host":sourceURL.host.lowercaseString?:@"", @"last_playback_failure_kind":@"", @"last_playback_http_status":@0, @"last_playback_line_index":@(self.lineIndex), @"last_playback_episode_index":@(self.episodeIndex)} mutableCopy];
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"playback_attempt_started" fields:attemptFields];
    BOOL trustedLocal=[self.context[@"localMedia"] boolValue]&&url.isFileURL&&[LocalMediaStore.shared isTrustedLocalMediaURL:url];
    if(!url||raw.length>8192||(!trustedLocal&&((![MediaCapabilityNetworkTransports() containsObject:url.scheme.lowercaseString]&&!MediaCapabilityIsStreamURL(url))||!url.host.length))||url.user.length||url.password.length||[raw rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound){[self.spinner stopAnimating];NSMutableDictionary *fields=[@{@"reason":@"invalid_media_url", @"failure_kind":@"invalid_media_url", @"playback_attempt_id":self.playbackAttemptID, @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(sourceURL)];[RuntimeDiagnostics.shared recordEvent:@"episode_playback_rejected" category:@"playback" fields:fields];[self recordPlaybackAttemptOutcome:@"rejected" failureKind:@"invalid_media_url" httpStatus:0 terminal:YES];self.status.text=@"播放地址无效，或使用了当前不支持的协议";self.status.accessibilityLabel=self.status.text;[self setRetryAvailable:YES];return;}
    if(trustedLocal&&[url startAccessingSecurityScopedResource]){NSURL *prev=objc_getAssociatedObject(self,@"cctv.scopedURL");if(prev&&![prev isEqual:url])[prev stopAccessingSecurityScopedResource];objc_setAssociatedObject(self,@"cctv.scopedURL",url,OBJC_ASSOCIATION_RETAIN_NONATOMIC);}
    if(!self.basePlaybackHeaders)self.basePlaybackHeaders=[result[@"baseHeaders"] isKindOfClass:NSDictionary.class]?result[@"baseHeaders"]:MediaPlaybackHeadersFromResult(result);self.selectedAlternateIndex=[result[@"selectedAlternateIndex"] isKindOfClass:NSNumber.class]?[result[@"selectedAlternateIndex"] integerValue]:-1;[self buildQualityButtons];self.resumeEntry=[MediaPlaybackStateStore historyEntryForContext:self.context?:@{} lineIndex:self.lineIndex episodeIndex:self.episodeIndex];self.pendingPlaybackResumeEntry=nil;self.resumePromptPending=NO;self.resumePromptShown=NO;
    NSNumber *qualityPosition=self.pendingQualitySeekTime;self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=qualityPosition;if(!qualityPosition)self.pendingQualityRestorePlaybackState=NO;
    BOOL autoAdvancing=self.isAutoAdvancingEpisode;self.isAutoAdvancingEpisode=NO;
    NSTimeInterval savedPosition=[self.resumeEntry[@"position"] doubleValue],savedDuration=[self.resumeEntry[@"duration"] doubleValue];BOOL hasResume=self.resumeEntry&&![self.resumeEntry[@"completed"] boolValue]&&savedPosition>=15&&(!isfinite(savedDuration)||savedDuration<=0||savedPosition<savedDuration-10);
    if(!qualityPosition&&hasResume&&!autoAdvancing&&UIApplication.sharedApplication.applicationState==UIApplicationStateActive){self.pendingPlaybackResumeEntry=self.resumeEntry;self.resumePromptPending=YES;self.pendingPlaybackSeekTime=nil;}
    MediaDescriptor *descriptor=[[MediaDescriptor alloc] initWithResult:result];
    if([descriptor.capabilityStatus isEqual:@"unsupported"]){[self.spinner stopAnimating];NSString *codec=[result[@"videoCodec"] isKindOfClass:NSString.class]?[result[@"videoCodec"] uppercaseString]:@"";NSString *specific=[result[@"capabilityReasonMessage"] isKindOfClass:NSString.class]?result[@"capabilityReasonMessage"]:@"";if(specific.length)self.status.text=specific;else if([descriptor.capabilityReason isEqual:@"unsupported_container"])self.status.text=@"当前播放器不支持此容器 · 请切换线路或格式";else if([descriptor.capabilityReason isEqual:@"unsupported_video_codec"])self.status.text=codec.length?[NSString stringWithFormat:@"当前播放器不支持 %@ 视频编码 · 请切换线路",codec]:@"当前播放器不支持此视频编码 · 请切换线路";else if([descriptor.capabilityReason isEqual:@"unsupported_transport"])self.status.text=[NSString stringWithFormat:@"当前播放器不支持 %@ 播放协议",descriptor.transport.uppercaseString];else self.status.text=@"当前播放器不支持此媒体格式";self.status.accessibilityLabel=self.status.text;[self setRetryAvailable:YES];return;}
    MediaPlaybackDecodeRoute initialRoute=[self.playbackSession nextRouteForResult:result];
    if(initialRoute==MediaPlaybackDecodeRouteNone){if([PlaybackCoordinator shared].currentSession==(id<PlaybackSession>)self)[[PlaybackCoordinator shared] releaseSession:(id<PlaybackSession>)self];[self showTerminalPlaybackFailureWithStatus:@"该资源没有可用的播放方式 · 可切换线路" outcome:@"rejected" failureKind:@"no_playback_route"];return;}
    if(initialRoute==MediaPlaybackDecodeRouteWebView){
        if(self.onPlaybackWillStart)self.onPlaybackWillStart();
        [[PlaybackCoordinator shared] acquireSession:(id<PlaybackSession>)self];
        if(self.presentedViewController){[[PlaybackCoordinator shared] releaseSession:(id<PlaybackSession>)self];self.status.text=@"已有页面正在显示 · 请关闭后重试";[self setRetryAvailable:YES];return;}
        [self openWebPlaybackFallback];
        return;
    }
    if(self.onPlaybackWillStart)self.onPlaybackWillStart();
    [[PlaybackCoordinator shared] acquireSession:(id<PlaybackSession>)self];
    [RuntimeDiagnostics.shared recordEvent:@"playback_owner_acquired" category:@"playback" fields:@{@"owner":@"vod",@"engine":MediaPlaybackDecodeRouteName(initialRoute),@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"service_id":serviceID,@"correlation_id":self.diagnosticTraceID?:@""}];

    if(initialRoute==MediaPlaybackDecodeRouteCicadaPlayer||initialRoute==MediaPlaybackDecodeRouteMPV){[self startCicadaPlaybackWithResult:result route:initialRoute url:url sourceURL:sourceURL playerGeneration:playerGeneration];return;}
    if (([decodeModePref isEqualToString:@"auto"] || [decodeModePref isEqualToString:@"mpv"]) && !(self.attemptedRoutes & MediaPlaybackDecodeRouteAttemptedMPV) && !self.mpvFallbackReason.length) {
        NSString *skipReason = [self diagnoseMPVUnavailableReason];
        self.mpvFallbackReason = skipReason;
        [RuntimeDiagnostics.shared recordEvent:@"mpv_route_skipped" category:@"playback" fields:@{@"reason":skipReason,@"decode_mode":decodeModePref,@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"correlation_id":self.diagnosticTraceID?:@""}];
    }
    self.attemptedRoutes|=MediaPlaybackDecodeRouteAttemptedAVPlayer;
    NSMutableDictionary *handoffFields=[@{@"player":@"avplayer", @"playback_attempt_id":self.playbackAttemptID?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];[handoffFields addEntriesFromDictionary:MediaPlaybackDiagnosticHeaderFields(MediaPlaybackHeadersFromResult(result))];[handoffFields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(sourceURL)];[RuntimeDiagnostics.shared recordEvent:@"episode_player_handoff" category:@"playback" fields:handoffFields];
    self.hasDiagnosticTimeControlStatus=NO;self.playbackStartedAt=CACurrentMediaTime();self.status.text=@"正在载入媒体…";self.status.accessibilityLabel=self.status.text;[self.spinner startAnimating];[self setRetryAvailable:NO];
    NSDictionary *requestHeaders=MediaPlaybackAVAssetHeaders(result,url);
    AVURLAsset *asset=[self consumePrefetchedAssetForURL:url headers:requestHeaders];
    BOOL preparedAssetReused=asset!=nil;
    if(!asset)asset=[self assetForPlaybackURL:url headers:requestHeaders];
    [RuntimeDiagnostics.shared recordEvent:@"playback_asset_selected" category:@"playback" fields:@{@"prepared_asset_reused":@(preparedAssetReused),@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@""}];
    self.startupBufferKickUsed=NO;
    [asset.resourceLoader setDelegate:self queue:dispatch_get_main_queue()];
    AVPlayerItem *item=[AVPlayerItem playerItemWithAsset:asset];
    item.audioTimePitchAlgorithm=AVAudioTimePitchAlgorithmSpectral;
    item.canUseNetworkResourcesForLiveStreamingWhilePaused=YES;
    BOOL fastStartup=HostFastStreamStart();
    item.preferredForwardBufferDuration=MediaPlaybackForwardBuffer(NO,fastStartup,[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"],0,[self playbackBufferConstrained]);
    // 默认清晰度只约束多码率 HLS 的自适应选线：单文件 MP4 只有一个码率，不受影响；央视直播走 SDK，不走这里。
    NSString *preferredQuality=[[NSUserDefaults standardUserDefaults] stringForKey:@"cctv.mediaPreferredQuality.v1"]?:@"auto";
    if([preferredQuality isEqual:@"smooth"])item.preferredPeakBitRate=1500000;
    else if([preferredQuality isEqual:@"hd"])item.preferredPeakBitRate=4000000;
    else if([preferredQuality isEqual:@"uhd"])item.preferredPeakBitRate=8000000;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(playerItemFailed:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:item];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(playerItemStalled:) name:AVPlayerItemPlaybackStalledNotification object:item];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(playerItemEnded:) name:AVPlayerItemDidPlayToEndTimeNotification object:item];
    [self activateBackgroundAudioSessionIfNeeded];
    if(!self.player){self.player=[AVPlayer playerWithPlayerItem:item];[self.player addObserver:self forKeyPath:@"timeControlStatus" options:NSKeyValueObservingOptionInitial|NSKeyValueObservingOptionNew context:CCTVPlayerTimeControlContext];self.observingPlayer=YES;}else[self.player replaceCurrentItemWithPlayerItem:item];
    if(@available(iOS 15.0,*))self.player.audiovisualBackgroundPlaybackPolicy=AVPlayerAudiovisualBackgroundPlaybackPolicyContinuesIfPossible;
    self.observedItem=item;[item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionInitial|NSKeyValueObservingOptionNew context:CCTVPlayerItemStatusContext];self.player.automaticallyWaitsToMinimizeStalling=!fastStartup;MediaPlaybackSetDefaultRate(self.player,(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0));self.playerController.videoGravity=[NSUserDefaults.standardUserDefaults stringForKey:@"cctv.mediaVideoGravity"]?:AVLayerVideoGravityResizeAspect;BOOL attachViewPlayer=(UIApplication.sharedApplication.applicationState!=UIApplicationStateBackground||self.pictureInPictureActive);self.playerController.player=attachViewPlayer?self.player:nil;self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];[self loadExternalSubtitlesForResult:result headers:requestHeaders];[self updateEstimatedThroughput];[self installProgressObserverIfNeeded];[self updateEpisodeTitle];
    __weak typeof(self) weakSelf=self;dispatch_async(dispatch_get_main_queue(),^{MediaPlaybackViewController *owner=weakSelf;if(owner&&playerGeneration==owner.playerGeneration)[owner observePlayerLayerIfAvailable];});
    if(!self.resumePromptPending&&!self.pendingPlaybackSeekTime){if(!self.playbackSuspendedForVisibility&&self.playbackWantsPlayback)[self.player play];}[self watchAVPlayerFirstFrameForItem:item generation:playerGeneration url:url sourceURL:sourceURL];
}

- (void)watchAVPlayerFirstFrameForItem:(AVPlayerItem *)item generation:(NSUInteger)playerGeneration url:(NSURL *)url sourceURL:(NSURL *)sourceURL {
    [self.avFirstFrameTimer invalidate];self.avFirstFrameLastCheck=CACurrentMediaTime();self.avFirstFrameActiveWait=0;
    NSTimeInterval timeout=[sourceURL.scheme.lowercaseString isEqualToString:@"cenc"]?45:14;
    BOOL isCENCStream=[sourceURL.scheme.lowercaseString isEqualToString:@"cenc"];
    __weak typeof(self) weakSelf=self;
    self.avFirstFrameTimer=[NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer){
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||playerGeneration!=owner.playerGeneration||item!=owner.observedItem||item!=owner.player.currentItem||owner.videoFrameReady||owner.confirmedAudioOnly||item.status==AVPlayerItemStatusFailed){[timer invalidate];if(owner.avFirstFrameTimer==timer)owner.avFirstFrameTimer=nil;return;}
        CFTimeInterval now=CACurrentMediaTime(),delta=MAX(0,now-owner.avFirstFrameLastCheck);owner.avFirstFrameLastCheck=now;
        // A user deciding whether to resume, a seek, or an intentional pause does
        // not consume the startup budget. The same timer continues after resume.
        if(owner.playbackSuspendedForVisibility||owner.resumePromptPending||owner.pendingPlaybackSeekTime||owner.player.timeControlStatus==AVPlayerTimeControlStatusPaused||![owner isApplicationActiveForAVFirstFrameWatchdog])return;
        owner.avFirstFrameActiveWait+=MIN(delta,2.0);
        // Three-tier fast failover state machine:
        // Tier 1 (3.5s): explicit HTTP >=400 error in errorLog or zero bytes after 4.5s
        // Tier 2 (7.5s): audio position advancing (>=0.8s) with no video frame rendered (unsupported video profile)
        // Tier 3 (20.0s / 45.0s CENC): full slow-network grace ceiling
        AVPlayerItemErrorLogEvent *lastNetErr=item.errorLog.events.lastObject;
        AVPlayerItemAccessLogEvent *lastAccEv=item.accessLog.events.lastObject;
        long long bytesTransferred=lastAccEv?lastAccEv.numberOfBytesTransferred:0;
        double curPos=CMTimeGetSeconds(owner.player.currentTime);
        BOOL tier1DeadLink=!isCENCStream&&owner.avFirstFrameActiveWait>=3.5&&(lastNetErr.errorStatusCode>=400||(owner.avFirstFrameActiveWait>=4.5&&item.status==AVPlayerItemStatusUnknown&&bytesTransferred<=0&&lastNetErr!=nil));
        BOOL tier2AudioOnlyVideoStuck=!isCENCStream&&owner.avFirstFrameActiveWait>=7.5&&item.status==AVPlayerItemStatusReadyToPlay&&isfinite(curPos)&&curPos>=0.8&&!owner.videoFrameReady&&!owner.confirmedAudioOnly;
        if(!tier1DeadLink&&!tier2AudioOnlyVideoStuck&&owner.avFirstFrameActiveWait<timeout)return;
        [timer invalidate];owner.avFirstFrameTimer=nil;
        NSTimeInterval position=CMTimeGetSeconds(owner.player.currentTime);NSMutableDictionary *fields=[@{@"player":@"AVPlayer", @"playback_attempt_id":owner.playbackAttemptID?:@"", @"elapsed_ms":@(MAX(0,(NSInteger)((CACurrentMediaTime()-owner.playbackStartedAt)*1000))), @"line_index":@(owner.lineIndex), @"episode_index":@(owner.episodeIndex), @"correlation_id":owner.diagnosticTraceID?:@"", @"time_control_status":@(owner.player.timeControlStatus), @"playback_position_seconds":@(isfinite(position)&&position>0?position:0), @"video_track_state":owner.hasVideoTrack?@"confirmed_video":@"unknown", @"video_layer_ready_for_display":@(owner.videoLayer.readyForDisplay), @"video_layer_width":@(MAX(0,(NSInteger)llround(owner.videoLayer.bounds.size.width))), @"video_layer_height":@(MAX(0,(NSInteger)llround(owner.videoLayer.bounds.size.height)))} mutableCopy];fields[@"controller_ready_for_display"]=@(owner.playerController.readyForDisplay);fields[@"controller_player_attached"]=@(owner.playerController.player==owner.player);fields[@"controller_view_in_window"]=@(owner.playerController.isViewLoaded&&owner.playerController.view.window!=nil);fields[@"controller_view_width"]=@(CGRectGetWidth(owner.playerController.view.bounds));fields[@"controller_view_height"]=@(CGRectGetHeight(owner.playerController.view.bounds));fields[@"controller_video_width"]=@(CGRectGetWidth(owner.playerController.videoBounds));fields[@"controller_video_height"]=@(CGRectGetHeight(owner.playerController.videoBounds));fields[@"embedded_mode"]=@(owner.embeddedMode);fields[@"wait_reason"]=owner.player.reasonForWaitingToPlay?:@"";[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(owner.result))];MediaPlaybackAddAccessLogFields(fields,item);[RuntimeDiagnostics.shared recordEvent:@"playback_video_frame_timeout" category:@"playback" fields:fields];[owner recordPlaybackAttemptOutcome:@"first_frame_timeout" failureKind:@"first_frame_timeout" httpStatus:0 terminal:NO];if([owner.playbackSession peekNextRouteForResult:owner.result]==MediaPlaybackDecodeRouteCicadaPlayer||[owner.playbackSession peekNextRouteForResult:owner.result]==MediaPlaybackDecodeRouteMPV){if(tier2AudioOnlyVideoStuck&&isfinite(curPos)&&curPos>1.0&&!owner.pendingPlaybackSeekTime)owner.pendingPlaybackSeekTime=@(curPos);[owner clearCurrentPlayerItem];owner.playbackFailureRecorded=NO;owner.terminalPlaybackOutcomeRecorded=NO;[owner startCicadaPlaybackWithResult:owner.result route:[owner.playbackSession peekNextRouteForResult:owner.result] url:url sourceURL:sourceURL playerGeneration:owner.playerGeneration];return;}if([owner tryNextLineForAutomaticFallback:@"first_frame_timeout"])return;[owner.spinner stopAnimating];owner.status.text=[owner.playbackProtocolCapability isEqualToString:@"experimental"]?@"播放器尚未显示画面 · 该协议为实验支持，可能无法播放 · 可重试或手动切换线路":@"播放器尚未显示画面 · 可重试或手动切换线路";owner.status.accessibilityLabel=owner.status.text;[owner setRetryAvailable:YES];
    }];
    self.avFirstFrameTimer.tolerance=0.2;
    [NSRunLoop.mainRunLoop addTimer:self.avFirstFrameTimer forMode:NSRunLoopCommonModes];
}
- (BOOL)isApplicationActiveForAVFirstFrameWatchdog {return UIApplication.sharedApplication.applicationState==UIApplicationStateActive;}

- (void)startCicadaPlaybackWithResult:(NSDictionary *)result route:(MediaPlaybackDecodeRoute)route url:(NSURL *)url sourceURL:(NSURL *)sourceURL playerGeneration:(NSUInteger)playerGeneration {
    if(self.playbackSuspendedForVisibility)return;BOOL useMPV=(route==MediaPlaybackDecodeRouteMPV);
    // 工厂只建已决定的 route：不重读偏好、不重选核；MPV 被禁用时协调器工厂返回 nil（fail-closed）。
    [HostPictureInPictureCoordinator clearPendingPiPAfterSwitchForOwner:self];self.attemptedRoutes|=(useMPV?MediaPlaybackDecodeRouteAttemptedMPV:MediaPlaybackDecodeRouteAttemptedCicadaPlayer);
    BOOL isCENCDirect=[sourceURL.scheme.lowercaseString isEqualToString:@"cenc"];
    BOOL urlIsLoopback=[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:(url.host.lowercaseString?:@"")];
    BOOL relayBypassed=isCENCDirect||!urlIsLoopback||[result[@"dashRemuxed"] boolValue];
    NSString *relayBypassReason=isCENCDirect?@"cenc_direct_source":([result[@"dashRemuxed"] boolValue]?@"dash_remux_bypass":(urlIsLoopback?@"none":@"direct_http_source"));
    NSMutableDictionary *handoffFields=[@{@"player":MediaPlaybackDecodeRouteName(route), @"playback_attempt_id":self.playbackAttemptID?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@"", @"relay_bypassed":@(relayBypassed), @"relay_bypass_reason":relayBypassReason} mutableCopy];
    [handoffFields addEntriesFromDictionary:MediaPlaybackDiagnosticHeaderFields(MediaPlaybackHeadersFromResult(result))];
    [handoffFields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(sourceURL)];
    [RuntimeDiagnostics.shared recordEvent:@"episode_player_handoff" category:@"playback" fields:handoffFields];
    self.hasDiagnosticTimeControlStatus=NO;self.playbackStartedAt=CACurrentMediaTime();
    self.status.text=self.cicadaAdapterSoftwareDecodeFallbackAttempted?[NSString stringWithFormat:@"正在使用 %@ 软解码 (cc) 载入媒体…",useMPV?@"MPV":@"CicadaPlayer"]:[NSString stringWithFormat:@"正在使用 %@ 载入媒体…",useMPV?@"MPV":@"CicadaPlayer"];self.status.accessibilityLabel=self.status.text;
    [self.spinner startAnimating];[self setRetryAvailable:NO];
    NSTimeInterval timeout=[[NSUserDefaults standardUserDefaults] objectForKey:@"cctv.networkTimeout.v1"]?[[NSUserDefaults standardUserDefaults] doubleForKey:@"cctv.networkTimeout.v1"]:20;
    NSDictionary *requestHeaders=MediaPlaybackHeadersFromResult(@{
        @"headers":self.basePlaybackHeaders?:@{},
        @"header":result[@"baseHeaders"]?:@{},
        @"customHeaders":MediaPlaybackHeadersFromResult(result)});
    NSURL *effectiveURL=url;
    NSString *urlHost=url.host.lowercaseString?:@"";
    BOOL isLoopbackRelay=[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:urlHost]&&sourceURL&&[@[@"http",@"https"] containsObject:sourceURL.scheme.lowercaseString]&&![sourceURL.absoluteString isEqualToString:url.absoluteString];
    // Only the explicit clear-DASH remux bridge may be bypassed. Other local
    // URLs implement headers, cookies, key handling or disguised segment repair.
    if(isLoopbackRelay&&[result[@"dashRemuxed"] boolValue])effectiveURL=sourceURL;
    requestHeaders=MediaPlaybackHeadersScopedToURL(requestHeaders,sourceURL?:url,effectiveURL);
    BOOL isEffectiveLoopback=[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:(effectiveURL.host.lowercaseString?:@"")];
    if(isEffectiveLoopback){NSString *tok=PyHostControlToken();if(tok.length){NSMutableDictionary *mut=[requestHeaders mutableCopy]?:[NSMutableDictionary dictionary];mut[@"X-CCTVHost-Token"]=tok;requestHeaders=mut.copy;}}
    else if([@[@"http",@"https"] containsObject:(effectiveURL.scheme.lowercaseString?:@"")]){
        BOOL hasUA=NO;for(NSString *k in requestHeaders){if([k isKindOfClass:NSString.class]&&[[k lowercaseString] isEqualToString:@"user-agent"]){hasUA=YES;break;}}
        if(!hasUA){NSMutableDictionary *mut=[requestHeaders mutableCopy]?:[NSMutableDictionary dictionary];mut[@"User-Agent"]=@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";requestHeaders=mut.copy;}
    }
    id<CCTVPlaybackEngine> engine=[HostLivePlayerCoordinator engineForRoute:route url:effectiveURL headers:requestHeaders networkTimeout:timeout liveStreamHint:[result[@"isLive"] boolValue]];
    if([(id)engine isKindOfClass:MediaPlaybackMPVAdapter.class])((MediaPlaybackMPVAdapter *)engine).hlsHint=HostHLSHint(result);
    if(!engine){
        if(useMPV){
            NSString *reason=[self diagnoseMPVUnavailableReason];
            self.mpvFallbackReason=reason;
            [RuntimeDiagnostics.shared recordEvent:@"mpv_engine_unavailable" category:@"playback" fields:@{@"reason":reason,@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"correlation_id":self.diagnosticTraceID?:@""}];
        }
        MediaPlaybackDecodeRoute nextRoute=[self.playbackSession nextRouteForResult:result];
        if(nextRoute==MediaPlaybackDecodeRouteAVPlayer){NSMutableDictionary *avCandidate=[result mutableCopy]?:[NSMutableDictionary dictionary];avCandidate[@"playbackEngine"]=@"avplayer";avCandidate[@"requiresWebPlayback"]=@NO;avCandidate[@"parse"]=@0;avCandidate[@"jx"]=@0;[self playResult:avCandidate.copy];return;}
        if(nextRoute==MediaPlaybackDecodeRouteMPV||nextRoute==MediaPlaybackDecodeRouteCicadaPlayer){[self startCicadaPlaybackWithResult:result route:nextRoute url:url sourceURL:sourceURL playerGeneration:playerGeneration];return;}
        if(nextRoute==MediaPlaybackDecodeRouteWebView){[self openWebPlaybackFallback];return;}
        if([self tryNextLineForAutomaticFallback:@"engine_unavailable"])return;
        [self showTerminalPlaybackFailureWithStatus:@"该线路无法启动播放器 · 可切换线路" outcome:@"rejected" failureKind:@"engine_unavailable"];return;
    }
    MediaPlaybackCicadaAdapter *adapter=(MediaPlaybackCicadaAdapter *)engine;
    adapter.delegate=self;self.cicadaAdapter=adapter;self.cicadaPosition=0;self.cicadaDuration=0;
    if([engine isKindOfClass:MediaPlaybackMPVAdapter.class] && ![result[@"isLive"] boolValue] && [@[@"https",@"http"] containsObject:effectiveURL.scheme.lowercaseString] && ([effectiveURL.pathExtension.lowercaseString isEqual:@"m3u8"] || [result[@"format"] isEqual:@"hls"])) { __weak typeof(self) weakPage=self; __weak MediaPlaybackMPVAdapter *weakEngine=(MediaPlaybackMPVAdapter *)engine; ((MediaPlaybackMPVAdapter *)engine).onSlowStartup=^{
        MediaPlaybackViewController *page=weakPage; if(!page||!weakEngine||(id)page.cicadaAdapter!=weakEngine||page.resolving||page.videoFrameReady||![page sessionWantsPlayback]||page.pendingPlaybackSeekTime||page.pendingQualitySeekTime||page.pictureInPictureActive)return;
        [RuntimeDiagnostics.shared recordEvent:@"mpv_slow_startup" category:@"playback" fields:@{@"playback_attempt_id":page.playbackAttemptID?:@"",@"line_index":@(page.lineIndex),@"line_count":@(page.lines.count),@"threshold_ms":@7000}];
        if(page.automaticFallbackTriedLineIndexes.count<=1&&!page.automaticFallbackTriedAlternateIndexes.count)[page tryNextLineForAutomaticFallback:@"hls_no_cache_7s"];
    }; }
    [self mountCicadaRenderView:adapter.playerView inHost:self.videoView];
    [self.playerController.view setHidden:YES];
    [self refreshCicadaControls];
    NSString *gravity=[NSUserDefaults.standardUserDefaults stringForKey:@"cctv.mediaVideoGravity"]?:AVLayerVideoGravityResizeAspect;
    [adapter applyVideoGravity:gravity];
    // 硬解开关：软件解码重试时 cicadaAdapterSoftwareDecodeFallbackAttempted
    // 已置位，prepare 即用软件解码重建（见 advanceFromCicadaFailureWithError:）。
    [self activateBackgroundAudioSessionIfNeeded];[adapter prepareWithHardwareDecoder:!self.cicadaAdapterSoftwareDecodeFallbackAttempted];if(!self.resumePromptPending&&!self.pendingPlaybackSeekTime)[adapter start];[self refreshCicadaControls];[self updateNowPlayingInfoCenter];[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];
    // The adapter owns the first-frame deadline and pauses it with playback.

}
- (void)installCicadaControls {
    self.cicadaControlsBuilder=[[MediaPlaybackCicadaControls alloc] initWithVideoView:self.videoView target:self playPauseAction:@selector(toggleCicadaPlayback) rewindAction:@selector(cicadaRewind) forwardAction:@selector(cicadaForward) fullscreenAction:@selector(toggleCicadaFullscreen) beginScrubAction:@selector(beginCicadaScrubbing) changeScrubAction:@selector(changeCicadaScrubbing) endScrubAction:@selector(endCicadaScrubbing) cancelScrubAction:@selector(cancelCicadaScrubbing)];[self.cicadaControlsBuilder configurePiPTarget:self action:@selector(togglePictureInPicture)];
    __weak typeof(self) weakCtrlSelf=self;
    self.cicadaControlsBuilder.onMenuVisibilityChanged=^(BOOL presented){
        MediaPlaybackViewController *o=weakCtrlSelf;if(!o)return;
        if(!presented){
            if(o.pendingCicadaOptionsMenuRefresh){o.pendingCicadaOptionsMenuRefresh=NO;o.cicadaControlsBuilder.optionsButton.menu=[o.settingsCoordinator playbackOptionsMenu];}
            [o.controlsOverlay rearmAutoHide];
        }
    };
}
- (void)togglePictureInPicture {if(self.pictureInPictureActive&&![HostPictureInPictureCoordinator isPictureInPictureActiveForOwner:self playerController:self.playerController engine:self.cicadaAdapter]){[self showGestureFeedback:@"画中画已开启，请点悬浮窗关闭"];return;}__weak typeof(self) w=self;AVPlayerLayer *layer=(self.player&&!self.cicadaAdapter&&self.playerController.isViewLoaded)?[self playerLayerInLayerTree:self.playerController.view.layer]:nil;[HostPictureInPictureCoordinator togglePictureInPictureForOwner:self playerController:self.playerController avPlayerLayer:layer engine:self.cicadaAdapter currentResult:self.result delegateOwner:self onCicadaFallbackToAVPlayer:^{MediaPlaybackViewController *o=w;if(!o||!o.result)return;double pos=o.cicadaAdapter.currentPosition;if(isfinite(pos)&&pos>0)o.pendingQualitySeekTime=@(pos);NSMutableDictionary *av=[o.result mutableCopy]?:[NSMutableDictionary dictionary];av[@"playbackEngine"]=@"avplayer";av[@"requiresWebPlayback"]=@NO;av[@"parse"]=@0;av[@"jx"]=@0;o.status.text=@"正在切换至系统播放器以开启画中画…";[o playResult:av.copy];} onUnsupportedMessage:^(NSString *msg){MediaPlaybackViewController *o=w;if(!o)return;o.status.text=msg;[o showGestureFeedback:msg];}];}
- (void)toggleControlsOverlay:(UITapGestureRecognizer *)gesture {if(self.cicadaAdapter&&!self.gestureLockActive)[self.controlsOverlay toggle];}
- (void)refreshCicadaControls {
    BOOL active=self.cicadaAdapter!=nil;
    if(!self.controlsOverlay){self.controlsOverlay=[PlaybackOverlayController new];__weak typeof(self) weakSelf=self;
        self.controlsOverlay.onVisibilityChanged=^(BOOL visible){MediaPlaybackViewController *owner=weakSelf;if(owner.cicadaFullscreenHost)return;owner.cicadaControlsBuilder.view.hidden=!visible||!owner.cicadaAdapter||owner.gestureLockActive;};
        self.controlsOverlay.canAutoHide=^BOOL{MediaPlaybackViewController *owner=weakSelf;return owner&&owner.videoFrameReady&&owner.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying&&!owner.cicadaScrubbing&&!owner.resumePromptPending&&!owner.cicadaControlsBuilder.menuPresented;};
    }
    BOOL playingNow=self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying;
    if(!active)[self.controlsOverlay hide];
    else if(playingNow!=self.lastOverlayPlaying||!self.videoFrameReady)[self.controlsOverlay show];
    self.lastOverlayPlaying=playingNow;
    if(!self.cicadaFullscreenHost)self.cicadaControlsBuilder.view.hidden=!active||!self.controlsOverlay.visible||self.gestureLockActive;
    if(!active)return;
    if(!self.cicadaControlsBuilder.menuPresented){if(!self.cicadaFullscreenHost&&self.videoView.subviews.lastObject!=self.gestureFeedbackLabel){[self.videoView bringSubviewToFront:self.cicadaControlsBuilder.view];[self.videoView bringSubviewToFront:self.screenLockButton];[self.videoView bringSubviewToFront:self.gestureFeedbackLabel];}}
    self.cicadaControlsBuilder.view.userInteractionEnabled=!self.gestureLockActive;self.cicadaControlsBuilder.view.alpha=1;
    BOOL ready=self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying||self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePaused||self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStateCompleted;
    BOOL playing=self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying;
    [self.cicadaControlsBuilder.playPauseButton setImage:[UIImage systemImageNamed:playing?@"pause.fill":@"play.fill"] forState:UIControlStateNormal];self.cicadaControlsBuilder.playPauseButton.accessibilityLabel=playing?@"暂停":@"播放";self.cicadaControlsBuilder.playPauseButton.enabled=ready&&!self.resumePromptPending;
    self.cicadaControlsBuilder.fullscreenButton.enabled=self.cicadaFullscreenHost!=nil||[self canEnterCicadaFullscreen];BOOL pipCan=[HostPictureInPictureCoordinator canStartPictureInPictureForPlayerController:self.playerController engine:self.cicadaAdapter currentResult:self.result],pipOn=[HostPictureInPictureCoordinator isPictureInPictureActiveForOwner:self playerController:self.playerController engine:self.cicadaAdapter];self.cicadaControlsBuilder.pipButton.enabled=ready&&pipCan;[self.cicadaControlsBuilder.pipButton setImage:[UIImage systemImageNamed:pipOn?@"pip.exit":@"pip.enter"] forState:UIControlStateNormal];[self.cicadaFullscreenHost updatePiPAvailable:pipCan active:pipOn];
    [self.cicadaFullscreenHost updatePlayingState:playing enabled:ready&&!self.resumePromptPending];
    double duration=self.cicadaAdapter.duration,position=self.cicadaAdapter.currentPosition;if(!isfinite(position)||position<0)position=0;BOOL seekable=ready&&isfinite(duration)&&duration>0;
    self.cicadaControlsBuilder.seekSlider.enabled=seekable;self.cicadaControlsBuilder.rewindButton.enabled=seekable;self.cicadaControlsBuilder.forwardButton.enabled=seekable;
    if(!self.cicadaScrubbing && !self.scrubSeekPending){self.cicadaControlsBuilder.seekSlider.value=seekable?(float)MIN(1,MAX(0,position/duration)):0;self.cicadaControlsBuilder.elapsedLabel.text=[self formatMediaTime:isfinite(position)?MAX(0,position):0];}
    self.cicadaControlsBuilder.durationLabel.text=seekable?[self formatMediaTime:duration]:(ready?@"直播":@"--:--");
    NSString *rateStr=[NSString stringWithFormat:@"%.2g×",self.cicadaAdapter.rate];
    if(![[self.cicadaControlsBuilder.rateButton titleForState:UIControlStateNormal] isEqualToString:rateStr]){[self.cicadaControlsBuilder.rateButton setTitle:rateStr forState:UIControlStateNormal];self.cicadaControlsBuilder.rateButton.accessibilityValue=[NSString stringWithFormat:@"%.2g×",self.cicadaAdapter.rate];}
    if(!self.cicadaControlsBuilder.menuPresented){
        if(!self.cicadaControlsBuilder.rateButton.menu)self.cicadaControlsBuilder.rateButton.menu=[self.settingsCoordinator playbackRateMenu];
        if(!self.cicadaControlsBuilder.optionsButton.menu||self.pendingCicadaOptionsMenuRefresh){self.pendingCicadaOptionsMenuRefresh=NO;self.cicadaControlsBuilder.optionsButton.menu=[self.settingsCoordinator playbackOptionsMenu];}
    }
    self.cicadaControlsBuilder.seekSlider.accessibilityValue=[NSString stringWithFormat:@"%@ / %@",self.cicadaControlsBuilder.elapsedLabel.text,self.cicadaControlsBuilder.durationLabel.text];[self.cicadaControlsBuilder updateBufferProgress:(seekable?(float)MIN(1.0,MAX(0.0,self.cicadaAdapter.bufferedPosition/duration)):0.0f) buffering:self.cicadaAdapter.loading];
}
- (void)toggleCicadaPlayback {
    if(!self.cicadaAdapter||self.gestureLockActive)return;
    self.playbackSuspendedForVisibility=NO;
    if(self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying){self.playbackWantsPlayback=NO;[self pauseActiveEngine];}
    else {self.playbackWantsPlayback=YES;if(self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStateCompleted){id adapter=self.cicadaAdapter;[self seekActiveEngineToTime:0 completion:^(BOOL finished){if(finished&&adapter==self.cicadaAdapter)[self playActiveEngine];}];}else [self playActiveEngine];}
    [self refreshCicadaControls];[self updateNowPlayingInfoCenter];[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];
}
- (void)seekCicadaBy:(NSTimeInterval)delta {if(!self.cicadaAdapter||!self.cicadaControlsBuilder.seekSlider.enabled||self.gestureLockActive)return;double duration=self.cicadaAdapter.duration,target=MIN(duration,MAX(0,self.cicadaAdapter.currentPosition+delta));id adapter=self.cicadaAdapter;[self seekActiveEngineToTime:target completion:^(BOOL finished){if(adapter==self.cicadaAdapter)[self refreshCicadaControls];}];}
- (void)cicadaRewind {[self seekCicadaBy:-10];}
- (void)cicadaForward {[self seekCicadaBy:10];}
- (void)beginCicadaScrubbing {
    if(!self.cicadaControlsBuilder.seekSlider.enabled || self.cicadaScrubbing)return;
    self.scrubRevision++;
    self.scrubSeekPending=NO;
    self.cicadaScrubbing=YES;
}
- (void)changeCicadaScrubbing {
    if(!self.cicadaControlsBuilder.seekSlider.enabled)return;
    if(!self.cicadaScrubbing)[self beginCicadaScrubbing];
    double duration=self.cicadaAdapter.duration;
    if(isfinite(duration)&&duration>0)
        self.cicadaControlsBuilder.elapsedLabel.text=[self formatMediaTime:self.cicadaControlsBuilder.seekSlider.value*duration];
}
- (void)cancelCicadaScrubbing {
    self.scrubRevision++;
    self.scrubSeekPending=NO;
    self.cicadaScrubbing=NO;
    [self refreshCicadaControls];
    [self.controlsOverlay rearmAutoHide];
}
- (void)endCicadaScrubbing {
    if(!self.cicadaScrubbing)return;
    double duration=self.cicadaAdapter.duration;
    double target=self.cicadaControlsBuilder.seekSlider.value*duration;
    if(!self.cicadaAdapter || !isfinite(target) || duration<=0 || !self.cicadaControlsBuilder.seekSlider.enabled){
        [self cancelCicadaScrubbing];
        return;
    }
    self.cicadaScrubbing=NO;
    self.scrubSeekPending=YES;
    id adapter=self.cicadaAdapter;
    NSUInteger generation=self.playerGeneration,revision=self.scrubRevision,intent=self.playbackIntentGeneration;
    [self seekActiveEngineToTime:MIN(duration,MAX(0,target)) completion:^(BOOL finished){
        if(revision!=self.scrubRevision)return;
        self.scrubSeekPending=NO;
        if(generation!=self.playerGeneration || adapter!=self.cicadaAdapter)return;
        // Never undo a pause or visibility change made while the decoder was seeking.
        if(finished && intent==self.playbackIntentGeneration){
            if([self sessionWantsPlayback])[self playActiveEngine];
            else [self pauseActiveEngine];
        }
        [self refreshCicadaControls];
        [self.controlsOverlay rearmAutoHide];
    }];
}
- (void)mountCicadaRenderView:(UIView *)renderView inHost:(UIView *)host {
    if(!renderView||!host){
        [RuntimeDiagnostics.shared recordEvent:@"playback_render_mount_rejected" category:@"playback" fields:@{@"render_view_present":@(renderView!=nil),@"host_present":@(host!=nil)}];
        return;
    }
    [NSLayoutConstraint deactivateConstraints:self.cicadaRenderConstraints?:@[]];
    renderView.translatesAutoresizingMaskIntoConstraints=NO;
    [UIView performWithoutAnimation:^{
        // UIKit reparents the render view directly. Keep the inline container,
        // its constraints and the AVPlayer child controller in place.
        [host insertSubview:renderView atIndex:0];
        self.cicadaRenderConstraints=@[
            [renderView.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
            [renderView.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
            [renderView.topAnchor constraintEqualToAnchor:host.topAnchor],
            [renderView.bottomAnchor constraintEqualToAnchor:host.bottomAnchor]
        ];
        [NSLayoutConstraint activateConstraints:self.cicadaRenderConstraints];
        [host layoutIfNeeded];
    }];
}
- (BOOL)canEnterCicadaFullscreen {
    if(!self.cicadaAdapter||self.cicadaFullscreenHost||self.pendingScreenExit||self.confirmedAudioOnly||self.resumePromptPending)return NO;
    // MPV initializes the Vulkan surface asynchronously. Wait for the first
    // frame before moving it so initialization sees a stable inline size.
    return ![self.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]||self.videoFrameReady;
}
- (void)toggleCicadaFullscreen {
    if(self.cicadaFullscreenHost){
        // The button's label already reads 退出全屏 once the host is up, so a
        // settled tap exits through the same restore path the close button
        // uses. Only the entry window is ignored: a duplicate tap in the same
        // runloop turn as entry (or while UIKit is still presenting) must not
        // dismiss the host right after it opened (1.93 double-tap fix).
        if(self.cicadaFullscreenEntrySettling)return;
        MediaPlaybackFullscreenHost *host=self.cicadaFullscreenHost;
        if(host.isBeingPresented||host.isBeingDismissed)return;
        [self restoreVideoFromCicadaFullscreen];
        return;
    }
    if(![self canEnterCicadaFullscreen])return;
    UIView *renderView=self.cicadaAdapter.playerView;
    UIWindow *window=self.videoView.window;
    if(!window||!renderView||renderView.superview!=self.videoView)return;
    for(UIViewController *owner=self;owner;owner=owner.parentViewController){
        if(owner.presentedViewController||owner.isBeingDismissed||owner.isMovingFromParentViewController)return;
    }

    MediaPlaybackFullscreenHost *host=[MediaPlaybackFullscreenHost new];
    host.modalPresentationStyle=UIModalPresentationOverFullScreen;
    self.cicadaFullscreenHost=host;
    self.cicadaFullscreenEntrySettling=YES;
    NSString *engine=[self.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?@"mpv":@"cicada";
    NSDictionary *diagnosticFields=@{@"player":engine,@"playback_attempt_id":self.playbackAttemptID?:@"",@"embedded":@(self.embeddedMode)};
    __weak typeof(self) weakSelf=self;
    host.onClose=^{[weakSelf restoreVideoFromCicadaFullscreen];};
    host.onTogglePlayPause=^{[weakSelf toggleCicadaPlayback];};host.onTogglePiP=^{[weakSelf togglePictureInPicture];};host.onSeekBy=^(NSTimeInterval d){[weakSelf seekCicadaBy:d];};host.onSeekTo=^(NSTimeInterval t){MediaPlaybackViewController *o=weakSelf;if(o)[o seekActiveEngineToTime:t completion:^(__unused BOOL ok){[o refreshCicadaControls];}];};host.onSetTemporaryRate=^(double r){[weakSelf.cicadaAdapter setRate:(float)r];};host.onRestoreRate=^{double s=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0;[weakSelf.cicadaAdapter setRate:(float)s];};host.onQueryDuration=^NSTimeInterval{return weakSelf.cicadaAdapter.duration;};host.onQueryPosition=^NSTimeInterval{return weakSelf.cicadaAdapter.currentPosition;};[self configureFullscreenHostEnhancements:host];
    [host loadViewIfNeeded];
    host.backdrop=MediaInstallPlaybackBackdrop(host.view,[HostPictureInPictureCoordinator posterURLFromContext:self.context]);
    [self refreshCicadaControls];
    [RuntimeDiagnostics.shared recordEvent:@"playback_fullscreen_enter_requested" category:@"playback" fields:diagnosticFields];
    [self presentViewController:host animated:NO completion:^{
        MediaPlaybackViewController *owner=weakSelf;
        if(owner.cicadaFullscreenHost!=host){
            // A late presentation callback must not unlock a newer fullscreen transition.
            if(host.presentingViewController&&!host.isBeingDismissed)[host dismissViewControllerAnimated:NO completion:nil];
            return;
        }
        if(owner.cicadaAdapter.playerView!=renderView||window!=host.view.window||window!=renderView.window){
            [owner restoreVideoFromCicadaFullscreen];
            return;
        }
        [host attachAspectFitRenderView:renderView aspectRatio:owner.videoAspectRatio discardingConstraints:owner.cicadaRenderConstraints];
        owner.cicadaRenderConstraints=@[];
        [host attachControls:owner.cicadaControlsBuilder];[RuntimeDiagnostics.shared recordEvent:@"playback_fullscreen_attached" category:@"playback" fields:diagnosticFields];
        UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification,host.closeButton);
        if(owner.videoAspectRatio>=1.0)[host requestLandscapeIfPortrait];
        // Entry is settled one runloop turn after attach, so a duplicate tap
        // in the same turn as entry is still ignored above.
        dispatch_async(dispatch_get_main_queue(),^{if(owner&&owner.cicadaFullscreenHost==host)owner.cicadaFullscreenEntrySettling=NO;});
    }];
    // Give UIKit a full presentation transaction to attach the host before
    // treating a missing presenter as a rejected presentation. Accessibility
    // text sizes can make the first layout pass slower than one runloop turn.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(),^{
        MediaPlaybackViewController *owner=weakSelf;
        if(owner&&owner.cicadaFullscreenHost==host&&owner.cicadaFullscreenEntrySettling&&!host.presentingViewController&&!host.isBeingPresented)[owner restoreVideoFromCicadaFullscreen];
    });
}
- (void)restoreVideoFromCicadaFullscreen {
    MediaPlaybackFullscreenHost *host=self.cicadaFullscreenHost;
    if(!host)return;
    host.onClose=nil;
    host.onTogglePlayPause=nil;
    self.cicadaFullscreenHost=nil;
    self.cicadaFullscreenEntrySettling=NO;
    [host detachControlsToContainer:self.videoView];

    UIView *renderView=self.cicadaAdapter.playerView;
    if(renderView&&renderView.superview==host.view)[self mountCicadaRenderView:renderView inHost:self.videoView];
    __weak typeof(self) weakSelf=self;
    dispatch_block_t didClose=^{
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||owner.cicadaFullscreenHost||!owner.videoView.window)return;
        [host restoreOrientationForPresenter:owner];
        UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification,owner.cicadaControlsBuilder.fullscreenButton);
    };
    if(host.presentingViewController&&!host.isBeingPresented&&!host.isBeingDismissed){
        [host dismissViewControllerAnimated:NO completion:didClose];
    }else{
        dispatch_async(dispatch_get_main_queue(),didClose);
    }
    [self refreshCicadaControls];
}
- (BOOL)isCicadaEngineActive { return self.cicadaAdapter!=nil; }
- (NSTimeInterval)activeEngineCurrentPosition {
    if(self.cicadaAdapter)return self.cicadaAdapter.currentPosition;
    return CMTimeGetSeconds(self.player.currentTime);
}
- (NSTimeInterval)activeEngineDuration {
    if(self.cicadaAdapter)return self.cicadaAdapter.duration;
    AVPlayerItem *item=self.observedItem;
    if(!item||item.status!=AVPlayerItemStatusReadyToPlay||[item.asset statusOfValueForKey:@"duration" error:NULL]!=AVKeyValueStatusLoaded)return 0;
    return CMTimeGetSeconds(item.duration);
}
- (void)seekActiveEngineToTime:(NSTimeInterval)time completion:(nullable void (^)(BOOL finished))completion {
    if(self.cicadaAdapter){[self.cicadaAdapter seekToTime:time completion:completion];return;}
    [self.player seekToTime:CMTimeMakeWithSeconds(time,600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:completion?:^(BOOL finished){}];
}
- (void)setActiveEngineRate:(float)rate {
    if(self.cicadaAdapter){id<CCTVPlaybackEngine> adapter=(id<CCTVPlaybackEngine>)self.cicadaAdapter;if([adapter respondsToSelector:@selector(setRate:)])[adapter setRate:rate];[self refreshCicadaControls];return;}
    MediaPlaybackSetDefaultRate(self.player,rate);[self updateForwardBufferForItem:self.observedItem];
}
- (void)pauseActiveEngine {
    if(self.cicadaAdapter){[self.cicadaAdapter pause];[self refreshCicadaControls];return;}
    [self.player pause];
}
- (void)playActiveEngine {
    if(self.playbackSuspendedForVisibility||!self.playbackWantsPlayback){[self pauseActiveEngine];return;}
    if(self.resumePromptPending||self.pendingPlaybackSeekTime||[self isRestoringPlaybackPosition])return;
    if(self.cicadaAdapter){[self.cicadaAdapter start];[self refreshCicadaControls];return;}
    MediaPlaybackResumeAVPlayer(self.player,self.observedItem,self.videoFrameReady);
}
- (void)teardownCicadaAdapter {
    [self teardownCicadaAdapterUpdatingUI:YES];
}
- (void)teardownCicadaAdapterUpdatingUI:(BOOL)updateUI {
    MediaPlaybackCicadaAdapter *adapter=self.cicadaAdapter;self.cicadaAdapter=nil;
    self.scrubRevision++;
    self.scrubSeekPending=NO;
    self.cicadaScrubbing=NO;
    if(updateUI)[self restoreVideoFromCicadaFullscreen];
    if(updateUI)[self refreshCicadaControls];
    if(!adapter)return;
    NSArray *constraints=self.cicadaRenderConstraints?:@[];
    self.cicadaRenderConstraints=nil;
    UIView *adapterView=adapter.playerView;
    if(NSThread.isMainThread){
        [NSLayoutConstraint deactivateConstraints:constraints];
        [adapterView removeFromSuperview];
    }else{
        dispatch_async(dispatch_get_main_queue(),^{
            [NSLayoutConstraint deactivateConstraints:constraints];
            [adapterView removeFromSuperview];
        });
    }
    [adapter destroy];
    if(updateUI)[self.playerController.view setHidden:NO];
}
- (void)markCicadaFirstFrameReady {
    if(self.videoFrameReady)return;
    self.videoFrameReady=YES;self.confirmedAudioOnly=NO;self.hasVideoTrack=self.cicadaAdapter.hasVideoTrack;self.throughputLabel.hidden=YES;self.throughputLabel.alpha=0.0;self.inlineNowPlayingPill.alpha=0.0;if(!self.gestureLockActive)self.screenLockButton.alpha=0.0;
    [self.spinner stopAnimating];
    self.status.text=[NSString stringWithFormat:@"视频首帧已就绪 · %@ 正在播放",[self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"MPV":@"CicadaPlayer"];self.status.accessibilityLabel=self.status.text;
    NSMutableDictionary *fields=[@{@"player":([self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"mpv":@"cicada"), @"playback_attempt_id":self.playbackAttemptID?:@"", @"elapsed_ms":@(MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000))), @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];
    [fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];
    if([self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]){
        MediaPlaybackMPVAdapter *mpv=(MediaPlaybackMPVAdapter *)self.cicadaAdapter;
        [fields addEntriesFromDictionary:[mpv diagnosticVideoGeometrySnapshot]];
        NSDictionary *timing=[mpv diagnosticLoadTimingSnapshot];
        [fields addEntriesFromDictionary:timing];
        NSMutableDictionary *timingEvent=[timing mutableCopy];
        timingEvent[@"playback_attempt_id"]=self.playbackAttemptID?:@"";timingEvent[@"correlation_id"]=self.diagnosticTraceID?:@"";timingEvent[@"line_index"]=@(self.lineIndex);timingEvent[@"episode_index"]=@(self.episodeIndex);
        [timingEvent addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];
        [RuntimeDiagnostics.shared recordEvent:@"mpv_load_timing" category:@"playback" fields:timingEvent];
    }
    [RuntimeDiagnostics.shared recordEvent:@"media_first_frame_ready" category:@"playback" fields:fields];
    if([self.context[@"source"] isKindOfClass:NSDictionary.class])[[ResourcePlayabilityStore shared] recordPlaybackFirstFrameForSource:self.context[@"source"] latencyMs:MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000))];
}
- (void)advanceFromCicadaFailureWithError:(NSError *)error {
    MediaPlaybackCicadaAdapter *adapter=self.cicadaAdapter;
    if(!adapter)return; // 已回退过或已拆解：幂等，不重复推进
    MediaPlaybackDecodeRoute failedRoute=[adapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?MediaPlaybackDecodeRouteMPV:MediaPlaybackDecodeRouteCicadaPlayer; // 失败引擎由实际 adapter 类型决定，软解重试保持同引擎
    NSInteger httpStatus=[error.userInfo[@"upstream_status"] integerValue];
    BOOL accessDenied=httpStatus==401||httpStatus==403;
    NSString *failureKind=accessDenied?@"access_denied":(failedRoute==MediaPlaybackDecodeRouteMPV?@"mpv_playback_failed":@"cicada_playback_failed");
    NSTimeInterval failedPosition=adapter.currentPosition;
    if(!self.pendingQualitySeekTime&&!self.pendingPlaybackSeekTime&&isfinite(failedPosition)&&failedPosition>0){self.pendingQualitySeekTime=@(failedPosition);self.pendingQualityWasPlaying=self.playbackWantsPlayback;self.pendingQualityRestorePlaybackState=YES;}
    [self teardownCicadaAdapter];
    NSMutableDictionary *fields=[@{@"player":(failedRoute==MediaPlaybackDecodeRouteMPV?@"mpv":@"cicada"), @"playback_attempt_id":self.playbackAttemptID?:@"", @"failure_kind":failureKind, @"error_domain":error.domain?:@"", @"error_code":@(error.code), @"error_message":error.localizedDescription?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];
    if(httpStatus)fields[@"upstream_status"]=@(httpStatus);
    [fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];
    [RuntimeDiagnostics.shared recordEvent:@"playback_failed" category:@"playback" fields:fields];
    [self recordPlaybackAttemptOutcome:@"failed" failureKind:failureKind httpStatus:httpStatus terminal:NO];
    if(accessDenied){
        if([self tryNextLineForAutomaticFallback:failureKind])return;
        NSString *message=[NSString stringWithFormat:@"来源拒绝访问媒体（HTTP %ld）· 请重新获取播放地址或切换线路",(long)httpStatus];
        [self recordPlaybackAttemptOutcome:@"failed" failureKind:failureKind httpStatus:httpStatus terminal:YES];
        [self showTerminalPlaybackFailureWithStatus:message outcome:@"failed" failureKind:failureKind];
        return;
    }
    // 软件解码重试（移植自直连路径 handleCicadaFailure: 的解码关键词表）：
    // 报错指向解码且尚未试过软件解码时，用软件解码重建一次适配器，
    // 从上次位置续播（pendingPlaybackSeekTime 由 prepare 回调消费）。
    BOOL decoderFailure=MediaPlaybackCicadaErrorAllowsSoftwareRetry(error);
    if(!self.cicadaAdapterSoftwareDecodeFallbackAttempted&&decoderFailure){
        self.cicadaAdapterSoftwareDecodeFallbackAttempted=YES;NSTimeInterval position=self.cicadaPosition;self.videoFrameReady=NO;self.confirmedAudioOnly=NO;self.playerGeneration++;
        if(isfinite(position)&&position>0.5){self.pendingPlaybackSeekTime=@(position);self.pendingQualityWasPlaying=YES;self.pendingQualityRestorePlaybackState=YES;}else{self.pendingPlaybackSeekTime=nil;self.pendingQualityRestorePlaybackState=NO;}
        self.pendingQualitySeekTime=nil;
        NSMutableDictionary *retryFields=[@{@"player":(failedRoute==MediaPlaybackDecodeRouteMPV?@"mpv":@"cicada"), @"playback_attempt_id":self.playbackAttemptID?:@"", @"software_decode_fallback_available":@YES, @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];
        [retryFields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];
        [RuntimeDiagnostics.shared recordEvent:@"cicada_software_decode_fallback" category:@"playback" fields:retryFields];
        [self recordPlaybackAttemptOutcome:@"software_decode_fallback" failureKind:@"hardware_decoder_error" httpStatus:0 terminal:NO];
        NSURL *retryURL=[NSURL URLWithString:[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@""];
        [self startCicadaPlaybackWithResult:self.result route:failedRoute url:retryURL sourceURL:MediaPlaybackOriginalSourceURL(self.result) playerGeneration:self.playerGeneration];
        return;
    }
    MediaPlaybackDecodeRoute nextRoute=[self.playbackSession nextRouteForResult:self.result];
    NSString *failedSourceExt=MediaPlaybackOriginalSourceURL(self.result).pathExtension.lowercaseString?:@"";
    BOOL avIncompatibleContainer=[@[@"mpd",@"flv",@"mkv",@"webm"] containsObject:failedSourceExt];
    if(nextRoute==MediaPlaybackDecodeRouteAVPlayer&&avIncompatibleContainer&&![self.result[@"dashRemuxed"] boolValue]){self.attemptedRoutes|=MediaPlaybackDecodeRouteAttemptedAVPlayer;nextRoute=[self.playbackSession nextRouteForResult:self.result];}
    if(nextRoute==MediaPlaybackDecodeRouteAVPlayer){
        if(failedRoute==MediaPlaybackDecodeRouteMPV){
            NSString *reason=error.localizedDescription.length?error.localizedDescription:[NSString stringWithFormat:@"错误码 %ld",(long)error.code];
            self.mpvFallbackReason=reason;
            [RuntimeDiagnostics.shared recordEvent:@"mpv_fallback_to_avplayer" category:@"playback" fields:@{@"reason":reason,@"error_code":@(error.code),@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"correlation_id":self.diagnosticTraceID?:@""}];
        }
        NSMutableDictionary *avCandidate=[self.result mutableCopy]?:[NSMutableDictionary dictionary];avCandidate[@"playbackEngine"]=@"avplayer";avCandidate[@"requiresWebPlayback"]=@NO;avCandidate[@"parse"]=@0;avCandidate[@"jx"]=@0;[self playResult:avCandidate.copy];return;
    }
    if(nextRoute==MediaPlaybackDecodeRouteMPV||nextRoute==MediaPlaybackDecodeRouteCicadaPlayer){self.videoFrameReady=NO;self.confirmedAudioOnly=NO;self.cicadaAdapterSoftwareDecodeFallbackAttempted=NO;self.playerGeneration++;if(self.pendingQualitySeekTime&&!self.pendingPlaybackSeekTime)self.pendingPlaybackSeekTime=self.pendingQualitySeekTime;self.pendingQualitySeekTime=nil;NSURL *fallbackPlayURL=[NSURL URLWithString:[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@""];[self startCicadaPlaybackWithResult:self.result route:nextRoute url:fallbackPlayURL sourceURL:MediaPlaybackOriginalSourceURL(self.result) playerGeneration:self.playerGeneration];return;}
    if(nextRoute==MediaPlaybackDecodeRouteWebView){[self openWebPlaybackFallback];return;}
    // 无下一路时也自动试下一条线路（与 AVPlayer/直连路径同款回退）。
    if([self tryNextLineForAutomaticFallback:failureKind])return;
    // 无下一路：显示失败（与 AVPlayer 最终失败同一文案风格）。
    NSString *terminalText=[self.playbackProtocolCapability isEqualToString:@"experimental"]?[NSString stringWithFormat:@"%@ 也无法播放此资源 · 协议为实验支持，可能无法播放 · 可重试或切换线路",(failedRoute==MediaPlaybackDecodeRouteMPV?@"MPV":@"CicadaPlayer")]:[NSString stringWithFormat:@"%@ 也无法播放此资源 · 可重试或切换线路",(failedRoute==MediaPlaybackDecodeRouteMPV?@"MPV":@"CicadaPlayer")];
    [self showTerminalPlaybackFailureWithStatus:terminalText outcome:@"failed" failureKind:failureKind];
}
- (void)handleCicadaFirstFrameTimeoutForAdapter:(id)adapter {
    if(adapter!=self.cicadaAdapter)return;
    NSError *error=[NSError errorWithDomain:MediaPlaybackCicadaAdapterErrorDomain code:-1001 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"%@ %.0f 秒内未显示首帧",[adapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"MPV":@"CicadaPlayer",self.cicadaAdapter.firstFrameTimeout]}];
    [self advanceFromCicadaFailureWithError:error];
}
// 统一终态（停 spinner + 文案 + 可重试 + 关闭 attempt），供 WebView 早返回/工厂 fail-closed/None 分支/advance 终态共用；session 释放在调用点。
- (void)showTerminalPlaybackFailureWithStatus:(NSString *)statusText outcome:(NSString *)outcome failureKind:(NSString *)failureKind {
[self.spinner stopAnimating];self.status.text=statusText;self.status.accessibilityLabel=self.status.text;[self setRetryAvailable:YES];[self recordPlaybackAttemptOutcome:outcome failureKind:failureKind httpStatus:0 terminal:YES];}
- (void)openWebPlaybackFallback {
    if(self.presentedViewController){[self showTerminalPlaybackFailureWithStatus:@"已有页面正在显示 · 请关闭后重试" outcome:@"rejected" failureKind:@"webview_presented"];return;}
    if(![self.result[@"url"] isKindOfClass:NSString.class]||![self.result[@"url"] length]){[self showTerminalPlaybackFailureWithStatus:@"没有可用的网页播放地址 · 可切换线路" outcome:@"rejected" failureKind:@"webview_no_url"];return;}
    NSURL *pageURL=[NSURL URLWithString:self.result[@"url"]];
    if(![@[@"http",@"https"] containsObject:pageURL.scheme.lowercaseString]||!pageURL.host.length||MediaPlaybackResultIsDirectMedia(self.result)){[self showTerminalPlaybackFailureWithStatus:@"该媒体不支持直接解析 · 请切换线路" outcome:@"rejected" failureKind:@"webview_direct_media"];return;}
    self.attemptedRoutes|=MediaPlaybackDecodeRouteAttemptedWebView;
    [self persistPlaybackProgress];[self pauseActiveEngine];self.awaitingWebPlaybackReturn=NO;
    [RuntimeDiagnostics.shared recordEvent:@"playback_web_fallback_selected" category:@"playback" fields:@{@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"correlation_id":self.diagnosticTraceID?:@""}];
    [self recordPlaybackAttemptOutcome:@"webview_handoff" failureKind:nil httpStatus:0 terminal:NO];
    [self sniffNativeStreamFromPageResult:self.result playerGeneration:self.playerGeneration];
}
- (void)openEpisodePageWebFallback {
    NSArray *episodes=self.episodes;NSDictionary *episode=self.episodeIndex>=0&&self.episodeIndex<episodes.count?episodes[self.episodeIndex]:nil;NSURL *url=MediaPlaybackEpisodePageFallbackURL(episode);
    if(!self.episodeWebFallbackAvailable||!url)return;
    if(self.presentedViewController)return;
    [self persistPlaybackProgress];[self pauseActiveEngine];self.awaitingWebPlaybackReturn=NO;
    NSMutableDictionary *webResult=[@{@"url":url.absoluteString,@"originalURL":url.absoluteString,@"parse":@1,@"requiresWebPlayback":@YES} mutableCopy];
    [RuntimeDiagnostics.shared recordEvent:@"playback_episode_page_fallback_selected" category:@"playback" fields:@{@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"fallback_kind":@"episode_page_after_no_media",@"correlation_id":self.diagnosticTraceID?:@"",@"source_host":url.host.lowercaseString?:@""}];
    [self sniffNativeStreamFromPageResult:webResult playerGeneration:++self.playerGeneration];
}
- (void)recordPlaybackFailureForItem:(AVPlayerItem *)item error:(NSError *)error stage:(NSString *)stage {
    if(!item||item!=self.observedItem||item!=self.player.currentItem||self.playbackFailureRecorded)return;
    self.playbackFailureRecorded=YES;[self updateEstimatedThroughput];[self.spinner stopAnimating];NSError *failure=error?:item.error;AVPlayerItemErrorLogEvent *networkError=item.errorLog.events.lastObject;NSString *kind=MediaPlaybackFailureKind(failure,networkError);
    NSMutableDictionary *fields=[@{@"player":@"AVPlayer", @"playback_attempt_id":self.playbackAttemptID?:@"", @"stage":stage?:@"unknown", @"failure_kind":kind, @"error_domain":failure.domain?:@"", @"error_code":@(failure.code), @"error_message":failure.localizedDescription?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];
    if(networkError){fields[@"network_error_domain"]=networkError.errorDomain?:@"";fields[@"network_error_status_code"]=@(networkError.errorStatusCode);NSURL *networkURL=[NSURL URLWithString:networkError.URI?:@""];if(networkURL.host.length){fields[@"network_error_host"]=networkURL.host.lowercaseString;fields[@"network_error_extension"]=networkURL.pathExtension.lowercaseString?:@"";}}
    [fields addEntriesFromDictionary:MediaPlaybackDiagnosticHeaderFields(MediaPlaybackHeadersFromResult(self.result))];[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];MediaPlaybackAddAccessLogFields(fields,item);[RuntimeDiagnostics.shared recordEvent:@"playback_failed" category:@"playback" fields:fields];
    NSString *currentPlayHost=[NSURL URLWithString:[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@""].host.lowercaseString?:@"";
    BOOL relayGatewayDead=([@[@"127.0.0.1",@"localhost",@"::1"] containsObject:currentPlayHost]&&(networkError.errorStatusCode==502||networkError.errorStatusCode==504));
    if(relayGatewayDead)self.attemptedRoutes|=MediaPlaybackDecodeRouteAttemptedCicadaPlayer;
    BOOL accessDenied=[kind isEqualToString:@"access_denied"]||networkError.errorStatusCode==401||networkError.errorStatusCode==403;
    MediaPlaybackDecodeRoute nextRoute=accessDenied?MediaPlaybackDecodeRouteNone:[self.playbackSession nextRouteForResult:self.result];
    if(nextRoute==MediaPlaybackDecodeRouteMPV||nextRoute==MediaPlaybackDecodeRouteCicadaPlayer){
        // 新尝试：清掉本次失败标记，让 Cicada/MPV 路径有自己的失败上报。
        // startCicadaPlaybackWithResult: 按已决定的 nextRoute 建引擎，走路由表声明的链。
        NSTimeInterval position=CMTimeGetSeconds(item.currentTime);
        if(!self.pendingPlaybackSeekTime&&isfinite(position)&&position>0)self.pendingPlaybackSeekTime=@(position);
        self.playbackFailureRecorded=NO;self.terminalPlaybackOutcomeRecorded=NO;
        self.resumePromptPending=NO;
        [self clearCurrentPlayerItem];
        NSURL *fallbackURL=[NSURL URLWithString:[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@""];
        [self startCicadaPlaybackWithResult:self.result route:nextRoute url:fallbackURL sourceURL:MediaPlaybackOriginalSourceURL(self.result) playerGeneration:self.playerGeneration];
        return;
    }
    if(nextRoute==MediaPlaybackDecodeRouteWebView){[self openWebPlaybackFallback];return;}
    [self recordPlaybackAttemptOutcome:@"failed" failureKind:kind httpStatus:networkError.errorStatusCode terminal:YES];
    BOOL offline=[failure.domain isEqualToString:NSURLErrorDomain]&&failure.code==NSURLErrorNotConnectedToInternet;
    if(!offline&&[self tryNextLineForAutomaticFallback:kind])return;
    NSString *failureMessage=MediaPlaybackFailureMessage(failure,networkError);if([self.playbackProtocolCapability isEqualToString:@"experimental"])failureMessage=[failureMessage stringByAppendingString:@" · 该协议为实验支持，可能无法播放"];
    self.status.text=failureMessage;self.status.accessibilityLabel=self.status.text;[self setRetryAvailable:YES];
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if(context==CCTVPlayerItemStatusContext){AVPlayerItem *item=(AVPlayerItem *)object;if(item.status==AVPlayerItemStatusFailed){dispatch_async(dispatch_get_main_queue(),^{if(item!=self.observedItem||item!=self.player.currentItem)return;self.resumePromptPending=NO;if(!self.pendingQualitySeekTime&&self.pendingPlaybackSeekTime)self.pendingQualitySeekTime=self.pendingPlaybackSeekTime;self.pendingPlaybackSeekTime=nil;[HostPictureInPictureCoordinator clearPendingPiPAfterSwitchForOwner:self];[self recordPlaybackFailureForItem:item error:item.error stage:@"item_status_failed"];});}else if(item.status==AVPlayerItemStatusReadyToPlay){dispatch_async(dispatch_get_main_queue(),^{if(item!=self.observedItem||item!=self.player.currentItem)return;self.hasVideoTrack=self.videoFrameReady||(item.presentationSize.width>0&&item.presentationSize.height>0);if(!self.hasVideoTrack&&[item.asset statusOfValueForKey:@"tracks" error:NULL]==AVKeyValueStatusLoaded){for(AVPlayerItemTrack *track in item.tracks)if(track.assetTrack.mediaType==AVMediaTypeVideo){self.hasVideoTrack=YES;break;}}NSMutableDictionary *fields=[@{@"player":@"AVPlayer", @"playback_attempt_id":self.playbackAttemptID?:@"", @"video_track_state":self.hasVideoTrack?@"confirmed_video":@"unknown", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@""} mutableCopy];[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];MediaPlaybackAddAccessLogFields(fields,item);[RuntimeDiagnostics.shared recordEvent:@"media_item_ready" category:@"playback" fields:fields];[self inspectVideoTracksForItem:item generation:self.playerGeneration];self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];if(self.pendingPlaybackSeekTime)[self applyPendingPlaybackSeekForItem:item];else if(self.resumePromptPending)[self offerResumeForItem:item];else{[self activateBackgroundAudioSessionIfNeeded];if(!self.playbackSuspendedForVisibility&&self.playbackWantsPlayback)[self playActiveEngine];[self startAVPlayerFromReadyBufferIfNeeded:item];[self updateNowPlayingInfoCenter];}[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];if((self.videoFrameReady||self.playerController.readyForDisplay||self.videoLayer.readyForDisplay)&&[HostPictureInPictureCoordinator consumePendingPiPAfterSwitchForOwner:self])[self togglePictureInPicture];if((self.playerController.readyForDisplay||self.videoLayer.readyForDisplay)&&!self.videoFrameReady)[self markFirstVideoFrameReadyForItem:item];if(self.hasVideoTrack){if(!self.videoFrameReady){self.status.text=@"媒体已准备 · 等待视频首帧显示";self.status.accessibilityLabel=self.status.text;if(self.player.timeControlStatus==AVPlayerTimeControlStatusPaused)[self.spinner stopAnimating];else[self.spinner startAnimating];[self observePlayerLayerIfAvailable];}}else{[self.spinner stopAnimating];self.status.text=@"媒体已准备 · 视频轨道尚未确认";self.status.accessibilityLabel=self.status.text;}});}return;}
    if(context==CCTVPlayerControllerReadyContext){AVPlayerViewController *controller=(AVPlayerViewController *)object;dispatch_async(dispatch_get_main_queue(),^{AVPlayerItem *item=self.observedItem;if(item&&item==self.player.currentItem&&controller==self.playerController&&controller.readyForDisplay)[self markFirstVideoFrameReadyForItem:item];});return;}
    if(context==CCTVPlayerLayerReadyContext){AVPlayerLayer *layer=(AVPlayerLayer *)object;dispatch_async(dispatch_get_main_queue(),^{AVPlayerItem *item=self.observedItem;if(item&&layer==self.videoLayer&&layer.readyForDisplay)[self markFirstVideoFrameReadyForItem:item];});return;}
    if(context==CCTVPlayerTimeControlContext){AVPlayer *observedPlayer=(AVPlayer *)object;NSNumber *newStatusNum=[change[NSKeyValueChangeNewKey] isKindOfClass:NSNumber.class]?change[NSKeyValueChangeNewKey]:nil;dispatch_async(dispatch_get_main_queue(),^{if(observedPlayer!=self.player)return;AVPlayerItem *reportedItem=self.player.currentItem;NSUInteger reportedIntentGeneration=self.playbackIntentGeneration;AVPlayerTimeControlStatus state=newStatusNum?(AVPlayerTimeControlStatus)newStatusNum.integerValue:self.player.timeControlStatus;if(!reportedItem||reportedItem!=self.observedItem||self.player.timeControlStatus!=state||reportedIntentGeneration!=self.playbackIntentGeneration||self.playbackFailureRecorded)return;if(state==AVPlayerTimeControlStatusPlaying){self.ignorePausedTimeControlUntilPlaying=NO;self.hasReportedPlaying=YES;self.playbackWantsPlayback=YES;}else if(state==AVPlayerTimeControlStatusPaused&&self.hasReportedPlaying&&!self.ignorePausedTimeControlUntilPlaying&&!self.resolving&&!self.playbackSuspendedForVisibility&&!self.resumePromptPending&&!self.awaitingWebPlaybackReturn){self.playbackWantsPlayback=NO;[self updateNowPlayingInfoCenter];}if(!self.hasDiagnosticTimeControlStatus||self.lastDiagnosticTimeControlStatus!=(NSInteger)state){self.hasDiagnosticTimeControlStatus=YES;self.lastDiagnosticTimeControlStatus=(NSInteger)state;NSMutableDictionary *fields=[@{@"player":@"AVPlayer", @"playback_attempt_id":self.playbackAttemptID?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@"", @"elapsed_ms":@(MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000))), @"video_track_state":self.hasVideoTrack?@"confirmed_video":@"unknown"} mutableCopy];[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];MediaPlaybackAddAccessLogFields(fields,self.observedItem);if(state==AVPlayerTimeControlStatusPlaying){[self endBackgroundAutoAdvanceTaskIfNeeded];[self updateNowPlayingInfoCenter];[RuntimeDiagnostics.shared recordEvent:@"player_reports_playing" category:@"playback" fields:fields];}else if(state==AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate){fields[@"wait_reason"]=self.player.reasonForWaitingToPlay?:@"unknown";[RuntimeDiagnostics.shared recordEvent:@"player_waiting_to_play" category:@"playback" fields:fields];}}if(self.resolving)return;if(state==AVPlayerTimeControlStatusPlaying){if(self.confirmedAudioOnly){self.status.text=@"AVPlayer 正在播放音频";[self.spinner stopAnimating];}else if(self.videoFrameReady){self.status.text=[self avPlayerPlayingStatusText];[self.spinner stopAnimating];}else if(self.hasVideoTrack){self.status.text=@"AVPlayer 正在播放 · 等待视频首帧";[self.spinner startAnimating];}else{self.status.text=@"播放器报告播放中 · 视频画面未确认";[self.spinner stopAnimating];}}else if(state==AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate){if(self.videoFrameReady&&!self.startupBufferKickUsed&&!self.resumePromptPending&&!self.pendingPlaybackSeekTime&&[self bufferedAheadForItem:reportedItem]>=1.0){[self startAVPlayerFromReadyBufferIfNeeded:reportedItem];self.status.text=self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying?[self avPlayerPlayingStatusText]:@"视频首帧已就绪 · 正在缓冲 · 等待 AVPlayer";[self.spinner stopAnimating];}else if(self.videoFrameReady){self.status.text=@"视频首帧已就绪 · 正在缓冲 · 等待 AVPlayer";[self.spinner startAnimating];}else{self.status.text=@"正在缓冲 · 等待 AVPlayer";[self.spinner startAnimating];}}else if(self.player.currentItem.status==AVPlayerItemStatusReadyToPlay){self.status.text=self.videoFrameReady?@"视频首帧已就绪 · 当前已暂停":(self.hasVideoTrack?@"媒体已准备 · 当前已暂停，等待视频首帧":@"媒体已准备 · 当前暂停");if(!self.videoFrameReady)[self.spinner stopAnimating];}self.status.accessibilityLabel=self.status.text;});return;}
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}
- (void)playerItemStalled:(NSNotification *)notification {
    if(!NSThread.isMainThread){NSNotification *note=notification;dispatch_async(dispatch_get_main_queue(),^{[self playerItemStalled:note];});return;}
    AVPlayerItem *item=notification.object;if(item!=self.observedItem||item!=self.player.currentItem)return;
    self.diagnosticStallCount++;[self updateForwardBufferForItem:item];[[self stallRecoveryCoordinator] markStallBeganWithEngine:@"avplayer"];
    self.status.text=@"媒体缓冲中 · 等待网络数据";self.status.accessibilityLabel=self.status.text;[self.spinner startAnimating];
    NSUInteger generation=self.playerGeneration;NSTimeInterval stalledAt=CMTimeGetSeconds(self.player.currentTime);if(!isfinite(stalledAt)||stalledAt<0)stalledAt=0;
    NSMutableDictionary *fields=[@{@"player":@"AVPlayer", @"playback_attempt_id":self.playbackAttemptID?:@"", @"line_index":@(self.lineIndex), @"episode_index":@(self.episodeIndex), @"correlation_id":self.diagnosticTraceID?:@"", @"elapsed_ms":@(MAX(0,(NSInteger)((CACurrentMediaTime()-self.playbackStartedAt)*1000))), @"video_track_state":self.hasVideoTrack?@"confirmed_video":@"unknown"} mutableCopy];[fields addEntriesFromDictionary:MediaPlaybackDiagnosticSourceFields(MediaPlaybackOriginalSourceURL(self.result))];MediaPlaybackAddAccessLogFields(fields,item);[RuntimeDiagnostics.shared recordEvent:@"playback_stalled" category:@"playback" fields:fields];
    __weak typeof(self) weakSelf=self;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||generation!=owner.playerGeneration||item!=owner.observedItem||item!=owner.player.currentItem)return;
        NSTimeInterval now=CMTimeGetSeconds(owner.player.currentTime);if(!isfinite(now)||now<0)now=0;
        NSString *skipReason=owner.resolving?@"already_resolving":(owner.stallRecoveryAttempts>=3?@"attempt_limit_reached":(owner.player.timeControlStatus!=AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate?@"player_no_longer_waiting":(fabs(now-stalledAt)>0.5?@"playback_progress_resumed":nil)));
        if(skipReason){if([skipReason isEqualToString:@"playback_progress_resumed"])[[owner stallRecoveryCoordinator] markStallEndedAndReturnDuration];[RuntimeDiagnostics.shared recordEvent:@"playback_stall_recovery_skipped" category:@"playback" fields:@{@"correlation_id":owner.diagnosticTraceID?:@"",@"playback_attempt_id":owner.playbackAttemptID?:@"",@"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex),@"reason":skipReason,@"stalled_position_seconds":@(stalledAt),@"current_position_seconds":@(now),@"attempts_used":@(owner.stallRecoveryAttempts)}];return;}
        owner.stallRecoveryAttempts++;if(![owner executeStallRecoveryAtPosition:stalledAt engine:@"AVPlayer"]){owner.pendingQualitySeekTime=@(stalledAt);owner.pendingQualityWasPlaying=YES;owner.pendingQualityRestorePlaybackState=YES;owner.pendingResolutionReason=@"stall_recovery";[owner resolveAndPlay];}
    });
}
- (void)playerItemEnded:(NSNotification *)notification {
    if(!NSThread.isMainThread){NSNotification *note=notification;__weak typeof(self) weakSelf=self;dispatch_async(dispatch_get_main_queue(),^{[weakSelf playerItemEnded:note];});return;}
    if(notification.object!=self.observedItem||notification.object!=self.player.currentItem)return;
    NSTimeInterval position=CMTimeGetSeconds(self.player.currentTime),duration=CMTimeGetSeconds(self.observedItem.duration);if(!isfinite(position)||position<0)position=0;if(!isfinite(duration)||duration<0)duration=0;
    [MediaPlaybackStateStore recordContext:self.context?:@{} lineIndex:self.lineIndex episodeIndex:self.episodeIndex position:position duration:duration completed:YES];[self reportRemotePlaybackProgress:position duration:duration paused:NO completed:YES];[self.spinner stopAnimating];[self recordPlaybackAttemptOutcome:@"completed" failureKind:nil httpStatus:0 terminal:YES];
    BOOL autoNext=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaAutoPlayNext"]? [NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaAutoPlayNext"]:YES;
    BOOL obscuredByTopController=self.navigationController&&self.navigationController.topViewController&&self.navigationController.topViewController!=self&&self.navigationController.topViewController!=self.parentViewController;if(autoNext&&!self.playbackSuspendedForVisibility&&!obscuredByTopController&&self.episodeIndex+1<self.episodes.count){self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=nil;self.pendingQualityRestorePlaybackState=NO;self.isAutoAdvancingEpisode=YES;self.playbackWantsPlayback=YES;[self activateBackgroundAudioSessionIfNeeded];[self beginBackgroundAutoAdvanceTaskIfNeeded];NSInteger previousEpisode=self.episodeIndex;self.episodeIndex++;self.stallRecoveryAttempts=0;[self resetAutomaticFallbackLines];self.pendingResolutionReason=@"auto_advance";[self updateEpisodeTitle];self.status.text=@"本集已结束 · 正在加载下一集";self.status.accessibilityLabel=self.status.text;[RuntimeDiagnostics.shared recordEvent:@"playback_auto_advance" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"line_index":@(self.lineIndex),@"from_episode_index":@(previousEpisode),@"to_episode_index":@(self.episodeIndex)}];[self resolveAndPlay];return;}
    [self endBackgroundAutoAdvanceTaskIfNeeded];
    self.status.text=@"播放完成";self.status.accessibilityLabel=self.status.text;[self refreshCicadaControls];
}
#pragma mark - MediaPlaybackCicadaAdapterDelegate
- (void)cicadaAdapterDidPrepare:(id)adapter {
    if(adapter!=self.cicadaAdapter)return;
    if([adapter isKindOfClass:MediaPlaybackMPVAdapter.class]&&[self.result[@"subtitles"] isKindOfClass:NSArray.class]){
        for(id subEntry in self.result[@"subtitles"]){
            NSString *subURLStr=[subEntry isKindOfClass:NSDictionary.class]?([subEntry[@"url"] isKindOfClass:NSString.class]?subEntry[@"url"]:nil):([subEntry isKindOfClass:NSString.class]?subEntry:nil);
            NSURL *subURL=subURLStr.length?[NSURL URLWithString:subURLStr]:nil;
            if(subURL)[(MediaPlaybackMPVAdapter *)adapter addExternalSubtitleURL:subURL];
        }
    }
    self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];
    self.pendingCicadaOptionsMenuRefresh=YES;
    [self refreshCicadaControls];[self updateNowPlayingInfoCenter];[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];
    [self.cicadaAdapter setRate:(float)([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"]:1.0)];
    if(self.playbackSuspendedForVisibility)return;
    if(self.pendingPlaybackSeekTime)[self applyPendingPlaybackSeekForCicada];
    else if(self.resumePromptPending)[self offerResumeForCicada];
}
- (void)cicadaAdapterDidShowFirstFrame:(id)adapter {
    if(adapter!=self.cicadaAdapter)return;
    self.playbackOptionsItem.menu=[self.settingsCoordinator playbackOptionsMenu];
    self.pendingCicadaOptionsMenuRefresh=YES;
    [self markCicadaFirstFrameReady];[self.controlsOverlay show];[self refreshCicadaControls];[self updateNowPlayingInfoCenter];[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];
}
- (void)cicadaAdapterDidStartAudioOnly:(id)adapter {if(adapter!=self.cicadaAdapter)return;self.confirmedAudioOnly=YES;[self.spinner stopAnimating];self.status.text=@"正在播放音频";self.status.accessibilityLabel=self.status.text;[RuntimeDiagnostics.shared recordEvent:@"media_audio_only_started" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@""}];} // S2：纯音频开始，不是视频首帧（videoFrameReady 保持 NO）；视频随后出现时 didShowFirstFrame 清 confirmedAudioOnly。
- (void)cicadaAdapter:(id)adapter didFailWithError:(NSError *)error {
    if(adapter!=self.cicadaAdapter)return;
    [self advanceFromCicadaFailureWithError:error];
}
- (void)cicadaAdapterDidComplete:(id)adapter {
    if(adapter!=self.cicadaAdapter)return;
    NSTimeInterval position=self.cicadaPosition,duration=self.cicadaDuration;
    [MediaPlaybackStateStore recordContext:self.context?:@{} lineIndex:self.lineIndex episodeIndex:self.episodeIndex position:position duration:duration completed:YES];[self reportRemotePlaybackProgress:position duration:duration paused:NO completed:YES];
    [self.spinner stopAnimating];[self recordPlaybackAttemptOutcome:@"completed" failureKind:nil httpStatus:0 terminal:YES];
    BOOL autoNext=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaAutoPlayNext"]?[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaAutoPlayNext"]:YES;
    BOOL obscuredByTop=self.navigationController&&self.navigationController.topViewController&&self.navigationController.topViewController!=(self.embeddedMode?self.parentViewController:self);
    if(autoNext&&!self.playbackSuspendedForVisibility&&!obscuredByTop&&self.episodeIndex+1<self.episodes.count){self.playbackWantsPlayback=YES;NSUInteger gen=self.generation;NSInteger line=self.lineIndex,ep=self.episodeIndex;void (^prep)(MediaPlaybackViewController *)=^(MediaPlaybackViewController *o){o.pendingQualitySeekTime=nil;o.pendingPlaybackSeekTime=nil;o.pendingQualityRestorePlaybackState=NO;o.isAutoAdvancingEpisode=YES;o.playbackWantsPlayback=YES;[o activateBackgroundAudioSessionIfNeeded];[o beginBackgroundAutoAdvanceTaskIfNeeded];NSInteger previousEpisode=o.episodeIndex;o.episodeIndex++;o.stallRecoveryAttempts=0;[o resetAutomaticFallbackLines];o.pendingResolutionReason=@"auto_advance";[o updateEpisodeTitle];o.status.text=@"本集已结束 · 正在加载下一集";o.status.accessibilityLabel=o.status.text;[RuntimeDiagnostics.shared recordEvent:@"playback_auto_advance" category:@"playback" fields:@{@"correlation_id":o.diagnosticTraceID?:@"",@"line_index":@(o.lineIndex),@"from_episode_index":@(previousEpisode),@"to_episode_index":@(o.episodeIndex)}];};__weak typeof(self) weakSelf=self;if([self presentFullscreenAutoNextCountdownIfPossibleWithConfirm:^{MediaPlaybackViewController *o=weakSelf;if(!o||o.generation!=gen||o.lineIndex!=line||o.episodeIndex!=ep)return;prep(o);[o resolveAndPlay];}]){self.status.text=@"本集已结束 · 即将播放下一集";self.status.accessibilityLabel=self.status.text;return;}prep(self);[self resolveAndPlay];return;}
    [self endBackgroundAutoAdvanceTaskIfNeeded];
    self.status.text=@"播放完成";self.status.accessibilityLabel=self.status.text;[self refreshCicadaControls];
}
- (void)cicadaAdapter:(id)adapter didUpdatePosition:(NSTimeInterval)position duration:(NSTimeInterval)duration {
    if(adapter!=self.cicadaAdapter)return;
    self.cicadaPosition=position;self.cicadaDuration=duration;[self refreshCicadaControls];
    if(![adapter isKindOfClass:MediaPlaybackMPVAdapter.class])[self.subtitleOverlay updateForPlaybackTime:position];
    // 进度采样 + 里程碑（移植自直连路径 updateCicadaPosition:）：供诊断确认
    // “确实在播”，并驱动断点续播持久化与跳过按钮。
    BOOL playing=self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying&&self.videoFrameReady;
    if(playing)[self.playbackWave pulse];
    HostPlaybackProgressSample(&self->_progressEvidence,CACurrentMediaTime(),position,self.cicadaAdapter.rate,playing);
    NSUInteger milestone=self->_progressEvidence.observed>=30?30:(self->_progressEvidence.observed>=5?5:0);
    if(milestone>self.progressMilestone){self.progressMilestone=milestone;[RuntimeDiagnostics.shared recordEvent:@"playback_progress_confirmed" category:@"playback" fields:@{@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@"",@"observed_playing_seconds":@(self->_progressEvidence.observed),@"progress_samples":@(self->_progressEvidence.samples),@"milestone_seconds":@(milestone)}];}
    if(fabs(position-self.lastPersistedPosition)>=10.0)[self persistPlaybackProgress];
    if(self.videoFrameReady&&self->_progressEvidence.observed>=2)[self prefetchNextEpisodeIfNeeded];
    [self updateSkipButtonForCurrentPosition];
}
- (void)cicadaAdapter:(id)adapter didUpdateDownloadSpeed:(double)bitsPerSecond {
    if(adapter!=self.cicadaAdapter)return;
    self.cicadaAdapterDownloadBPS=MAX(0,bitsPerSecond);
    [self updateEstimatedThroughput];
}
- (void)cicadaAdapter:(id)adapter didUpdateVideoSize:(CGSize)size rotation:(NSInteger)rotation {
    if(adapter!=self.cicadaAdapter||size.width<=0||size.height<=0)return;
    // 与直连路径 onVideoSizeChanged: 同款换算：旋转 90/270 时宽高对调。
    CGFloat ratio=size.width/size.height;
    if(rotation==90||rotation==270)ratio=1.0/ratio;
    if(isfinite(ratio)&&ratio>0.1&&ratio<10){self.videoAspectRatio=ratio;[self.cicadaFullscreenHost updateAspectFitRenderViewAspectRatio:ratio];[self updatePlaybackLayoutForSize:self.view.bounds.size];if(self.onVideoAspectRatioChanged)self.onVideoAspectRatioChanged(ratio);if([self.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]){MediaPlaybackMPVAdapter *mpv=(MediaPlaybackMPVAdapter *)self.cicadaAdapter;[mpv syncRenderSurfaceGeometry];NSMutableDictionary *gf=[[mpv diagnosticVideoGeometrySnapshot] mutableCopy];gf[@"playback_attempt_id"]=self.playbackAttemptID?:@"";gf[@"correlation_id"]=self.diagnosticTraceID?:@"";[RuntimeDiagnostics.shared recordEvent:@"mpv_video_geometry_updated" category:@"playback" fields:gf];}}
}
- (void)cicadaAdapter:(id)adapter didUpdateLoading:(BOOL)loading progress:(float)progress {
    if(adapter!=self.cicadaAdapter)return;
    [self refreshCicadaControls];
    BOOL began=loading&&!self.cicadaWasLoading;self.cicadaWasLoading=loading;
    if(!loading)[[self stallRecoveryCoordinator] markStallEndedAndReturnDuration];
    if(began&&self.videoFrameReady){
        self.diagnosticStallCount++;
        double stalledAt=[self activeEngineCurrentPosition];if(!isfinite(stalledAt)||stalledAt<0)stalledAt=0;
        NSUInteger generation=self.playerGeneration;
        NSString *engStart=[self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"mpv":@"cicada";
        [[self stallRecoveryCoordinator] markStallBeganWithEngine:engStart];
        [RuntimeDiagnostics.shared recordEvent:@"playback_stalled" category:@"playback" fields:@{@"player":engStart,@"playback_attempt_id":self.playbackAttemptID?:@"",@"correlation_id":self.diagnosticTraceID?:@"",@"media_stall_count":@(self.diagnosticStallCount),@"media_buffered_ahead_seconds":@(MAX(0,self.cicadaAdapter.bufferedPosition-stalledAt))}];
        __weak typeof(self) weakSelf=self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            MediaPlaybackViewController *owner=weakSelf;
            if(!owner||generation!=owner.playerGeneration||owner.cicadaAdapter!=adapter)return;
            NSString *eng=[owner.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"mpv":@"cicada";
            double position=[owner activeEngineCurrentPosition];
            NSString *skipReason=nil;
            if(owner.cicadaAdapter.state!=MediaPlaybackCicadaAdapterStatePlaying)skipReason=@"not_playing";
            else if(owner.resolving)skipReason=@"already_resolving";
            else if(owner.stallRecoveryAttempts>=3)skipReason=@"attempt_limit_reached";
            else if(isfinite(position)&&fabs(position-stalledAt)>0.5)skipReason=@"playback_progress_resumed";
            if(skipReason){if([skipReason isEqualToString:@"playback_progress_resumed"])[[owner stallRecoveryCoordinator] markStallEndedAndReturnDuration];[RuntimeDiagnostics.shared recordEvent:@"playback_stall_recovery_skipped" category:@"playback" fields:@{@"player":eng,@"correlation_id":owner.diagnosticTraceID?:@"",@"playback_attempt_id":owner.playbackAttemptID?:@"",@"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex),@"reason":skipReason,@"stalled_position_seconds":@(stalledAt),@"current_position_seconds":@(isfinite(position)?position:-1),@"still_loading":@(owner.cicadaAdapter.loading),@"attempts_used":@(owner.stallRecoveryAttempts)}];return;}
            owner.stallRecoveryAttempts++;
            if(![owner executeStallRecoveryAtPosition:stalledAt engine:eng]){
                owner.pendingQualitySeekTime=@(stalledAt);owner.pendingQualityWasPlaying=YES;owner.pendingQualityRestorePlaybackState=YES;owner.pendingResolutionReason=@"stall_recovery";
                [RuntimeDiagnostics.shared recordEvent:@"playback_stall_recovery_started" category:@"playback" fields:@{@"player":eng,@"playback_attempt_id":owner.playbackAttemptID?:@"",@"correlation_id":owner.diagnosticTraceID?:@"",@"attempt":@(owner.stallRecoveryAttempts),@"stalled_position_seconds":@(stalledAt),@"current_position_seconds":@(isfinite(position)?position:-1),@"still_loading":@(owner.cicadaAdapter.loading)}];
                [owner resolveAndPlay];
            }
        });
    }
    if(loading){self.status.text=[NSString stringWithFormat:@"正在缓冲 · 等待 %@",[self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"MPV":@"CicadaPlayer"];self.status.accessibilityLabel=self.status.text;[self.spinner startAnimating];}
    else if(self.videoFrameReady){self.status.text=[NSString stringWithFormat:@"视频首帧已就绪 · %@ 正在播放",[self.cicadaAdapter isKindOfClass:[MediaPlaybackMPVAdapter class]]?@"MPV":@"CicadaPlayer"];self.status.accessibilityLabel=self.status.text;[self.spinner stopAnimating];}
}
- (void)cicadaAdapterDidSeek:(id)adapter {
    if(adapter!=self.cicadaAdapter)return;
    [self updateSkipButtonForCurrentPosition];[self updateNowPlayingInfoCenter];[[PlaybackCoordinator shared] refreshRemoteCommandAvailability];
}
- (void)playerItemFailed:(NSNotification *)notification {if(!NSThread.isMainThread){NSNotification *note=notification;__weak typeof(self) weakSelf=self;dispatch_async(dispatch_get_main_queue(),^{[weakSelf playerItemFailed:note];});return;}if(notification.object!=self.observedItem||notification.object!=self.player.currentItem)return;NSError *error=notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey]?:self.observedItem.error;[self recordPlaybackFailureForItem:self.observedItem error:error stage:@"failed_to_play_to_end"]; }
- (void)retryCurrentEpisode {
    self.playbackSuspendedForVisibility=NO;
    [RuntimeDiagnostics.shared recordEvent:@"playback_retry_requested" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"retry_source":@"user_action",@"had_resolved_result":@(self.result!=nil),@"had_media_address":@([self.result[@"url"] isKindOfClass:NSString.class]&&[self.result[@"url"] length]>0)}];
    [self persistPlaybackProgress];self.stallRecoveryAttempts=0;[self resetAutomaticFallbackLines];
    self.playbackWantsPlayback=YES;
    self.playbackIntentGeneration++;
    NSURL *address=[NSURL URLWithString:[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:@""];
    if(address.isFileURL){self.attemptedRoutes=0;[self playResult:self.result];return;}
    self.pendingResolutionReason=@"manual_retry";[self resolveAndPlay];
}
- (void)tryNativePlayback {
    if(!self.awaitingWebPlaybackReturn||![self.result[@"url"] isKindOfClass:NSString.class])return;
    NSMutableDictionary *candidate=[self.result mutableCopy];candidate[@"parse"]=@0;candidate[@"jx"]=@0;candidate[@"requiresWebPlayback"]=@NO;
    [RuntimeDiagnostics.shared recordEvent:@"playback_method_fallback_selected" category:@"playback" fields:@{@"method":@"avplayer",@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"correlation_id":self.diagnosticTraceID?:@""}];
    self.awaitingWebPlaybackReturn=NO;[self playResult:candidate];
}
- (void)selectLine:(UIButton *)sender {
    if(sender.tag<0||sender.tag>=self.lines.count||sender.tag==self.lineIndex)return;
    self.playbackSuspendedForVisibility=NO;
    NSInteger previousLine=self.lineIndex;NSArray *oldEpisodes=self.episodes;NSDictionary *oldEpisode=self.episodeIndex>=0&&self.episodeIndex<oldEpisodes.count?oldEpisodes[self.episodeIndex]:nil;NSString *oldID=[oldEpisode[@"id"] description]?:@"",*oldName=[[oldEpisode[@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]?:@"";NSInteger oldIndex=self.episodeIndex;
    [self persistPlaybackProgress];self.lineIndex=sender.tag;NSArray *newEpisodes=self.episodes;NSInteger matched=-1;
    for(NSUInteger index=0;index<newEpisodes.count;index++){NSDictionary *candidate=newEpisodes[index];if(oldID.length&&[[candidate[@"id"] description] isEqual:oldID]){matched=index;break;}}
    if(matched<0&&oldName.length)for(NSUInteger index=0;index<newEpisodes.count;index++){NSString *name=[[newEpisodes[index][@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if([name localizedCaseInsensitiveCompare:oldName]==NSOrderedSame){matched=index;break;}}
    if(matched<0&&oldName.length){NSArray<NSString *> *pats=@[@"(?i)s\\d+\\s*e\\s*0*(\\d{1,4})",@"(?i)(?:第\\s*)?0*(\\d{1,4})\\s*(?:集|话|期)",@"(?i)(?:episode|ep)\\s*0*(\\d{1,4})",@"^\\s*0*(\\d{1,4})\\s*$"];NSString *(^epNum)(NSString *)=^(NSString *t){for(NSString *p in pats){NSTextCheckingResult *m=[[NSRegularExpression regularExpressionWithPattern:p options:0 error:NULL] firstMatchInString:t options:0 range:NSMakeRange(0,t.length)];if(m.numberOfRanges>1)return [NSString stringWithFormat:@"%ld",(long)[[t substringWithRange:[m rangeAtIndex:1]] integerValue]];}return @"";};NSString *want=epNum(oldName);if(want.length)for(NSUInteger index=0;index<newEpisodes.count;index++){NSString *cn=[[newEpisodes[index][@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if([epNum(cn) isEqualToString:want]){matched=(NSInteger)index;break;}}}
    BOOL exactMatch=matched>=0;
    if(!exactMatch){self.episodeIndex=-1;self.result=nil;self.pendingQualitySeekTime=nil;self.pendingPlaybackSeekTime=nil;self.pendingQualityRestorePlaybackState=NO;self.generation++;[self.client cancel];[self.hedgedClient cancel];self.hedgedClient=nil;if(self.resolving){self.resolving=NO;}[self clearCurrentPlayerItem];[self resetAutomaticFallbackLines];[self buildLines];[self updateEpisodeTitle];[self.spinner stopAnimating];self.status.text=@"线路已切换 · 未能按名称确认分集（无法确认对应分集），请点选集重新选择";self.status.accessibilityLabel=self.status.text;[self setRetryAvailable:NO];return;}
    NSTimeInterval current=[self activeEngineCurrentPosition];BOOL wasPlaying=[self isCicadaEngineActive]?self.cicadaAdapter.state==MediaPlaybackCicadaAdapterStatePlaying:self.player.timeControlStatus==AVPlayerTimeControlStatusPlaying;if(isfinite(current)&&current>=0){self.pendingQualitySeekTime=@(MAX(0,current));self.pendingQualityWasPlaying=wasPlaying;self.pendingQualityRestorePlaybackState=YES;}else{self.pendingQualitySeekTime=nil;self.pendingQualityRestorePlaybackState=NO;}self.episodeIndex=matched;[self resetAutomaticFallbackLines];
    [RuntimeDiagnostics.shared recordEvent:@"playback_line_selected" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"from_line_index":@(previousLine),@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"line_count":@(self.lines.count),@"episode_count":@(newEpisodes.count),@"episode_matched":@(exactMatch),@"position_preserved":@(self.pendingQualitySeekTime!=nil),@"was_playing":@(wasPlaying),@"selection_source":@"player_ui"}];
    self.stallRecoveryAttempts=0;self.pendingResolutionReason=@"line_switch";[self buildLines];[self updateEpisodeTitle];[self resolveAndPlay];
}
- (void)resetAutomaticFallbackLines {
    NSArray *episodes=self.episodes;
    BOOL selectedPrefetch=self.prefetchInFlight&&self.prefetchRequestedLineIndex==self.lineIndex&&self.prefetchRequestedEpisodeIndex==self.episodeIndex&&self.episodeIndex>=0&&self.episodeIndex<(NSInteger)episodes.count&&[self.prefetchRequestedIdentity isEqual:[self prefetchIdentityForEpisode:episodes[(NSUInteger)self.episodeIndex]]];
    if(!selectedPrefetch){self.prefetchGeneration++;[self.prefetchClient cancel];self.prefetchInFlight=NO;self.promotedPrefetchCompletion=nil;}
    [self.hedgedClient cancel];self.hedgedClient=nil;self.hedgedEpisodeResult=nil;self.hedgedLineIndex=-1;self.hedgedEpisodeIndex=-1;self.hedgedAt=0;
    self.automaticFallbackTriedLineIndexes=[NSMutableIndexSet indexSet];
    self.automaticFallbackTriedAlternateIndexes=[NSMutableIndexSet indexSet];
    [[self stallRecoveryCoordinator] reset];
    if(self.lineIndex>=0&&self.lineIndex<self.lines.count)[self.automaticFallbackTriedLineIndexes addIndex:(NSUInteger)self.lineIndex];
}
- (void)scheduleHedgedBackupLineResolutionForGeneration:(NSUInteger)generation {
    NSArray *lines=self.lines,*episodes=self.episodes;
    if(lines.count<2||self.lineIndex<0||self.lineIndex>=(NSInteger)lines.count||self.episodeIndex<0||self.episodeIndex>=(NSInteger)episodes.count)return;
    if(!MediaSourceUsesNativeCatalogAPI(self.context[@"source"]))return;
    NSString *sourceID=[self.context[@"source"][@"id"] isKindOfClass:NSString.class]?self.context[@"source"][@"id"]:@"";
    NSString *currentLineID=[lines[(NSUInteger)self.lineIndex][@"id"] description]?:@"";
    NSString *currentHealthKey=[MediaSourceHealthStore.shared lineHealthKeyForSourceID:sourceID lineID:currentLineID];
    BOOL currentDeprioritized=[MediaSourceHealthStore.shared isDeprioritizedSourceID:currentHealthKey];
    NSTimeInterval hedgeDelay=currentDeprioritized?0.4:0.8;
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(hedgeDelay*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        MediaPlaybackViewController *owner=weakSelf;
        if(!owner||generation!=owner.generation||!owner.resolving)return;
        NSArray *curLines=owner.lines,*curEpisodes=owner.episodes;
        if(curLines.count<2||owner.lineIndex<0||owner.lineIndex>=(NSInteger)curLines.count||owner.episodeIndex<0||owner.episodeIndex>=(NSInteger)curEpisodes.count)return;
        NSDictionary *currentEpisode=curEpisodes[(NSUInteger)owner.episodeIndex];
        NSString *episodeID=[currentEpisode[@"id"] description]?:@"";
        NSString *episodeName=[[currentEpisode[@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]?:@"";
        NSInteger chosenLine=-1,chosenEpisode=-1;
        for(NSUInteger pass=0;pass<2&&chosenLine<0;pass++){
            for(NSUInteger offset=1;offset<curLines.count;offset++){
                NSUInteger candLine=((NSUInteger)owner.lineIndex+offset)%curLines.count;
                if([owner.automaticFallbackTriedLineIndexes containsIndex:candLine])continue;
                NSString *candLineID=[curLines[candLine][@"id"] description]?:@"";
                NSString *candLineName=[curLines[candLine][@"name"] description]?:@"";
                if([candLineID containsString:@"试看"]||[candLineID.lowercaseString containsString:@"preview"]||[candLineName containsString:@"试看"]||[candLineName.lowercaseString containsString:@"preview"])continue;
                NSString *candKey=[MediaSourceHealthStore.shared lineHealthKeyForSourceID:sourceID lineID:candLineID];
                if(pass==0&&[MediaSourceHealthStore.shared isDeprioritizedSourceID:candKey])continue;
                NSArray *candEpisodes=[curLines[candLine][@"episodes"] isKindOfClass:NSArray.class]?curLines[candLine][@"episodes"]:@[];
                NSInteger matchEp=-1;
                if(episodeID.length)for(NSUInteger i=0;i<candEpisodes.count;i++)if([[candEpisodes[i][@"id"] description] isEqual:episodeID]){matchEp=(NSInteger)i;break;}
                if(matchEp<0&&episodeName.length)for(NSUInteger i=0;i<candEpisodes.count;i++){
                    NSString *cName=[[candEpisodes[i][@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                    if([cName localizedCaseInsensitiveCompare:episodeName]==NSOrderedSame){matchEp=(NSInteger)i;break;}
                }
                if(matchEp>=0){chosenLine=(NSInteger)candLine;chosenEpisode=matchEp;break;}
            }
        }
        if(chosenLine<0||chosenEpisode<0)return;
        NSDictionary *targetLine=curLines[(NSUInteger)chosenLine];
        NSArray *targetEpisodes=[targetLine[@"episodes"] isKindOfClass:NSArray.class]?targetLine[@"episodes"]:@[];
        if(chosenEpisode>=(NSInteger)targetEpisodes.count)return;
        NSDictionary *targetEpisode=targetEpisodes[(NSUInteger)chosenEpisode];
        NSString *vodTitle=[owner.context[@"detail"][@"name"] isKindOfClass:NSString.class]&&[owner.context[@"detail"][@"name"] length]?owner.context[@"detail"][@"name"]:([owner.context[@"item"][@"name"] isKindOfClass:NSString.class]?owner.context[@"item"][@"name"]:@"");
        NSMutableDictionary *hedgeArgs=[@{@"id":targetEpisode[@"id"]?:@"",@"lineId":targetLine[@"id"]?:@"",@"parserID":MediaPlaybackSelectedParserID(owner.context),@"vodName":vodTitle,@"episodeName":[targetEpisode[@"name"] description]?:@"",@"episodeIndex":@(chosenEpisode),@"allowPublicMediaResolvers":@([NSUserDefaults.standardUserDefaults boolForKey:@"cctv.allowPublicMediaResolvers"]),@"detailId":owner.context[@"detail"][@"id"]?:owner.context[@"item"][@"id"]?:@""} mutableCopy];
        NSString *provider=owner.context[@"provider"];if(provider.length)hedgeArgs[@"provider"]=provider;
        [owner.hedgedClient cancel];
        owner.hedgedClient=MediaPlaybackClientForSource(owner.context[@"source"]?:@{});
        CFTimeInterval hedgeStarted=CACurrentMediaTime();
        [owner.hedgedClient call:@"play" arguments:hedgeArgs correlationID:owner.diagnosticTraceID completion:^(id res,NSError *err){
            MediaPlaybackViewController *strongOwner=weakSelf;
            if(!strongOwner||generation!=strongOwner.generation)return;
            NSString *candLineID=[targetLine[@"id"] description]?:@"";
            if(!err&&[res isKindOfClass:NSDictionary.class]&&[res[@"url"] isKindOfClass:NSString.class]&&[res[@"url"] length]>0){
                [MediaSourceHealthStore.shared recordLineResolutionForSourceID:sourceID lineID:candLineID success:YES elapsed:CACurrentMediaTime()-hedgeStarted];
                strongOwner.hedgedEpisodeResult=res;
                strongOwner.hedgedLineIndex=chosenLine;
                strongOwner.hedgedEpisodeIndex=chosenEpisode;
                strongOwner.hedgedAt=CACurrentMediaTime();
            } else {
                [MediaSourceHealthStore.shared recordLineResolutionForSourceID:sourceID lineID:candLineID success:NO elapsed:CACurrentMediaTime()-hedgeStarted];
            }
        }];
    });
}
- (BOOL)tryNextAlternateForAutomaticFallback:(NSString *)reason {
    NSArray *alternates=[self.result[@"alternates"] isKindOfClass:NSArray.class]?self.result[@"alternates"]:@[];
    if(alternates.count<2)return NO;
    if(!self.automaticFallbackTriedAlternateIndexes)self.automaticFallbackTriedAlternateIndexes=[NSMutableIndexSet indexSet];
    NSInteger currentAlt=self.selectedAlternateIndex>=0&&self.selectedAlternateIndex<(NSInteger)alternates.count?self.selectedAlternateIndex:0;
    [self.automaticFallbackTriedAlternateIndexes addIndex:(NSUInteger)currentAlt];
    NSUInteger limit=MIN(alternates.count,(NSUInteger)5);
    if(self.automaticFallbackTriedAlternateIndexes.count>=limit)return NO;
    NSURL *failedOrigURL=MediaPlaybackOriginalSourceURL(self.result);
    NSString *failedAltHost=failedOrigURL.host.lowercaseString?:@"";
    NSString *failedAltExt=failedOrigURL.pathExtension.lowercaseString?:@"";
    for(NSUInteger pass=0;pass<2;pass++){
      for(NSUInteger offset=1;offset<alternates.count;offset++){
        NSUInteger candidateIndex=((NSUInteger)currentAlt+offset)%alternates.count;
        if([self.automaticFallbackTriedAlternateIndexes containsIndex:candidateIndex])continue;
        if(pass==0&&failedAltHost.length){
            NSDictionary *peekAlt=[alternates[candidateIndex] isKindOfClass:NSDictionary.class]?alternates[candidateIndex]:nil;
            NSString *peekRaw=[peekAlt[@"originalURL"] isKindOfClass:NSString.class]?peekAlt[@"originalURL"]:([peekAlt[@"url"] isKindOfClass:NSString.class]?peekAlt[@"url"]:@"");
            NSURL *peekURL=[NSURL URLWithString:peekRaw];
            if([peekURL.host.lowercaseString isEqualToString:failedAltHost]&&[(peekURL.pathExtension.lowercaseString?:@"") isEqualToString:failedAltExt])continue;
        }
        NSDictionary *alternate=[alternates[candidateIndex] isKindOfClass:NSDictionary.class]?alternates[candidateIndex]:nil;
        NSString *url=[alternate[@"url"] isKindOfClass:NSString.class]?alternate[@"url"]:@"";
        if(!url.length){[self.automaticFallbackTriedAlternateIndexes addIndex:candidateIndex];continue;}
        [self.automaticFallbackTriedAlternateIndexes addIndex:candidateIndex];
        NSString *originalURL=[alternate[@"originalURL"] isKindOfClass:NSString.class]?alternate[@"originalURL"]:url;
        if(!self.basePlaybackHeaders){NSDictionary *base=[self.result[@"baseHeaders"] isKindOfClass:NSDictionary.class]?self.result[@"baseHeaders"]:MediaPlaybackHeadersFromResult(self.result);self.basePlaybackHeaders=base.copy;}
        NSDictionary *parentResult=self.result;self.selectedAlternateIndex=(NSInteger)candidateIndex;
        NSMutableDictionary *selected=[parentResult mutableCopy];selected[@"url"]=url;selected[@"originalURL"]=originalURL;selected[@"selectedAlternateIndex"]=@(self.selectedAlternateIndex);[selected removeObjectForKey:@"headerBytes"];
        NSMutableDictionary *headers=[MediaPlaybackHeadersScopedToURL(MediaPlaybackHeadersFromResult(parentResult),MediaPlaybackOriginalSourceURL(parentResult),[NSURL URLWithString:originalURL]) mutableCopy];
        [headers addEntriesFromDictionary:MediaPlaybackHeadersFromResult(alternate)];
        selected[@"headers"]=headers.copy;[selected removeObjectForKey:@"header"];
        for(NSString *key in @[@"format",@"mediaType",@"playbackType",@"contentType",@"content_type",@"mimeType",@"mime",@"playbackEngine",@"nativePlayable",@"directMedia",@"requiresWebPlayback",@"parse",@"jx",@"dashRemuxed",@"videoCodec",@"capabilityStatus",@"capabilityReason",@"capabilityReasonMessage"]){[selected removeObjectForKey:key];if(alternate[key]!=nil)selected[key]=alternate[key];}
        NSString *candidateName=[alternate[@"name"] isKindOfClass:NSString.class]&&[alternate[@"name"] length]?alternate[@"name"]:[NSString stringWithFormat:@"清晰度 %lu",(unsigned long)candidateIndex+1];
        [RuntimeDiagnostics.shared recordEvent:@"playback_auto_alternate_fallback" category:@"playback" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"from_alternate_index":@(currentAlt),@"alternate_index":@(candidateIndex),@"alternate_count":@(alternates.count),@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex),@"reason":reason?:@"automatic_compatibility"}];
        self.status.text=[NSString stringWithFormat:@"当前档位未就绪 · 正在尝试切换至 %@",candidateName];
        self.status.accessibilityLabel=self.status.text;[self.spinner startAnimating];
        if(!self.pendingQualitySeekTime&&self.pendingPlaybackSeekTime)self.pendingQualitySeekTime=self.pendingPlaybackSeekTime;
        self.attemptedRoutes=0;[self playResult:selected];
        return YES;
      }
    }
    return NO;
}
- (BOOL)tryNextLineForAutomaticFallback:(NSString *)reason {
    if([self tryNextAlternateForAutomaticFallback:reason])return YES;
    NSArray *lines=self.lines;NSUInteger lineCount=lines.count;
    if(lineCount<2||self.lineIndex<0||self.lineIndex>=lines.count)return NO;
    if(!self.automaticFallbackTriedLineIndexes)[self resetAutomaticFallbackLines];
    NSUInteger limit=MIN(lineCount,CCTVAutomaticRouteFallbackLimit);
    if(self.automaticFallbackTriedLineIndexes.count>=limit)return NO;
    NSInteger previousLine=self.lineIndex,previousEpisode=self.episodeIndex;
    NSArray *previousEpisodes=self.episodes;
    NSDictionary *currentEpisode=previousEpisode>=0&&previousEpisode<previousEpisodes.count?previousEpisodes[previousEpisode]:nil;
    NSString *episodeID=[currentEpisode[@"id"] description]?:@"";
    NSString *episodeName=[[currentEpisode[@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]?:@"";
    for(NSUInteger offset=1;offset<lineCount;offset++){
        NSUInteger candidateLine=((NSUInteger)previousLine+offset)%lineCount;
        if([self.automaticFallbackTriedLineIndexes containsIndex:candidateLine])continue;
        NSArray *candidateEpisodes=[lines[candidateLine][@"episodes"] isKindOfClass:NSArray.class]?lines[candidateLine][@"episodes"]:@[];
        if(!candidateEpisodes.count){[self.automaticFallbackTriedLineIndexes addIndex:candidateLine];continue;}
        NSInteger candidateEpisode=-1;
        if(episodeID.length)for(NSUInteger index=0;index<candidateEpisodes.count;index++)if([[candidateEpisodes[index][@"id"] description] isEqual:episodeID]){candidateEpisode=(NSInteger)index;break;}
        if(candidateEpisode<0&&episodeName.length)for(NSUInteger index=0;index<candidateEpisodes.count;index++){
            NSString *candidateName=[[candidateEpisodes[index][@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if([candidateName localizedCaseInsensitiveCompare:episodeName]==NSOrderedSame){candidateEpisode=(NSInteger)index;break;}
        }
        if(candidateEpisode<0&&episodeName.length){ // 集数号兜底：不同线路同一集可能写成 S1E05 / 第5集 / EP05，用与 MediaPlaybackEpisodeNumber 相同的正则抽取集号再比对。
            NSArray<NSString *> *episodeNumberPatterns=@[@"(?i)s\\d+\\s*e\\s*0*(\\d{1,4})",@"(?i)(?:第\\s*)?0*(\\d{1,4})\\s*(?:集|话|期)",@"(?i)(?:episode|ep)\\s*0*(\\d{1,4})",@"^\\s*0*(\\d{1,4})\\s*$"];
            NSString *(^episodeNumberOf)(NSString *)=^(NSString *text){for(NSString *pattern in episodeNumberPatterns){NSRegularExpression *expression=[NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];NSTextCheckingResult *match=[expression firstMatchInString:text options:0 range:NSMakeRange(0,text.length)];if(match.numberOfRanges>1)return [NSString stringWithFormat:@"%ld",(long)[[text substringWithRange:[match rangeAtIndex:1]] integerValue]];}return @"";};
            NSString *wantedNumber=episodeNumberOf(episodeName);if(wantedNumber.length)for(NSUInteger index=0;index<candidateEpisodes.count;index++){NSString *candidateName=[[candidateEpisodes[index][@"name"] description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if([episodeNumberOf(candidateName) isEqualToString:wantedNumber]){candidateEpisode=(NSInteger)index;break;}}
        }
        BOOL episodeMatched=candidateEpisode>=0;

        if(candidateEpisode<0){[self.automaticFallbackTriedLineIndexes addIndex:candidateLine];continue;}
        [self.automaticFallbackTriedLineIndexes addIndex:(NSUInteger)previousLine];
        [self.automaticFallbackTriedLineIndexes addIndex:candidateLine];
        // Preserve a pending seek from an earlier recovery before consulting the
        // failed player, whose clock may have reset during teardown.
        NSNumber *resumePosition=self.pendingQualitySeekTime?:self.pendingPlaybackSeekTime;
        if(!resumePosition){
            NSTimeInterval position=[self activeEngineCurrentPosition];
            if(isfinite(position)&&position>=0)resumePosition=@(position);
        }
        BOOL wasPlaying=self.playbackWantsPlayback;
        self.lineIndex=(NSInteger)candidateLine;self.episodeIndex=candidateEpisode;self.selectedAlternateIndex=-1;
        self.pendingQualitySeekTime=resumePosition;
        self.pendingPlaybackSeekTime=nil;
        self.pendingQualityWasPlaying=wasPlaying;
        self.pendingQualityRestorePlaybackState=resumePosition!=nil;
        self.stallRecoveryAttempts=0;
        self.pendingResolutionReason=reason.length?reason:@"automatic_compatibility";
        [RuntimeDiagnostics.shared recordEvent:@"playback_auto_line_fallback" category:@"playback" fields:@{
            @"correlation_id":self.diagnosticTraceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",
            @"from_line_index":@(previousLine),@"line_index":@(candidateLine),@"line_count":@(lineCount),
            @"from_episode_index":@(previousEpisode),@"episode_index":@(candidateEpisode),
            @"episode_matched":@(episodeMatched),@"reason":self.pendingResolutionReason,
            @"attempted_line_count":@(self.automaticFallbackTriedLineIndexes.count)}];
        [self buildLines];[self updateEpisodeTitle];
        self.status.text=[NSString stringWithFormat:@"当前线路未显示画面 · 正在尝试线路 %lu/%lu",(unsigned long)candidateLine+1,(unsigned long)lineCount];
        self.status.accessibilityLabel=self.status.text;[self.spinner startAnimating];
        // 线路已变更：仅当 hedged 备用解析不是本次要切入的目标 (candidateLine, candidateEpisode) 时才清空，
        // 避免把刚预解析命中的备用线路结果在 resolveAndPlay 消费前抹掉。
        [self.hedgedClient cancel];self.hedgedClient=nil;
        if(self.hedgedLineIndex!=(NSInteger)candidateLine||self.hedgedEpisodeIndex!=candidateEpisode){
            self.hedgedEpisodeResult=nil;self.hedgedLineIndex=-1;self.hedgedEpisodeIndex=-1;self.hedgedAt=0;
        }
        [self resolveAndPlay];return YES;
    }
    return NO;
}
- (void)resolveAndPlay {
    if(MediaPlaybackMPVRouteEnabled())[MediaPlaybackMPVAdapter prewarmSymbolsAsync];
    self.attemptedRoutes=0;
    NSArray *lines=self.lines,*episodes=self.episodes;
    if(self.lineIndex<0||self.lineIndex>=lines.count||self.episodeIndex<0||self.episodeIndex>=episodes.count){
        self.status.text=@"没有可选分集 · 请返回详情页重新加载或更换来源";self.status.accessibilityLabel=self.status.text;
        [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_unavailable" category:@"media_api" fields:@{
            @"correlation_id":self.diagnosticTraceID?:@"",@"service_id":self.context[@"source"][@"id"]?:@"",
            @"provider_id":self.context[@"provider"]?:@"",@"line_index":@(self.lineIndex),
            @"episode_index":@(self.episodeIndex),@"line_count":@(lines.count),@"episode_count":@(episodes.count),
            @"reason":@"selected_index_out_of_range"}];
        return;
    }
    if(UIApplication.sharedApplication.applicationState!=UIApplicationStateActive||self.isAutoAdvancingEpisode){[self activateBackgroundAudioSessionIfNeeded];[self beginBackgroundAutoAdvanceTaskIfNeeded];}
    NSDictionary *line=lines[self.lineIndex],*episode=episodes[self.episodeIndex];NSInteger requestedLineIndex=self.lineIndex,requestedEpisodeIndex=self.episodeIndex;NSString *requestedEpisodeID=[episode[@"id"] description]?:@"";
    self.resolving=YES;self.episodeWebFallbackAvailable=NO;
    NSUInteger generation=++self.generation;
    NSString *reason=self.pendingResolutionReason.length?self.pendingResolutionReason:@"playback_start";
    self.pendingResolutionReason=nil;
    [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_requested" category:@"media_api" fields:@{
        @"correlation_id":self.diagnosticTraceID?:@"",@"service_id":self.context[@"source"][@"id"]?:@"",
        @"provider_id":self.context[@"provider"]?:@"",@"line_index":@(self.lineIndex),
        @"episode_index":@(self.episodeIndex),@"request_generation":@(generation),
        @"line_count":@(lines.count),@"episode_count":@(episodes.count),
        @"episode_has_id":@([[episode[@"id"] description] length]>0),
        @"line_has_id":@([[line[@"id"] description] length]>0),@"resolve_reason":reason}];
    BOOL freshResolution=[reason isEqualToString:@"manual_retry"]||[reason isEqualToString:@"stall_recovery"];
    BOOL promotePrefetch=!freshResolution&&self.prefetchInFlight&&self.prefetchRequestedLineIndex==self.lineIndex&&self.prefetchRequestedEpisodeIndex==self.episodeIndex&&[self.prefetchRequestedIdentity isEqual:[self prefetchIdentityForEpisode:episode]];
    if(freshResolution){[self.prefetchedAsset cancelLoading];self.prefetchedAsset=nil;self.prefetchedAssetHeaders=nil;self.prefetchedAssetIdentity=nil;}
    self.result=nil;self.basePlaybackHeaders=nil;self.selectedAlternateIndex=-1;self.automaticFallbackTriedAlternateIndexes=[NSMutableIndexSet indexSet];
    [self buildQualityButtons];[self setRetryAvailable:NO];[self clearCurrentPlayerItemPreservingPrefetch:promotePrefetch];
    [self.spinner startAnimating];self.status.text=[NSString stringWithFormat:@"正在解析 %@…",episode[@"name"]?:@"当前分集"];
    self.status.accessibilityLabel=self.status.text;
    if(self.hedgedEpisodeResult&&self.hedgedLineIndex==self.lineIndex&&self.hedgedEpisodeIndex==self.episodeIndex&&(CACurrentMediaTime()-self.hedgedAt)<90.0&&![reason isEqualToString:@"manual_retry"]&&![reason isEqualToString:@"stall_recovery"]){
        NSDictionary *hedgedResult=self.hedgedEpisodeResult;
        self.hedgedEpisodeResult=nil;self.hedgedLineIndex=-1;self.hedgedEpisodeIndex=-1;self.hedgedAt=0;
        self.resolving=NO;[self.spinner stopAnimating];
        [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_succeeded" category:@"media_api" fields:@{
            @"correlation_id":self.diagnosticTraceID?:@"",@"service_id":self.context[@"source"][@"id"]?:@"",
            @"provider_id":self.context[@"provider"]?:@"",@"line_index":@(self.lineIndex),
            @"episode_index":@(self.episodeIndex),@"request_generation":@(generation),
            @"hedged_promoted":@YES,
            @"result_has_media_url":@([hedgedResult[@"url"] isKindOfClass:NSString.class]&&[hedgedResult[@"url"] length]>0),
            @"result_parse_mode":@([hedgedResult[@"parse"] respondsToSelector:@selector(integerValue)]?[hedgedResult[@"parse"] integerValue]:0),
            @"result_alternate_count":@([hedgedResult[@"alternates"] isKindOfClass:NSArray.class]?[hedgedResult[@"alternates"] count]:0)}];
        self.status.text=@"";[self playResult:hedgedResult];
        return;
    }
    if(self.prefetchedEpisodeResult&&self.prefetchedLineIndex==self.lineIndex&&self.prefetchedEpisodeIndex==self.episodeIndex&&[self.prefetchedEpisodeIdentity isEqual:[self prefetchIdentityForEpisode:self.episodes[(NSUInteger)self.episodeIndex]]]&&(CACurrentMediaTime()-self.prefetchedAt)<120.0&&![reason isEqualToString:@"manual_retry"]&&![reason isEqualToString:@"stall_recovery"]){
        NSDictionary *cachedResult=self.prefetchedEpisodeResult;
        self.prefetchedEpisodeResult=nil;self.prefetchedLineIndex=-1;self.prefetchedEpisodeIndex=-1;
        self.resolving=NO;[self.spinner stopAnimating];
        [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_succeeded" category:@"media_api" fields:@{
            @"correlation_id":self.diagnosticTraceID?:@"",@"service_id":self.context[@"source"][@"id"]?:@"",
            @"provider_id":self.context[@"provider"]?:@"",@"line_index":@(self.lineIndex),
            @"episode_index":@(self.episodeIndex),@"request_generation":@(generation),
            @"result_has_media_url":@([cachedResult[@"url"] isKindOfClass:NSString.class]&&[cachedResult[@"url"] length]>0),
            @"result_parse_mode":@([cachedResult[@"parse"] respondsToSelector:@selector(integerValue)]?[cachedResult[@"parse"] integerValue]:0),
            @"result_alternate_count":@([cachedResult[@"alternates"] isKindOfClass:NSArray.class]?[cachedResult[@"alternates"] count]:0)}];
        self.status.text=@"";[self playResult:cachedResult];
        return;
    }
    NSString *vodTitle=[self.context[@"detail"][@"name"] isKindOfClass:NSString.class]&&[self.context[@"detail"][@"name"] length]?self.context[@"detail"][@"name"]:([self.context[@"item"][@"name"] isKindOfClass:NSString.class]?self.context[@"item"][@"name"]:@"");NSMutableDictionary *args=[@{@"id":episode[@"id"]?:@"",@"lineId":line[@"id"]?:@"",@"parserID":MediaPlaybackSelectedParserID(self.context),@"vodName":vodTitle,@"episodeName":[episode[@"name"] description]?:@"",@"episodeIndex":@(self.episodeIndex),@"allowPublicMediaResolvers":@([NSUserDefaults.standardUserDefaults boolForKey:@"cctv.allowPublicMediaResolvers"]),@"detailId":self.context[@"detail"][@"id"]?:self.context[@"item"][@"id"]?:@""} mutableCopy];
    NSString *provider=self.context[@"provider"];if(provider.length)args[@"provider"]=provider;
    __weak typeof(self) weakSelf=self;
    [self.client cancel];
    CFTimeInterval resolutionStartedAt=CACurrentMediaTime();
    void (^completion)(id,NSError *)=^(id result,NSError *error){
        MediaPlaybackViewController *owner=weakSelf;if(!owner)return;
        NSArray *activeEpisodes=owner.episodes;NSString *activeEpisodeID=(owner.episodeIndex>=0&&owner.episodeIndex<(NSInteger)activeEpisodes.count)?([activeEpisodes[(NSUInteger)owner.episodeIndex][@"id"] description]?:@""):@"";BOOL selectionMismatch=(owner.lineIndex!=requestedLineIndex||owner.episodeIndex!=requestedEpisodeIndex||(requestedEpisodeID.length&&![activeEpisodeID isEqualToString:requestedEpisodeID]));if(generation!=owner.generation||selectionMismatch){
            [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_response_discarded" category:@"media_api" fields:@{
                @"correlation_id":owner.diagnosticTraceID?:@"",@"service_id":owner.context[@"source"][@"id"]?:@"",
                @"request_generation":@(generation),@"current_generation":@(owner.generation),@"reason":@"superseded_selection"}];
            return;
        }
        owner.resolving=NO;[owner.spinner stopAnimating];
        if(error||![result isKindOfClass:NSDictionary.class]){
            NSMutableDictionary *fields=[@{
                @"correlation_id":owner.diagnosticTraceID?:@"",@"service_id":owner.context[@"source"][@"id"]?:@"",
                @"provider_id":owner.context[@"provider"]?:@"",@"line_index":@(owner.lineIndex),
                @"episode_index":@(owner.episodeIndex),@"request_generation":@(generation),
                @"error_domain":error.domain?:@"",@"error_code":@(error.code),
                @"error_message":error.localizedDescription?:@"",@"result_received":@([result isKindOfClass:NSDictionary.class])} mutableCopy];
            if([error.userInfo[@"service_request_id"] isKindOfClass:NSString.class])fields[@"service_request_id"]=error.userInfo[@"service_request_id"];
            if([error.userInfo[@"service_failure_stage"] isKindOfClass:NSString.class])fields[@"service_failure_stage"]=error.userInfo[@"service_failure_stage"];
            NSArray *currentEpisodes=owner.episodes;
            NSDictionary *currentEpisode=owner.episodeIndex>=0&&owner.episodeIndex<currentEpisodes.count?currentEpisodes[owner.episodeIndex]:nil;
            NSString *pluginCode=[error.userInfo[@"plugin_error_code"] isKindOfClass:NSString.class]?error.userInfo[@"plugin_error_code"]:@"";
            BOOL noMediaFailure=[pluginCode isEqualToString:@"NO_MEDIA"]||[error.userInfo[@"service_failure_stage"] isEqual:@"no_media"];
            NSURL *pageURL=noMediaFailure?MediaPlaybackEpisodePageFallbackURL(currentEpisode):nil;
            owner.episodeWebFallbackAvailable=pageURL!=nil;
            if(pageURL){
                [RuntimeDiagnostics.shared recordEvent:@"episode_web_fallback_available" category:@"playback" fields:@{
                    @"correlation_id":owner.diagnosticTraceID?:@"",@"service_id":owner.context[@"source"][@"id"]?:@"",
                    @"line_index":@(owner.lineIndex),@"episode_index":@(owner.episodeIndex),
                    @"failure_code":@"NO_MEDIA",@"fallback_kind":@"episode_page",@"source_host":pageURL.host.lowercaseString?:@""}];
            }
            [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_failed" category:@"media_api" fields:fields];
            if([owner tryNextLineForAutomaticFallback:@"episode_resolve_failed"])return;
            if(owner.episodeWebFallbackAvailable&&pageURL){
                NSMutableDictionary *sniffCandidate=[@{@"url":pageURL.absoluteString,@"originalURL":pageURL.absoluteString,@"parse":@1,@"requiresWebPlayback":@YES} mutableCopy];
                [owner sniffNativeStreamFromPageResult:sniffCandidate playerGeneration:++owner.playerGeneration];
                return;
            }
            [owner endBackgroundAutoAdvanceTaskIfNeeded];
            owner.status.text=owner.episodeWebFallbackAvailable?@"来源未解析出媒体地址 · 请重试或切换线路":(error.localizedDescription?:@"来源没有返回可播放结果");
            owner.status.accessibilityLabel=owner.status.text;[owner setRetryAvailable:YES];
            return;
        }
        [RuntimeDiagnostics.shared recordEvent:@"episode_resolve_succeeded" category:@"media_api" fields:@{
            @"correlation_id":owner.diagnosticTraceID?:@"",@"service_id":owner.context[@"source"][@"id"]?:@"",
            @"provider_id":owner.context[@"provider"]?:@"",@"line_index":@(owner.lineIndex),
            @"episode_index":@(owner.episodeIndex),@"request_generation":@(generation),
            @"resolve_elapsed_ms":@((NSInteger)((CACurrentMediaTime()-resolutionStartedAt)*1000)),@"prefetch_promoted":@(promotePrefetch),
            @"result_has_media_url":@([result[@"url"] isKindOfClass:NSString.class]&&[result[@"url"] length]>0),
            @"result_parse_mode":@([result[@"parse"] respondsToSelector:@selector(integerValue)]?[result[@"parse"] integerValue]:0),
            @"result_alternate_count":@([result[@"alternates"] isKindOfClass:NSArray.class]?[result[@"alternates"] count]:0)}];
        [owner.hedgedClient cancel];owner.hedgedClient=nil;
        NSString *resolvedSourceID=[owner.context[@"source"][@"id"] isKindOfClass:NSString.class]?owner.context[@"source"][@"id"]:@"";
        [MediaSourceHealthStore.shared recordLineResolutionForSourceID:resolvedSourceID lineID:[line[@"id"] description]?:@"" success:YES elapsed:CACurrentMediaTime()-resolutionStartedAt];
        owner.status.text=@"";[owner playResult:result];
    };
    if(promotePrefetch){
        self.promotedPrefetchCompletion=completion;
        [RuntimeDiagnostics.shared recordEvent:@"episode_prefetch_promoted" category:@"media_api" fields:@{@"correlation_id":self.diagnosticTraceID?:@"",@"request_generation":@(generation),@"line_index":@(self.lineIndex),@"episode_index":@(self.episodeIndex)}];
        return;
    }
    [self scheduleHedgedBackupLineResolutionForGeneration:generation];
    [self.client call:@"play" arguments:args correlationID:self.diagnosticTraceID completion:completion];
}
- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    if(!self.isViewLoaded)return;
    self.view.overrideUserInterfaceStyle=self.overrideUserInterfaceStyle;
    self.view.backgroundColor=HostBackground();
    self.view.tintColor=HostAccent();
    HostStyleGlassCard(self.controlPanel,18);
    self.qualityLabel.textColor=HostSecondaryText();
    self.episodeTitle.textColor=HostText();
    self.status.textColor=HostSecondaryText();
    HostStylePillButton(self.episodeButton,YES);MediaPlaybackApplyScaledPillFont(self.episodeButton);
    if(self.nextEpisodeButton){HostStylePillButton(self.nextEpisodeButton,NO);MediaPlaybackApplyScaledPillFont(self.nextEpisodeButton);}
    HostStylePillButton(self.playbackSpeedButton,NO);MediaPlaybackApplyScaledPillFont(self.playbackSpeedButton);
    HostStylePillButton(self.skipButton,YES);MediaPlaybackApplyScaledPillFont(self.skipButton);
    HostStylePillButton(self.inlineRetryButton,YES);MediaPlaybackApplyScaledPillFont(self.inlineRetryButton);
    HostStylePillButton(self.inlineWebButton,NO);MediaPlaybackApplyScaledPillFont(self.inlineWebButton);
    HostStylePillButton(self.inlineOptionsButton,NO);MediaPlaybackApplyScaledPillFont(self.inlineOptionsButton);
    [self buildLines];
    [self buildQualityButtons];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection])[self reloadThemeAppearance];
}
- (NSString *)prefetchIdentityForEpisode:(NSDictionary *)episode {
    NSArray *parts=@[self.context[@"source"][@"id"]?:@"",self.context[@"detail"][@"id"]?:self.context[@"item"][@"id"]?:@"",self.context[@"provider"]?:@"",MediaPlaybackSelectedParserID(self.context),@(self.lineIndex),[episode[@"id"] description]?:@""];
    NSData *json=[NSJSONSerialization dataWithJSONObject:parts options:0 error:NULL];return json?[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]:@"";
}
- (AVURLAsset *)consumePrefetchedAssetForURL:(NSURL *)url headers:(NSDictionary *)headers {
    NSArray *episodes=self.episodes;
    NSString *identity=self.episodeIndex>=0&&self.episodeIndex<(NSInteger)episodes.count?[self prefetchIdentityForEpisode:episodes[(NSUInteger)self.episodeIndex]]:@"";
    BOOL fresh=self.prefetchedAssetAt>0&&CACurrentMediaTime()-self.prefetchedAssetAt<120.0;
    BOOL matches=fresh&&[self.prefetchedAssetIdentity isEqual:identity]&&[self.prefetchedAsset.URL isEqual:url]&&[self.prefetchedAssetHeaders isEqual:headers];
    AVURLAsset *asset=matches?self.prefetchedAsset:nil;
    if(!matches)[self.prefetchedAsset cancelLoading];
    self.prefetchedAsset=nil;self.prefetchedAssetHeaders=nil;self.prefetchedAssetIdentity=nil;self.prefetchedAssetAt=0;
    return asset;
}
- (AVURLAsset *)assetForPlaybackURL:(NSURL *)url headers:(NSDictionary *)headers {
    return [AVURLAsset URLAssetWithURL:url options:@{@"AVURLAssetHTTPHeaderFieldsKey":headers?:@{},@"AVURLAssetPreferPreciseDurationAndTimingKey":@NO}];
}
- (void)prepareAssetForPrefetchedResult:(NSDictionary *)result identity:(NSString *)identity {
    [self.prefetchedAsset cancelLoading];self.prefetchedAsset=nil;self.prefetchedAssetHeaders=nil;self.prefetchedAssetIdentity=nil;self.prefetchedAssetAt=0;
    if([self playbackBufferConstrained])return;
    NSURL *url=[NSURL URLWithString:[result[@"url"] isKindOfClass:NSString.class]?result[@"url"]:@""];
    if(!url||(![MediaCapabilityNetworkTransports() containsObject:url.scheme.lowercaseString]&&!MediaCapabilityIsStreamURL(url))||!url.host.length||url.user.length||url.password.length)return;
    // Custom key loading depends on the active result; do not bind the next
    // episode to the current episode's key delegate while it is still playing.
    if([result[@"drmKey"] isKindOfClass:NSString.class]&&[result[@"drmKey"] length])return;
    if(!MediaPlaybackResultSupportsAVPlayer(result)||MediaPlaybackDecodeRouteNextForResult(result,0)!=MediaPlaybackDecodeRouteAVPlayer)return;
    NSDictionary *headers=MediaPlaybackAVAssetHeaders(result,url);
    self.prefetchedAsset=[self assetForPlaybackURL:url headers:headers];
    self.prefetchedAssetHeaders=headers;self.prefetchedAssetIdentity=identity;self.prefetchedAssetAt=CACurrentMediaTime();
    // Metadata only: keep one reusable asset, never issue blind Range fetches
    // or download whole media. Local HLS relay URLs use the same path as playback.
    [self.prefetchedAsset loadValuesAsynchronouslyForKeys:@[@"playable"] completionHandler:^{}];
}
- (void)prefetchNextEpisodeIfNeeded {
    if([self isRestoringPlaybackPosition])return;
    if(self.resolving||self.prefetchInFlight||!self.videoFrameReady||self.pendingPlaybackSeekTime||self.resumePromptPending||![HostMemoryBudgetCoordinator shouldAllowBackgroundWarmup])return;
    double buffered=self.cicadaAdapter?MAX(0,self.cicadaAdapter.bufferedPosition-self.cicadaAdapter.currentPosition):[self bufferedAheadForItem:self.observedItem];
    BOOL waiting=self.cicadaAdapter?(self.cicadaAdapter.loading||self.cicadaAdapter.state!=MediaPlaybackCicadaAdapterStatePlaying):self.player.timeControlStatus!=AVPlayerTimeControlStatusPlaying;
    BOOL inTailPrefetchWindow=MediaPlaybackShouldPrefetch([self activeEngineCurrentPosition],[self activeEngineDuration],buffered,waiting,[self playbackBufferConstrained]);
    BOOL steadyPreResolve=HostCurrentStreamMode()!=HostStreamStable&&!waiting&&![self playbackBufferConstrained]&&buffered>=2.0&&self->_progressEvidence.observed>=5.0;
    if(!inTailPrefetchWindow&&!steadyPreResolve)return;
    double rate=self.cicadaAdapter?self.cicadaAdapter.rate:self.player.rate;
    if(!MediaPlaybackHasPrefetchReserve(buffered,rate,self.diagnosticStallCount,inTailPrefetchWindow))return;
    if(self.prefetchLastAttemptAt>0&&CACurrentMediaTime()-self.prefetchLastAttemptAt<30)return;
    NSArray *lines=self.lines,*episodes=self.episodes;
    NSInteger nextEpIndex=self.episodeIndex+1;
    if(self.lineIndex<0||self.lineIndex>=(NSInteger)lines.count||nextEpIndex<0||nextEpIndex>=(NSInteger)episodes.count)return;
    if(self.prefetchedEpisodeResult&&self.prefetchedLineIndex==self.lineIndex&&self.prefetchedEpisodeIndex==nextEpIndex&&[self.prefetchedEpisodeIdentity isEqual:[self prefetchIdentityForEpisode:episodes[(NSUInteger)nextEpIndex]]]&&(CACurrentMediaTime()-self.prefetchedAt)<120.0)return;
    NSDictionary *source=[self.context[@"source"] isKindOfClass:NSDictionary.class]?self.context[@"source"]:nil;
    if(!source.count)return;
    NSDictionary *line=lines[(NSUInteger)self.lineIndex],*episode=episodes[(NSUInteger)nextEpIndex];
    NSString *epID=[episode[@"id"] description]?:@"";
    if(!epID.length)return;
    if(!self.prefetchClient)self.prefetchClient=MediaPlaybackClientForSource(source);
    if(!self.prefetchClient)return;
    self.prefetchInFlight=YES;self.prefetchLastAttemptAt=CACurrentMediaTime();
    NSInteger targetLine=self.lineIndex;NSUInteger prefetchGeneration=++self.prefetchGeneration;
    NSString *targetIdentity=[self prefetchIdentityForEpisode:episode];
    self.prefetchRequestedIdentity=targetIdentity;self.prefetchRequestedLineIndex=targetLine;self.prefetchRequestedEpisodeIndex=nextEpIndex;
    NSString *vodTitle=[self.context[@"detail"][@"name"] isKindOfClass:NSString.class]&&[self.context[@"detail"][@"name"] length]?self.context[@"detail"][@"name"]:([self.context[@"item"][@"name"] isKindOfClass:NSString.class]?self.context[@"item"][@"name"]:@"");
    NSMutableDictionary *args=[@{@"id":epID,@"lineId":line[@"id"]?:@"",@"parserID":MediaPlaybackSelectedParserID(self.context),@"vodName":vodTitle,@"episodeName":[episode[@"name"] description]?:@"",@"episodeIndex":@(nextEpIndex),@"allowPublicMediaResolvers":@([NSUserDefaults.standardUserDefaults boolForKey:@"cctv.allowPublicMediaResolvers"]),@"detailId":self.context[@"detail"][@"id"]?:self.context[@"item"][@"id"]?:@""} mutableCopy];
    NSString *provider=self.context[@"provider"];if([provider isKindOfClass:NSString.class]&&provider.length)args[@"provider"]=provider;
    __weak typeof(self) weakSelf=self;
    [self.prefetchClient call:@"play" arguments:args correlationID:self.diagnosticTraceID completion:^(id result,NSError *error){
        MediaPlaybackViewController *owner=weakSelf;if(!owner||prefetchGeneration!=owner.prefetchGeneration)return;
        owner.prefetchInFlight=NO;
        void (^promotedCompletion)(id,NSError *)=owner.promotedPrefetchCompletion;
        owner.promotedPrefetchCompletion=nil;
        if(!error&&[result isKindOfClass:NSDictionary.class]&&[result[@"url"] isKindOfClass:NSString.class]&&[result[@"url"] length]>0){
            owner.prefetchedEpisodeResult=[result copy];
            owner.prefetchedLineIndex=targetLine;
            owner.prefetchedEpisodeIndex=nextEpIndex;
            owner.prefetchedAt=CACurrentMediaTime();owner.prefetchedEpisodeIdentity=targetIdentity;
            [RuntimeDiagnostics.shared recordEvent:@"episode_prefetch_completed" category:@"media_api" fields:@{@"correlation_id":owner.diagnosticTraceID?:@"",@"line_index":@(targetLine),@"episode_index":@(nextEpIndex)}];
            [owner prepareAssetForPrefetchedResult:result identity:targetIdentity];
        }
        if(promotedCompletion)promotedCompletion(result,error);
    }];
}
- (void)resourceLoader:(AVAssetResourceLoader *)resourceLoader didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSValue *identity=[NSValue valueWithNonretainedObject:loadingRequest];[self.keyRequests[identity] cancel];[self.keyRequests removeObjectForKey:identity];
}
- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSURL *reqURL = loadingRequest.request.URL;
    NSString *scheme = reqURL.scheme.lowercaseString ?: @"";
    NSString *drmKey = [self.result[@"drmKey"] isKindOfClass:NSString.class] ? self.result[@"drmKey"] : @"";
    if ([scheme isEqualToString:@"hex"] || [scheme isEqualToString:@"base64"] || [scheme isEqualToString:@"cenc"] || (drmKey.length && [scheme isEqualToString:@"skd"])) {
        NSString *payload = reqURL.resourceSpecifier ?: @"";
        if ([payload hasPrefix:@"//"]) payload = [payload substringFromIndex:2];
        NSData *keyData = MediaPlaybackNormalizedAES128KeyData(nil, payload.length ? payload : drmKey);
        if (keyData.length == 16) {
            loadingRequest.contentInformationRequest.contentType = @"application/octet-stream";
            loadingRequest.contentInformationRequest.contentLength = 16;
            loadingRequest.contentInformationRequest.byteRangeAccessSupported = YES;
            [loadingRequest.dataRequest respondWithData:keyData];
            [loadingRequest finishLoading];
            return YES;
        }
    }
    if ([scheme isEqualToString:@"key"] || [scheme isEqualToString:@"keys"] || [scheme isEqualToString:@"skd"]) {
        NSString *targetScheme = [scheme isEqualToString:@"key"] ? @"http" : @"https";
        NSURLComponents *parts = [NSURLComponents componentsWithURL:reqURL resolvingAgainstBaseURL:NO];
        parts.scheme = targetScheme;
        NSURL *httpURL = parts.URL;
        if (!httpURL) return NO;
        if(!self.keyRequests)self.keyRequests=[NSMutableDictionary dictionary];
        MediaKeyRequest *request=[MediaKeyRequest new];NSValue *identity=[NSValue valueWithNonretainedObject:loadingRequest];self.keyRequests[identity]=request;
        NSUInteger generation=self.playerGeneration;__weak typeof(self) weakSelf=self;
        NSURL *keyOriginURL=MediaPlaybackOriginalSourceURL(self.result)?:[NSURL URLWithString:self.result[@"url"]?:@""];
        NSDictionary *keyHeaders=MediaPlaybackHeadersScopedToURL(self.basePlaybackHeaders?:MediaPlaybackHeadersFromResult(self.result),keyOriginURL?:httpURL,httpURL);
        [request loadURL:httpURL headers:keyHeaders completion:^(NSData *data,NSError *error){
            MediaPlaybackViewController *owner=weakSelf;[owner.keyRequests removeObjectForKey:identity];
            if([loadingRequest isCancelled]||[loadingRequest isFinished])return;
            if(!owner||generation!=owner.playerGeneration){[loadingRequest finishLoadingWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];return;}
            NSData *normalized=error?nil:MediaPlaybackNormalizedAES128KeyData(data,@"");
            if(normalized.length!=16){[loadingRequest finishLoadingWithError:error?:[NSError errorWithDomain:@"CCTVHostKey" code:4 userInfo:@{NSLocalizedDescriptionKey:@"AES 密钥必须是 16 字节"}]];return;}
            loadingRequest.contentInformationRequest.contentType=@"application/octet-stream";
            loadingRequest.contentInformationRequest.contentLength=16;loadingRequest.contentInformationRequest.byteRangeAccessSupported=YES;
            [loadingRequest.dataRequest respondWithData:normalized];[loadingRequest finishLoading];
        }];
        return YES;
    }
    return NO;
}
@end
