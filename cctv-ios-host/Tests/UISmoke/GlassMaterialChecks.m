#import <UIKit/UIKit.h>
#import "HostTheme.h"
#import "HostToolbar.h"
#import "HostGlassActionSheetViewController.h"
#import "CCTVLiveControlSheetViewController.h"
#import "ServiceEditorViewController.h"
#import "ResourceImportSheetViewController.h"

static BOOL GlassCheck(BOOL condition, NSString *message) {
    NSLog(@"[GlassMaterial] %@ %@", condition ? @"PASS" : @"FAIL", message);
    return condition;
}

BOOL GlassMaterialRunSmokeChecks(void) {
    BOOL passed=YES;
    __block NSUInteger actionCount=0;
    UIAction *action=[UIAction actionWithHandler:^(__unused UIAction *sender){actionCount++;}];
    UIMenu *menu=[UIMenu menuWithChildren:@[action]];
    NSArray<UIBarButtonItem *> *items=HostNavigationItems(@[
        @{@"icon":@"plus",@"title":@"Add",@"identifier":@"glass.add",@"action":action},
        @{@"icon":@"ellipsis",@"title":@"More",@"identifier":@"glass.more",@"menu":menu}
    ]);
    passed&=GlassCheck(items.count==2&&items[0].customView==nil&&items[1].customView==nil&&
        items[0].menu.children.count==1&&[items[1].primaryAction.identifier isEqual:action.identifier]&&items[1].image!=nil&&
        [items[0].accessibilityIdentifier isEqual:@"glass.more"]&&[items[1].accessibilityIdentifier isEqual:@"glass.add"],
        @"native navigation retains menus, actions, accessibility and reading order");
    UIButton *actionDriver=[UIButton buttonWithType:UIButtonTypeSystem];
    [actionDriver addAction:items[1].primaryAction forControlEvents:UIControlEventTouchUpInside];
    [actionDriver sendActionsForControlEvents:UIControlEventTouchUpInside];
    passed&=GlassCheck(actionCount==1,@"the retained native navigation action still runs once");

    // Repeated appearance refreshes must keep one adaptive material and must
    // never restore the old nearly opaque theme tint.
    for(NSNumber *style in @[@(UIUserInterfaceStyleLight),@(UIUserInterfaceStyleDark)]) {
        UIView *card=[[UIView alloc] initWithFrame:CGRectMake(0,0,160,44)];
        card.overrideUserInterfaceStyle=style.integerValue;
        HostStyleGlassCard(card,22);
        HostStyleGlassCard(card,22);
        HostRefreshAppearanceLayers(card);
        UIVisualEffectView *effect=objc_getAssociatedObject(card,&HostGlassEffectAssociationKey);
        passed&=GlassCheck(card.subviews.count==1&&effect.superview==card,
            @"refreshing custom glass reuses exactly one material");
        UIColor *fill=[effect.contentView.backgroundColor resolvedColorWithTraitCollection:card.traitCollection];
        passed&=GlassCheck(UIAccessibilityIsReduceTransparencyEnabled() ? effect.effect==nil :
            ([effect.effect isKindOfClass:UIGlassEffect.class]&&((UIGlassEffect *)effect.effect).tintColor==nil&&CGColorGetAlpha(fill.CGColor)==0),
            @"glass stays untinted with a solid Reduce Transparency fallback");
    }

    UISegmentedControl *segments=[[UISegmentedControl alloc] initWithItems:@[@"First",@"Second"]];
    segments.selectedSegmentIndex=1;
    NSUInteger childCount=segments.subviews.count;
    __block NSInteger selected=UISegmentedControlNoSegment;
    [segments addAction:[UIAction actionWithHandler:^(UIAction *sender){selected=((UISegmentedControl *)sender.sender).selectedSegmentIndex;}] forControlEvents:UIControlEventValueChanged];
    HostStyleGlassSegmentedControl(segments,14);
    HostStyleGlassSegmentedControl(segments,14);
    [segments sendActionsForControlEvents:UIControlEventValueChanged];
    passed&=GlassCheck(segments.subviews.count==childCount&&selected==1,
        @"native segmented control keeps selection events without another backdrop");
    [segments removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];

    NSArray<UIViewController *> *sheets=@[[HostGlassActionSheetViewController new],[CCTVLiveControlSheetViewController new],[ResourceImportSheetViewController new]];
    for(UIViewController *sheet in sheets) {
        [sheet loadViewIfNeeded];
        for(NSUInteger refresh=0;refresh<2;refresh++) {
            [(id)sheet reloadThemeAppearance];
            BOOL customBackdrop=NO;
            for(UIView *view in sheet.view.subviews)customBackdrop|=[view isKindOfClass:UIVisualEffectView.class];
            UIColor *fill=[sheet.view.backgroundColor resolvedColorWithTraitCollection:sheet.traitCollection];
            passed&=GlassCheck(!customBackdrop&&(UIAccessibilityIsReduceTransparencyEnabled()||CGColorGetAlpha(fill.CGColor)==0),
                @"sheet appearance changes retain only the presentation's native material");
        }
    }

    for(NSNumber *readOnly in @[@NO,@YES]) {
        ServiceCodeViewController *editor=[ServiceCodeViewController new];
        editor.readOnly=readOnly.boolValue;
        [editor loadViewIfNeeded];
        NSArray<UIBarButtonItem *> *tools=editor.navigationItem.rightBarButtonItems;
        UIBarButtonItem *menuItem=tools.lastObject;
        passed&=GlassCheck(tools.count==(readOnly.boolValue?1:2)&&menuItem.customView==nil&&menuItem.menu.children.count>0&&
            [menuItem.accessibilityIdentifier isEqual:@"service.code.tools"]&&menuItem.accessibilityHint.length>0,
            @"both code editor modes expose native tools with complete menus");
        if(!readOnly.boolValue)passed&=GlassCheck(tools[0].customView==nil&&tools[0].target==editor&&tools[0].action==NSSelectorFromString(@"save"),
            @"code save remains bound to the editor without a filled custom button");
    }
    return passed;
}
