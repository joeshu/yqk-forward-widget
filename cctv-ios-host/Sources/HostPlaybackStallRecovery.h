#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, HostStallRecoveryStage) {
    HostStallRecoveryStageNone = 0,
    HostStallRecoveryStageSoftReconnect = 1,
    HostStallRecoveryStageFreshResolve = 2,
    HostStallRecoveryStageAlternateLine = 3,
    HostStallRecoveryStageExhausted = 4,
};

@interface HostPlaybackStallRecovery : NSObject

@property (nonatomic, readonly) NSInteger attemptsUsed;
@property (nonatomic, readonly) HostStallRecoveryStage lastStage;
@property (nonatomic, readonly) NSTimeInterval activeStallStartedAt;
@property (nonatomic, copy, readonly, nullable) NSString *activeStallEngine;

- (void)reset;
- (void)markStallBeganWithEngine:(NSString *)engine;
- (NSTimeInterval)markStallEndedAndReturnDuration;
- (HostStallRecoveryStage)nextStageCanStepDownQuality:(BOOL)canStepDownQuality
                                     canSwitchLine:(BOOL)canSwitchLine;
- (NSString *)statusTextForStage:(HostStallRecoveryStage)stage;
- (NSString *)diagnosticNameForStage:(HostStallRecoveryStage)stage;

@end

NS_ASSUME_NONNULL_END
