// UI test target only: models the legacy wrapper lifecycle and callback ordering.
#import "CNPlayerSDK.h"
#import <UIKit/UIKit.h>
@protocol CNPlayerCallbackProtocol <NSObject>
@end
@interface NSObject (SmokeCallbacks)
- (void)player:(id)player vdnRequestStateDidChanged:(NSUInteger)state;
- (void)player:(id)player loadStateDidChanged:(NSUInteger)state;
- (void)player:(id)player statEvent:(NSUInteger)event value:(id)value;
- (void)player:(id)player playbackFailed:(NSError *)error;
@end
@interface CNPlayerSmokeMonitor : NSObject
@property(nonatomic, assign) float fps;
@end
@implementation CNPlayerSmokeMonitor
@end
@interface CNPlayerSmokeInnerCore : NSObject
@property(nonatomic, assign) float fpsAtOutput;
@property(nonatomic, strong) CNPlayerSmokeMonitor *monitor;
@end
@implementation CNPlayerSmokeInnerCore
- (instancetype)init {
    if (self = [super init]) _monitor = [CNPlayerSmokeMonitor new];
    return self;
}
@end
@interface CNPlayerSmokeCore : NSObject
@property(nonatomic, strong) CNPlayerSmokeInnerCore *playerCore;
@end
@implementation CNPlayerSmokeCore
- (instancetype)init {
    if (self = [super init]) _playerCore = [CNPlayerSmokeInnerCore new];
    return self;
}
@end
@interface CNPlayer ()
@property(nonatomic, strong) UIView *view;
@property(nonatomic, strong) CNPlayerSmokeCore *playerCore;
@property(nonatomic, weak) id delegate;
@property(nonatomic, assign) BOOL autoPlay;
@property(nonatomic, assign) BOOL isPlaying;
@property(nonatomic, assign) NSUInteger preparation;
@property(nonatomic, copy) NSString *currentLiveURL;
- (BOOL)playLIVEWithUrl:(NSString *)url delegate:(id)delegate configOptions:(NSDictionary *)options;
@end
static NSInteger resets, plays, configures, urlConfigures, cicadaLicenseOverrides;
static NSInteger channelConfigurationFailuresRemaining;
static BOOL emitFirstFrame = YES;
static NSString *lastLiveURL;
static NSDictionary *cdnPreference;
@interface CNVDNManager : NSObject
+ (NSDictionary *)getVDNConfig_CDNLive_DefaultCDNInfo;
@end
@implementation CNVDNManager
+ (NSDictionary *)getVDNConfig_CDNLive_DefaultCDNInfo {return cdnPreference?:@{@"cdn_code":@"fixture",@"cdn_name":@"Fixture",@"cdn_vip":@"fixture.test"};}
@end
@interface IJKFFMoviePlayerController : NSObject
- (UIImage *)thumbnailImageAtCurrentTime;
@end
@implementation IJKFFMoviePlayerController
- (UIImage *)thumbnailImageAtCurrentTime {
    @throw [NSException exceptionWithName:NSInternalInconsistencyException
                                   reason:@"UIGraphicsBeginImageContext failed for zero-sized frame"
                                 userInfo:nil];
}
@end
@implementation CNPlayer
- (instancetype)init {
    if (self = [super init]) {
        _view = [UIView new];
        _playerCore = [CNPlayerSmokeCore new];
    }
    return self;
}
+ (void)startPlayerSDK_Options:(id)options {
}
+ (void)startPlayerSDK_AppKey:(NSString *)key appSecret:(NSString *)secret {
}
+ (id)defaultOptions {
    return @{};
}
+ (void)logEnabled:(BOOL)enabled {
}
+ (void)configSDK_LiveVDNUrl_V2th:(NSString *)url {
}
+ (void)configSDK_CICADA_UDRMUrl:(NSString *)url {
    cicadaLicenseOverrides++;
}
+ (void)configSDK_HTTP_Origin:(NSString *)origin {
}
+ (void)configSDK_HTTP_Refer:(NSString *)refer {
}
+ (id)configSDK_CDN_LIVEDefaultCDNInfo:(id)value {
    if(![value isKindOfClass:NSDictionary.class]||![value count])return [NSError errorWithDomain:@"SDKStub" code:1 userInfo:nil];
    cdnPreference = [value copy];return nil;
}
+ (BOOL)authed {
    return YES;
}
+ (NSString *)SDKVersion {
    return @"UI-test-stub";
}
+ (NSInteger)smokeResetCount {
    return resets;
}
+ (NSInteger)smokeConfigureCount { return configures; }
+ (NSInteger)smokeURLConfigureCount { return urlConfigures; }
+ (NSString *)smokeLastLiveURL { return lastLiveURL; }
+ (NSInteger)smokeCicadaLicenseOverrideCount { return cicadaLicenseOverrides; }
+ (void)smokeFailNextChannelConfiguration { channelConfigurationFailuresRemaining=1; }
+ (void)smokeFailChannelConfigurations:(NSInteger)count { channelConfigurationFailuresRemaining=MAX(0,count); }
+ (void)smokeSetEmitFirstFrame:(BOOL)emit { emitFirstFrame = emit; }
+ (BOOL)smokeEmitFirstFrame { return emitFirstFrame; }
+ (NSInteger)smokePlayCount {
    return plays;
}
+ (id)playLIVEWithChannelID:(NSString *)cid delegate:(id)delegate configOptions:(NSDictionary *)options {
    return nil;
}
- (BOOL)playLIVEWithChannelID:(NSString *)cid delegate:(id)delegate configOptions:(NSDictionary *)options {
    configures++;
    if(channelConfigurationFailuresRemaining>0){
        channelConfigurationFailuresRemaining--;
        @throw [NSException exceptionWithName:NSInternalInconsistencyException reason:@"Fixture channel configuration failure" userInfo:nil];
    }
    self.currentLiveURL = nil;
    self.playerCore.playerCore.fpsAtOutput = 0; self.playerCore.playerCore.monitor.fps = 0;
    self.delegate = delegate;
    return YES;
}
- (BOOL)playLIVEWithUrl:(NSString *)url delegate:(id)delegate configOptions:(NSDictionary *)options {
    if(!url.length)return NO;
    self.currentLiveURL=[url copy];self.playerCore.playerCore.fpsAtOutput=0;self.playerCore.playerCore.monitor.fps=0;configures++;urlConfigures++;lastLiveURL=[url copy];self.delegate=delegate;
    return YES;
}
- (void)prepareRateItemToPlay_completionBlock:(void (^)(BOOL,NSError *))completion {
    NSUInteger token=++self.preparation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,50*NSEC_PER_MSEC),dispatch_get_main_queue(),^{if(token==self.preparation)completion(YES,nil);});
}
- (void)prepareToPlay {
    NSUInteger token = ++self.preparation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      if (token != self.preparation)
          return;
      if (self.autoPlay)
          [self play];
      [self.delegate player:self vdnRequestStateDidChanged:3];
      [self.delegate player:self statEvent:2 value:nil];
      NSString *lowerURL = self.currentLiveURL.lowercaseString ?: @"";
      BOOL bareUDRM = [lowerURL containsString:@"/udrm"] && ![lowerURL containsString:@"?contentid="] && ![lowerURL containsString:@"&contentid="];
      if (bareUDRM) {
          self.playerCore.playerCore.fpsAtOutput = 0.0f;
          self.playerCore.playerCore.monitor.fps = 0.0f;
          [self.delegate player:self statEvent:3 value:nil];
          NSError *udrmErr = [NSError errorWithDomain:@"播放器内核错误 code : 1000--12909" code:-12909 userInfo:@{NSLocalizedDescriptionKey:@"未能完成操作。（播放器内核错误 code : 1000--12909错误-12909。）"}];
          [self.delegate player:self playbackFailed:udrmErr];
          return;
      }
      if (emitFirstFrame) { self.playerCore.playerCore.fpsAtOutput = 25.0f; self.playerCore.playerCore.monitor.fps = 25.0f; } else { self.playerCore.playerCore.fpsAtOutput = 0.0f; self.playerCore.playerCore.monitor.fps = 0.0f; }
      [self.delegate player:self statEvent:3 value:nil];
      [self.delegate player:self loadStateDidChanged:4];
    });
}
- (void)seekToStartTime:(double)start endTime:(double)end completionHandler:(void (^)(BOOL))completion {
    completion(YES);[self prepareToPlay];
}
- (void)backToLive {[self prepareToPlay];}
- (void)reset {
    resets++;
    self.preparation++;
    self.currentLiveURL = nil;
    self.playerCore.playerCore.fpsAtOutput = 0; self.playerCore.playerCore.monitor.fps = 0;
    self.isPlaying = NO;
}
- (void)play {
    plays++;
    self.isPlaying = YES;
}
- (void)pause {
    self.isPlaying = NO;
}
- (void)stop {
    self.preparation++;
    self.currentLiveURL = nil;
    self.playerCore.playerCore.fpsAtOutput = 0; self.playerCore.playerCore.monitor.fps = 0;
    self.isPlaying = NO;
}
- (void)switchToRate:(NSString *)rate completionBlock:(void (^)(NSError *))block {
    (void)rate;
    if (block)
        block(nil);
}
- (void)switchToRateNumber:(int)number completionBlock:(void (^)(NSError *))block {
    if (block)
        block(nil);
}
- (void)configVipRatePermission:(BOOL)permission {
    (void)permission;
}
@end
