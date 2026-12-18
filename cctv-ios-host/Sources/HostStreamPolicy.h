#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, HostStreamMode) {
    HostStreamAdaptive, HostStreamFast, HostStreamStable
};
static NSString *const HostStreamModeKey=@"cctv.streamMode.v1";
static inline HostStreamMode HostCurrentStreamMode(void) {
    NSInteger mode=[NSUserDefaults.standardUserDefaults integerForKey:HostStreamModeKey];
    return mode==HostStreamStable||mode==HostStreamFast?(HostStreamMode)mode:HostStreamAdaptive;
}
static inline NSString *HostStreamModeName(void) {
    return @[@"智能",@"极速",@"稳定"][HostCurrentStreamMode()];
}
static inline BOOL HostFastStreamStart(void) {
    if(HostCurrentStreamMode()==HostStreamStable)return NO;
    if(HostCurrentStreamMode()==HostStreamFast)return YES;
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    return ![defaults objectForKey:@"fastNativeStartup"]||[defaults boolForKey:@"fastNativeStartup"];
}
