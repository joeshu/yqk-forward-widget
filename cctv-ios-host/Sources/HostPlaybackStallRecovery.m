#import "HostPlaybackStallRecovery.h"
#import "HostPerfMetrics.h"
#import <QuartzCore/QuartzCore.h>

@interface HostPlaybackStallRecovery ()
@property (nonatomic, readwrite) NSInteger attemptsUsed;
@property (nonatomic, readwrite) HostStallRecoveryStage lastStage;
@property (nonatomic, readwrite) NSTimeInterval activeStallStartedAt;
@property (nonatomic, copy, readwrite, nullable) NSString *activeStallEngine;
@end

@implementation HostPlaybackStallRecovery

- (void)reset {
    self.attemptsUsed = 0;
    self.lastStage = HostStallRecoveryStageNone;
    self.activeStallStartedAt = 0;
    self.activeStallEngine = nil;
}

- (void)markStallBeganWithEngine:(NSString *)engine {
    if (self.activeStallStartedAt <= 0) {
        self.activeStallStartedAt = CACurrentMediaTime();
        self.activeStallEngine = engine.length ? engine : @"unknown";
    }
}

- (NSTimeInterval)markStallEndedAndReturnDuration {
    if (self.activeStallStartedAt <= 0) return 0;
    NSTimeInterval duration = MAX(0, CACurrentMediaTime() - self.activeStallStartedAt);
    NSString *engine = self.activeStallEngine ?: @"unknown";
    self.activeStallStartedAt = 0;
    self.activeStallEngine = nil;
    if (duration >= 0.25) {
        [HostPerfMetrics.shared recordPlaybackStallDuration:duration engine:engine];
    }
    return duration;
}

- (HostStallRecoveryStage)nextStageCanStepDownQuality:(BOOL)canStepDownQuality
                                     canSwitchLine:(BOOL)canSwitchLine {
    self.attemptsUsed++;
    HostStallRecoveryStage stage = HostStallRecoveryStageExhausted;
    if (self.attemptsUsed == 1) {
        stage = HostStallRecoveryStageSoftReconnect;
    } else if (self.attemptsUsed == 2) {
        stage = HostStallRecoveryStageFreshResolve;
    } else if (self.attemptsUsed == 3 && (canStepDownQuality || canSwitchLine)) {
        stage = HostStallRecoveryStageAlternateLine;
    }
    self.lastStage = stage;
    return stage;
}

- (NSString *)statusTextForStage:(HostStallRecoveryStage)stage {
    switch (stage) {
        case HostStallRecoveryStageSoftReconnect:
            return @"缓冲停滞 · 正在尝试原位重连恢复";
        case HostStallRecoveryStageFreshResolve:
            return @"重连未恢复 · 正在重新解析当前分集";
        case HostStallRecoveryStageAlternateLine:
            return @"当前源持续卡顿 · 正在尝试备用画质/线路";
        default:
            return @"网络持续异常 · 请手动切换线路或重试";
    }
}

- (NSString *)diagnosticNameForStage:(HostStallRecoveryStage)stage {
    switch (stage) {
        case HostStallRecoveryStageSoftReconnect: return @"soft_reconnect";
        case HostStallRecoveryStageFreshResolve: return @"fresh_resolve";
        case HostStallRecoveryStageAlternateLine: return @"alternate_quality_or_line";
        case HostStallRecoveryStageExhausted: return @"exhausted";
        default: return @"none";
    }
}

@end
