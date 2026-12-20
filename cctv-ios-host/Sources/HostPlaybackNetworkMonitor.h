#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const HostPlaybackNetworkPathDidChangeNotification;

/// 基于 Network.framework (nw_path_monitor) 的全局网络路径与受限流量监听器。
@interface HostPlaybackNetworkMonitor : NSObject

@property (class, nonatomic, readonly) HostPlaybackNetworkMonitor *shared;
@property (nonatomic, readonly, getter=isReachable) BOOL reachable;
@property (nonatomic, readonly, getter=isConstrained) BOOL constrained;
@property (nonatomic, readonly, getter=isExpensive) BOOL expensive;
@property (nonatomic, copy, readonly) NSString *interfaceName;

- (void)start;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
