#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 并发受控的频道批量测速器（最多 6 路并发，内存压力下自动降载）。
/// 使用轻量化 HEAD / Range: bytes=0-0 探测，3 秒单台超时，随时可取消。
@interface HostChannelSpeedTester : NSObject

@property (nonatomic, readonly, getter=isRunning) BOOL running;

- (void)startTestingChannels:(NSArray<NSDictionary *> *)channels
                  onProgress:(void (^)(NSUInteger completed, NSUInteger total, NSUInteger reachable, NSString * _Nullable channelID, BOOL ok, double latencyMs))onProgress
                onCompletion:(void (^)(NSUInteger total, NSUInteger reachable, BOOL cancelled))onCompletion;

- (void)cancel;

@end

NS_ASSUME_NONNULL_END
