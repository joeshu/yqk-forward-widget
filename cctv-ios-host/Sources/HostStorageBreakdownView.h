#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface HostStorageBreakdownView : UIView

- (void)updateWithEPGBytes:(unsigned long long)epgBytes
                imageBytes:(unsigned long long)imageBytes
                mediaBytes:(unsigned long long)mediaBytes
                  jarBytes:(unsigned long long)jarBytes;

@end

NS_ASSUME_NONNULL_END
