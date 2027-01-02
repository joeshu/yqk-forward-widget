#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, ResourcePlayabilityState) {
    ResourcePlayabilityStateUnknown = 0,
    ResourcePlayabilityStatePlayable = 1,
    ResourcePlayabilityStateContentReady = 2,
    ResourcePlayabilityStateIndexOnly = 3,
    ResourcePlayabilityStateUnplayable = 4,
};

FOUNDATION_EXPORT NSNotificationName const ResourcePlayabilityDidUpdateNotification;

/// Unified persistence store for resource/site/live playability probe results and
/// real playback verification outcomes.
@interface ResourcePlayabilityStore : NSObject

+ (instancetype)shared;

+ (NSString *)keyForSubscriptionURL:(NSString *)url;
+ (NSString *)keyForPluginServiceID:(NSString *)serviceID;
+ (NSString *)keyForCatalogID:(NSString *)catalogID siteKey:(NSString *)siteKey;
+ (NSString *)keyForCatalogID:(NSString *)catalogID liveURL:(NSString *)liveURL;
+ (NSString *)keyForMediaSource:(NSDictionary *)source;
+ (NSString *)keyForConfigProfile:(NSDictionary *)profile;
+ (NSString *)stateNameForState:(ResourcePlayabilityState)state;
+ (ResourcePlayabilityState)stateFromName:(nullable NSString *)name;
+ (NSString *)badgeTextForRecord:(nullable NSDictionary<NSString *, id> *)record;

- (nullable NSDictionary<NSString *, id> *)recordForKey:(NSString *)key;
- (ResourcePlayabilityState)stateForKey:(NSString *)key;

- (void)recordKey:(NSString *)key
            state:(ResourcePlayabilityState)state
            stage:(NSString *)stage
           reason:(nullable NSString *)reason
        latencyMs:(NSInteger)latencyMs
        probeMode:(NSString *)probeMode
      sampleCount:(NSUInteger)sampleCount
    sampleOkCount:(NSUInteger)sampleOkCount
        catalogID:(nullable NSString *)catalogID;

- (void)recordPlaybackFirstFrameForSource:(NSDictionary *)source latencyMs:(NSInteger)latencyMs;
- (void)recordPlaybackTerminalFailureForSource:(NSDictionary *)source failureKind:(nullable NSString *)failureKind;

- (NSDictionary<NSString *, id> *)summaryForCatalog:(NSDictionary *)catalog;
- (void)removeRecordForKey:(NSString *)key;
- (void)clear;

@end

NS_ASSUME_NONNULL_END
