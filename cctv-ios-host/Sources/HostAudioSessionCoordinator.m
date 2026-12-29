#import "HostAudioSessionCoordinator.h"
#import "RuntimeDiagnostics.h"
#import <AVFoundation/AVFoundation.h>

@interface HostAudioSessionCoordinator ()
@property (nonatomic, copy, readwrite, nullable) NSString *activeOwner;
@end

@implementation HostAudioSessionCoordinator

+ (instancetype)shared {
    static HostAudioSessionCoordinator *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[HostAudioSessionCoordinator alloc] init];
    });
    return instance;
}

- (BOOL)activatePlaybackSessionForOwner:(NSString *)owner
                   allowBackgroundAudio:(BOOL)allowBackgroundAudio
                                  error:(NSError * _Nullable * _Nullable)error {
    NSString *ownerName = owner.length ? owner : @"unknown";
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategory category = allowBackgroundAudio ? AVAudioSessionCategoryPlayback : AVAudioSessionCategoryAmbient;
    AVAudioSessionMode mode = allowBackgroundAudio ? AVAudioSessionModeMoviePlayback : AVAudioSessionModeDefault;
    NSError *catError = nil;
    BOOL catOK = [session setCategory:category mode:mode options:0 error:&catError];
    if (!catOK || catError) {
        NSLog(@"[HostAudioSessionCoordinator] setCategory(%@) failed for %@: %@", category, ownerName, catError.localizedDescription);
        [RuntimeDiagnostics.shared recordEvent:@"audio_session_category_failed"
                                      category:@"playback"
                                        fields:@{@"owner": ownerName,
                                                 @"category": category ?: @"",
                                                 @"error": catError.localizedDescription ?: @"unknown"}];
        if (error) *error = catError;
    }
    NSError *activeError = nil;
    BOOL activeOK = [session setActive:YES error:&activeError];
    if (!activeOK || activeError) {
        NSLog(@"[HostAudioSessionCoordinator] setActive:YES failed for %@: %@", ownerName, activeError.localizedDescription);
        [RuntimeDiagnostics.shared recordEvent:@"audio_session_activate_failed"
                                      category:@"playback"
                                        fields:@{@"owner": ownerName,
                                                 @"error": activeError.localizedDescription ?: @"unknown"}];
        if (error && !*error) *error = activeError;
    }
    @synchronized (self) {
        self.activeOwner = ownerName;
    }
    return catOK && activeOK;
}

- (BOOL)activateMoviePlaybackSessionForOwner:(NSString *)owner
                                       error:(NSError * _Nullable * _Nullable)error {
    return [self activatePlaybackSessionForOwner:owner allowBackgroundAudio:YES error:error];
}

- (BOOL)deactivateSessionForOwner:(NSString *)owner
                            error:(NSError * _Nullable * _Nullable)error {
    NSString *ownerName = owner.length ? owner : @"unknown";
    @synchronized (self) {
        if (self.activeOwner.length && ![self.activeOwner isEqualToString:ownerName]) {
            return YES;
        }
        self.activeOwner = nil;
    }
    NSError *deactivateError = nil;
    BOOL ok = [[AVAudioSession sharedInstance] setActive:NO
                                             withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                                   error:&deactivateError];
    if (!ok || deactivateError) {
        NSLog(@"[HostAudioSessionCoordinator] setActive:NO failed for %@: %@", ownerName, deactivateError.localizedDescription);
        if (error) *error = deactivateError;
    }
    return ok;
}

- (BOOL)isAirPlayRouteActive {
    return [self activeAirPlayDeviceName].length > 0;
}

- (nullable NSString *)activeAirPlayDeviceName {
    AVAudioSessionRouteDescription *route = [AVAudioSession sharedInstance].currentRoute;
    for (AVAudioSessionPortDescription *output in route.outputs) {
        if ([output.portType isEqualToString:AVAudioSessionPortAirPlay]) {
            return output.portName.length ? output.portName : @"AirPlay 设备";
        }
    }
    return nil;
}

@end
