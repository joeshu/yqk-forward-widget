#import "PlaybackCoordinator.h"
#import "HostAudioSessionCoordinator.h"
#import <AVFoundation/AVFoundation.h>
@interface PlaybackCoordinator ()
@property(nonatomic,weak,readwrite) id<PlaybackSession> currentSession;
@property(nonatomic) uintptr_t currentSessionIdentity;
@property(nonatomic,weak) id<PlaybackSession> interruptedSession;
@property(nonatomic) BOOL resumeAfterInterruption;
- (MPRemoteCommandHandlerStatus)onMain:(MPRemoteCommandHandlerStatus(^)(void))action;
@end
@implementation PlaybackCoordinator
+ (instancetype)shared {static PlaybackCoordinator *value;static dispatch_once_t once;dispatch_once(&once,^{value=[self new];});return value;}
- (instancetype)init {
    if((self=[super init])){
        MPRemoteCommandCenter *commands=MPRemoteCommandCenter.sharedCommandCenter;
        [commands.playCommand addTarget:self action:@selector(handlePlay:)];
        [commands.pauseCommand addTarget:self action:@selector(handlePause:)];
        [commands.togglePlayPauseCommand addTarget:self action:@selector(handleTogglePlayPause:)];
        [commands.nextTrackCommand addTarget:self action:@selector(handleNext:)];
        [commands.previousTrackCommand addTarget:self action:@selector(handlePrevious:)];
        commands.skipForwardCommand.preferredIntervals=@[@10];
        commands.skipBackwardCommand.preferredIntervals=@[@10];
        commands.skipForwardCommand.enabled=NO;
        commands.skipBackwardCommand.enabled=NO;
        [commands.skipForwardCommand addTarget:self action:@selector(handleSkipForward:)];
        [commands.skipBackwardCommand addTarget:self action:@selector(handleSkipBackward:)];
        commands.changePlaybackPositionCommand.enabled=NO;
        [commands.changePlaybackPositionCommand addTarget:self action:@selector(handleChangePlaybackPosition:)];
        commands.changePlaybackRateCommand.supportedPlaybackRates=@[@0.5,@0.75,@1.0,@1.25,@1.5,@2.0,@3.0];
        commands.changePlaybackRateCommand.enabled=NO;
        [commands.changePlaybackRateCommand addTarget:self action:@selector(handleChangePlaybackRate:)];
        NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(interruption:) name:AVAudioSessionInterruptionNotification object:nil];
        [nc addObserver:self selector:@selector(routeChanged:) name:AVAudioSessionRouteChangeNotification object:nil];
        [nc addObserver:self selector:@selector(mediaReset:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    }return self;
}
- (void)refreshRemoteCommandAvailability {
    id<PlaybackSession> session=self.currentSession;
    BOOL hasContent=session&&[session sessionHasContent];
    BOOL canSkip=session&&[session respondsToSelector:@selector(sessionSupportsSkipInterval)]&&[session sessionSupportsSkipInterval];
    BOOL canSeek=canSkip&&[session respondsToSelector:@selector(sessionSeekToTime:)];
    BOOL canRate=hasContent&&[session respondsToSelector:@selector(sessionSetRate:)];
    MPRemoteCommandCenter *commands=MPRemoteCommandCenter.sharedCommandCenter;
    commands.playCommand.enabled=hasContent;
    commands.pauseCommand.enabled=hasContent;
    commands.togglePlayPauseCommand.enabled=hasContent;
    commands.nextTrackCommand.enabled=hasContent;
    commands.previousTrackCommand.enabled=hasContent;
    commands.skipForwardCommand.enabled=canSkip;
    commands.skipBackwardCommand.enabled=canSkip;
    commands.changePlaybackPositionCommand.enabled=canSeek;
    commands.changePlaybackRateCommand.enabled=canRate;
}
- (void)acquireSession:(id<PlaybackSession>)session {
    NSAssert(NSThread.isMainThread,@"Playback ownership is main-thread confined");
    if(self.currentSession==session){[self refreshRemoteCommandAvailability];return;}
    [self.currentSession sessionPause];
    self.currentSession=session;
    self.currentSessionIdentity=(uintptr_t)(__bridge void *)session;
    self.interruptedSession=nil;self.resumeAfterInterruption=NO;
    [self refreshRemoteCommandAvailability];
}
- (void)releaseSession:(id<PlaybackSession>)session {
    uintptr_t identity=(uintptr_t)(__bridge void *)session;
    if(self.currentSession==session||(identity!=0&&self.currentSessionIdentity==identity)){
        self.currentSession=nil;
        self.currentSessionIdentity=0;
        self.interruptedSession=nil;
        self.resumeAfterInterruption=NO;
        dispatch_block_t clearUI=^{
            [self refreshRemoteCommandAvailability];
            MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo=nil;
        };
        if(NSThread.isMainThread)clearUI();
        else dispatch_async(dispatch_get_main_queue(),clearUI);
    }
}
- (MPRemoteCommandHandlerStatus)play {self.resumeAfterInterruption=NO;if(!self.currentSession||![self.currentSession sessionHasContent])return MPRemoteCommandHandlerStatusNoSuchContent;[self.currentSession sessionPlay];return MPRemoteCommandHandlerStatusSuccess;}
- (MPRemoteCommandHandlerStatus)pause {self.resumeAfterInterruption=NO;if(!self.currentSession||![self.currentSession sessionHasContent])return MPRemoteCommandHandlerStatusNoSuchContent;[self.currentSession sessionPause];return MPRemoteCommandHandlerStatusSuccess;}
- (MPRemoteCommandHandlerStatus)togglePlayPause {id<PlaybackSession> session=self.currentSession;if(!session||![session sessionHasContent])return MPRemoteCommandHandlerStatusNoSuchContent;BOOL wants=[session respondsToSelector:@selector(sessionWantsPlayback)]?[session sessionWantsPlayback]:[session sessionIsPlaying];return wants?[self pause]:[self play];}
- (MPRemoteCommandHandlerStatus)step:(NSInteger)direction {return [self.currentSession sessionStep:direction]?MPRemoteCommandHandlerStatusSuccess:MPRemoteCommandHandlerStatusNoSuchContent;}
- (MPRemoteCommandHandlerStatus)skipByInterval:(NSTimeInterval)delta {
    id<PlaybackSession> session=self.currentSession;
    if(!session||![session sessionHasContent]||![session respondsToSelector:@selector(sessionSkipByInterval:)])return MPRemoteCommandHandlerStatusNoSuchContent;
    if([session respondsToSelector:@selector(sessionSupportsSkipInterval)]&&![session sessionSupportsSkipInterval])return MPRemoteCommandHandlerStatusCommandFailed;
    return [session sessionSkipByInterval:delta]?MPRemoteCommandHandlerStatusSuccess:MPRemoteCommandHandlerStatusCommandFailed;
}
- (MPRemoteCommandHandlerStatus)seekToTime:(NSTimeInterval)time {
    id<PlaybackSession> session=self.currentSession;
    if(!session||![session sessionHasContent]||![session respondsToSelector:@selector(sessionSeekToTime:)])return MPRemoteCommandHandlerStatusNoSuchContent;
    if(!isfinite(time)||time<0)return MPRemoteCommandHandlerStatusCommandFailed;
    return [session sessionSeekToTime:time]?MPRemoteCommandHandlerStatusSuccess:MPRemoteCommandHandlerStatusCommandFailed;
}
- (MPRemoteCommandHandlerStatus)setRate:(float)rate {
    id<PlaybackSession> session=self.currentSession;
    if(!session||![session sessionHasContent]||![session respondsToSelector:@selector(sessionSetRate:)])return MPRemoteCommandHandlerStatusNoSuchContent;
    if(!isfinite(rate)||rate<0.25f||rate>4.0f)return MPRemoteCommandHandlerStatusCommandFailed;
    return [session sessionSetRate:rate]?MPRemoteCommandHandlerStatusSuccess:MPRemoteCommandHandlerStatusCommandFailed;
}
- (MPRemoteCommandHandlerStatus)handlePlay:(MPRemoteCommandEvent *)event {return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self play];}];}
- (MPRemoteCommandHandlerStatus)handlePause:(MPRemoteCommandEvent *)event {return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self pause];}];}
- (MPRemoteCommandHandlerStatus)handleTogglePlayPause:(MPRemoteCommandEvent *)event {return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self togglePlayPause];}];}
- (MPRemoteCommandHandlerStatus)handleNext:(MPRemoteCommandEvent *)event {return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self step:1];}];}
- (MPRemoteCommandHandlerStatus)handlePrevious:(MPRemoteCommandEvent *)event {return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self step:-1];}];}
- (MPRemoteCommandHandlerStatus)handleSkipForward:(MPSkipIntervalCommandEvent *)event {
    NSTimeInterval interval=(event.interval>0&&isfinite(event.interval))?event.interval:10.0;
    return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self skipByInterval:interval];}];
}
- (MPRemoteCommandHandlerStatus)handleSkipBackward:(MPSkipIntervalCommandEvent *)event {
    NSTimeInterval interval=(event.interval>0&&isfinite(event.interval))?event.interval:10.0;
    return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self skipByInterval:-interval];}];
}
- (MPRemoteCommandHandlerStatus)handleChangePlaybackPosition:(MPChangePlaybackPositionCommandEvent *)event {
    NSTimeInterval pos=event.positionTime;
    return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self seekToTime:pos];}];
}
- (MPRemoteCommandHandlerStatus)handleChangePlaybackRate:(MPChangePlaybackRateCommandEvent *)event {
    float rate=event.playbackRate;
    return [self onMain:^MPRemoteCommandHandlerStatus(void){return [self setRate:rate];}];
}
- (MPRemoteCommandHandlerStatus)onMain:(MPRemoteCommandHandlerStatus(^)(void))action {if(NSThread.isMainThread)return action();dispatch_async(dispatch_get_main_queue(),^{(void)action();});return MPRemoteCommandHandlerStatusSuccess;}
- (void)interruption:(NSNotification *)note {
    NSDictionary *info=note.userInfo;
    void (^apply)(void)=^{
        if([info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue]==AVAudioSessionInterruptionTypeBegan){self.interruptedSession=self.currentSession;self.resumeAfterInterruption=[self.currentSession respondsToSelector:@selector(sessionWantsPlayback)]?[self.currentSession sessionWantsPlayback]:[self.currentSession sessionIsPlaying];[self.currentSession sessionPause];}
        else {BOOL resume=self.resumeAfterInterruption&&self.interruptedSession==self.currentSession&&([info[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue]&AVAudioSessionInterruptionOptionShouldResume);self.resumeAfterInterruption=NO;self.interruptedSession=nil;if(resume){[[HostAudioSessionCoordinator shared] activateMoviePlaybackSessionForOwner:@"interruption_resume" error:NULL];[self.currentSession sessionPlay];}}
    };
    if(NSThread.isMainThread)apply();else dispatch_async(dispatch_get_main_queue(),apply);
}
- (void)routeChanged:(NSNotification *)note {if([note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue]!=AVAudioSessionRouteChangeReasonOldDeviceUnavailable)return;void (^apply)(void)=^{[self pause];};if(NSThread.isMainThread)apply();else dispatch_async(dispatch_get_main_queue(),apply);}
- (void)mediaReset:(NSNotification *)note {void (^apply)(void)=^{id<PlaybackSession> session=self.currentSession;self.resumeAfterInterruption=NO;[session sessionPause];if([session respondsToSelector:@selector(sessionMediaServicesReset)])[session sessionMediaServicesReset];};if(NSThread.isMainThread)apply();else dispatch_async(dispatch_get_main_queue(),apply);}
@end
