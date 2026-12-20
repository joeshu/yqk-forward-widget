#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface HostDLNADevice : NSObject
@property (nonatomic, copy, readonly) NSString *udn;
@property (nonatomic, copy, readonly) NSString *friendlyName;
@property (nonatomic, strong, readonly) NSURL *locationURL;
@property (nonatomic, strong, readonly) NSURL *controlURL;
@property (nonatomic, copy, readonly) NSString *serviceType;
- (instancetype)initWithUDN:(NSString *)udn
               friendlyName:(NSString *)friendlyName
                locationURL:(NSURL *)locationURL
                 controlURL:(NSURL *)controlURL
                serviceType:(NSString *)serviceType;
@end

@interface HostDLNACastManager : NSObject

@property (class, nonatomic, readonly) HostDLNACastManager *shared;
@property (nonatomic, strong, readonly, nullable) HostDLNADevice *activeDevice;
@property (nonatomic, copy, readonly) NSArray<HostDLNADevice *> *discoveredDevices;
@property (nonatomic, assign, readonly) BOOL discovering;

- (void)discoverDevicesWithTimeout:(NSTimeInterval)timeout
                        completion:(void (^)(NSArray<HostDLNADevice *> *devices))completion;

- (void)castMediaURL:(NSURL *)mediaURL
               title:(nullable NSString *)title
            toDevice:(HostDLNADevice *)device
          completion:(nullable void (^)(BOOL success, NSError * _Nullable error))completion;

- (void)sendPlayToDevice:(HostDLNADevice *)device
              completion:(nullable void (^)(BOOL success, NSError * _Nullable error))completion;

- (void)sendPauseToDevice:(HostDLNADevice *)device
               completion:(nullable void (^)(BOOL success, NSError * _Nullable error))completion;

- (void)sendStopToDevice:(HostDLNADevice *)device
              completion:(nullable void (^)(BOOL success, NSError * _Nullable error))completion;

- (void)sendSeekToSeconds:(NSTimeInterval)seconds
                   device:(HostDLNADevice *)device
               completion:(nullable void (^)(BOOL success, NSError * _Nullable error))completion;

- (void)queryPositionFromDevice:(HostDLNADevice *)device
                     completion:(void (^)(NSTimeInterval relTime, NSTimeInterval duration, NSError * _Nullable error))completion;

+ (void)presentPickerFrom:(UIViewController *)presenter
                 mediaURL:(nullable NSURL *)mediaURL
                    title:(nullable NSString *)title;

@end

NS_ASSUME_NONNULL_END
