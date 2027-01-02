#import <Foundation/Foundation.h>
#import "ResourcePlayabilityStore.h"

NS_ASSUME_NONNULL_BEGIN

/// Protocol-aware playability prober for live subscriptions, local plugin services,
/// and TVBox/MacCMS/JAR catalog sites & live lists.
@interface ResourcePlayabilityProber : NSObject

@property(nonatomic, readonly, getter=isRunning) BOOL running;

- (void)probeSubscriptionURL:(NSString *)urlString
                  completion:(nullable void (^)(NSDictionary<NSString *, id> * _Nullable record))completion;

- (void)probePluginService:(NSDictionary *)service
                completion:(nullable void (^)(NSDictionary<NSString *, id> * _Nullable record))completion;

- (void)probeCatalogSite:(NSDictionary *)site
                 catalog:(NSDictionary *)catalog
                    deep:(BOOL)deep
              completion:(nullable void (^)(NSDictionary<NSString *, id> * _Nullable record))completion;

- (void)probeCatalogLive:(NSDictionary *)live
                 catalog:(NSDictionary *)catalog
              completion:(nullable void (^)(NSDictionary<NSString *, id> * _Nullable record))completion;

- (void)probeCatalog:(NSDictionary *)catalog
      includeDeepJAR:(BOOL)includeDeepJAR
        playbackBusy:(nullable BOOL (^)(void))playbackBusy
            progress:(nullable void (^)(NSUInteger completed, NSUInteger total))progress
          completion:(nullable void (^)(NSDictionary<NSString *, id> *summary))completion;

- (void)cancel;

@end

NS_ASSUME_NONNULL_END
