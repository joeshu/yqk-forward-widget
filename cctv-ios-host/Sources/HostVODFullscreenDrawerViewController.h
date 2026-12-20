#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, HostVODDrawerTab) {
    HostVODDrawerTabEpisodes = 0,
    HostVODDrawerTabRoutes = 1,
    HostVODDrawerTabAV = 2,
    HostVODDrawerTabTools = 3,
};

@interface HostVODFullscreenDrawerViewController : UIViewController

@property (nonatomic, copy) NSArray<NSDictionary *> *episodes;
@property (nonatomic, assign) NSInteger selectedEpisodeIndex;
@property (nonatomic, copy) NSArray<NSDictionary *> *lines;
@property (nonatomic, assign) NSInteger selectedLineIndex;
@property (nonatomic, copy) NSArray<NSDictionary *> *qualities;
@property (nonatomic, assign) NSInteger selectedQualityIndex;
@property (nonatomic, copy) NSArray<NSDictionary *> *chapters;
@property (nonatomic, assign) BOOL statsHUDEnabled;

@property (nonatomic, copy, nullable) void (^onSelectEpisode)(NSInteger index);
@property (nonatomic, copy, nullable) void (^onSelectLine)(NSInteger index);
@property (nonatomic, copy, nullable) void (^onSelectQuality)(NSInteger index);
@property (nonatomic, copy, nullable) void (^onSelectChapter)(NSInteger index);
@property (nonatomic, copy, nullable) void (^onSelectRate)(double rate);
@property (nonatomic, copy, nullable) void (^onToggleStatsHUD)(BOOL enabled);
@property (nonatomic, copy, nullable) dispatch_block_t onOpenDLNACast;
@property (nonatomic, copy, nullable) dispatch_block_t onCaptureScreenshot;
@property (nonatomic, copy, nullable) dispatch_block_t onToggleABLoop;
@property (nonatomic, copy, nullable) void (^onSelectSleepMinutes)(NSInteger minutes);

+ (void)presentFrom:(UIViewController *)presenter configure:(void (^)(HostVODFullscreenDrawerViewController *drawer))configure;

@end

NS_ASSUME_NONNULL_END
