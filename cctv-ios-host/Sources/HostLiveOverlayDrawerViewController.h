#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, HostLiveDrawerTab) {
    HostLiveDrawerTabChannels = 0,
    HostLiveDrawerTabKeypad = 1,
    HostLiveDrawerTabControls = 2,
};

@interface HostLiveOverlayDrawerViewController : UIViewController

@property (nonatomic, copy) NSArray<NSDictionary *> *channels;
@property (nonatomic, copy, nullable) NSString *currentChannelID;
@property (nonatomic, copy, nullable) NSString *currentChannelName;
@property (nonatomic, assign) BOOL recordingActive;
@property (nonatomic, assign) BOOL statsHUDEnabled;
@property (nonatomic, assign) NSTimeInterval timeshiftDuration;
@property (nonatomic, assign) NSTimeInterval timeshiftOffset;

@property (nonatomic, copy, nullable) void (^onSelectChannel)(NSDictionary *channel);
@property (nonatomic, copy, nullable) void (^onJumpChannelNumber)(NSInteger number);
@property (nonatomic, copy, nullable) void (^onSeekTimeshift)(NSTimeInterval offsetSeconds);
@property (nonatomic, copy, nullable) void (^onToggleRecording)(BOOL start);
@property (nonatomic, copy, nullable) void (^onToggleStatsHUD)(BOOL enabled);
@property (nonatomic, copy, nullable) dispatch_block_t onOpenDLNACast;
@property (nonatomic, copy, nullable) dispatch_block_t onCaptureScreenshot;
@property (nonatomic, copy, nullable) void (^onSaveChannelOverride)(NSString *channelID, NSDictionary *overrideDict);

+ (void)presentFrom:(UIViewController *)presenter configure:(void (^)(HostLiveOverlayDrawerViewController *drawer))configure;

@end

NS_ASSUME_NONNULL_END
