#import <UIKit/UIKit.h>
#import "HostTheme.h"

// Actions are supplied in reading order. UINavigationBar owns the single glass
// background and expects its trailing items in the reverse order.
static inline NSArray<UIBarButtonItem *> *HostNavigationItems(NSArray<NSDictionary *> *actions) {
    NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray array];
    for (NSDictionary *action in actions) {
        UIImage *image = [UIImage systemImageNamed:action[@"icon"]];
        UIBarButtonItem *item;
        if (action[@"menu"]) {
            item = [[UIBarButtonItem alloc] initWithImage:image menu:action[@"menu"]];
        } else {
            item = [[UIBarButtonItem alloc] initWithPrimaryAction:action[@"action"]];
            item.image = image;
            item.title = nil;
        }
        item.tintColor = HostText();
        item.accessibilityLabel = action[@"title"];
        item.accessibilityIdentifier = action[@"identifier"] ?: action[@"title"];
        [items addObject:item];
    }
    return items.reverseObjectEnumerator.allObjects;
}
