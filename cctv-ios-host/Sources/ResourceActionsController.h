#import <UIKit/UIKit.h>

@interface ResourceActionsController : UITableViewController
+ (void)presentFrom:(UIViewController *)owner name:(NSString *)name groups:(NSArray<UIMenu *> *)groups;
@end
