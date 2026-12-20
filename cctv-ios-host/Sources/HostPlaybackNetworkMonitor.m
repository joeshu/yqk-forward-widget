#import "HostPlaybackNetworkMonitor.h"
#import <Network/Network.h>

NSNotificationName const HostPlaybackNetworkPathDidChangeNotification = @"CCTVHost.PlaybackNetworkPathDidChange";

@interface HostPlaybackNetworkMonitor ()
@property (nonatomic, strong, nullable) nw_path_monitor_t monitor;
@property (nonatomic, strong) dispatch_queue_t monitorQueue;
@property (atomic, readwrite, getter=isReachable) BOOL reachable;
@property (atomic, readwrite, getter=isConstrained) BOOL constrained;
@property (atomic, readwrite, getter=isExpensive) BOOL expensive;
@property (atomic, copy, readwrite) NSString *interfaceName;
@end

@implementation HostPlaybackNetworkMonitor

+ (HostPlaybackNetworkMonitor *)shared {
    static HostPlaybackNetworkMonitor *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [HostPlaybackNetworkMonitor new];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _monitorQueue = dispatch_queue_create("com.cctvhost.network.monitor", DISPATCH_QUEUE_SERIAL);
        _reachable = YES;
        _constrained = NO;
        _expensive = NO;
        _interfaceName = @"unknown";
    }
    return self;
}

- (void)start {
    if (self.monitor) return;
    nw_path_monitor_t monitor = nw_path_monitor_create();
    self.monitor = monitor;
    __weak typeof(self) weakSelf = self;
    nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
        HostPlaybackNetworkMonitor *owner = weakSelf;
        if (!owner) return;
        nw_path_status_t status = nw_path_get_status(path);
        BOOL reachable = (status == nw_path_status_satisfied || status == nw_path_status_satisfiable);
        BOOL constrained = nw_path_is_constrained(path);
        BOOL expensive = nw_path_is_expensive(path);
        NSString *iface = @"other";
        if (nw_path_uses_interface_type(path, nw_interface_type_wifi)) iface = @"wifi";
        else if (nw_path_uses_interface_type(path, nw_interface_type_cellular)) iface = @"cellular";
        else if (nw_path_uses_interface_type(path, nw_interface_type_wired)) iface = @"wired";
        else if (nw_path_uses_interface_type(path, nw_interface_type_loopback)) iface = @"loopback";
        BOOL changed = (owner.reachable != reachable || owner.constrained != constrained ||
                        owner.expensive != expensive || ![owner.interfaceName isEqualToString:iface]);
        owner.reachable = reachable;
        owner.constrained = constrained;
        owner.expensive = expensive;
        owner.interfaceName = iface;
        if (changed) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter postNotificationName:HostPlaybackNetworkPathDidChangeNotification object:owner];
            });
        }
    });
    nw_path_monitor_set_queue(monitor, self.monitorQueue);
    nw_path_monitor_start(monitor);
}

- (void)stop {
    if (!self.monitor) return;
    nw_path_monitor_cancel(self.monitor);
    self.monitor = nil;
}

- (void)dealloc {
    if (_monitor) {
        nw_path_monitor_cancel(_monitor);
        _monitor = nil;
    }
}

@end
