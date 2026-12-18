#import "ResourceActionsController.h"
#import "HostTheme.h"

@interface ResourceActionsController ()
@property(nonatomic,copy) NSArray<UIMenu *> *groups;
@property(nonatomic,strong) NSMutableDictionary<NSString *,NSNumber *> *values;
@property(nonatomic) BOOL switches;
- (void)closeActions;
@end

@implementation ResourceActionsController
+ (void)presentFrom:(UIViewController *)owner name:(NSString *)name groups:(NSArray<UIMenu *> *)groups {
    if(!owner || owner.presentedViewController || !groups.count)return;
    ResourceActionsController *page=[[self alloc] initWithStyle:UITableViewStyleInsetGrouped];
    page.title=name.length?name:@"资源操作";
    page.groups=groups;
    page.values=[NSMutableDictionary dictionary];
    UINavigationController *nav=[[UINavigationController alloc] initWithRootViewController:page];
    nav.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    nav.modalPresentationStyle=UIModalPresentationPageSheet;
    UISheetPresentationController *sheet=nav.sheetPresentationController;
    sheet.detents=UIContentSizeCategoryIsAccessibilityCategory(owner.traitCollection.preferredContentSizeCategory)?
        @[UISheetPresentationControllerDetent.largeDetent]:@[UISheetPresentationControllerDetent.mediumDetent,UISheetPresentationControllerDetent.largeDetent];
    sheet.prefersGrabberVisible=YES;
    sheet.preferredCornerRadius=26;
    [owner presentViewController:nav animated:YES completion:nil];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode=UINavigationItemLargeTitleDisplayModeNever;
    self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closeActions)];
    self.tableView.accessibilityIdentifier=self.switches?@"resource.display.switches":@"resource.actions.sheet";
    self.tableView.rowHeight=UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight=56;
    self.tableView.backgroundColor=UIAccessibilityIsReduceTransparencyEnabled()?HostBackground():UIColor.clearColor;
    if(!UIAccessibilityIsReduceTransparencyEnabled()){
        self.tableView.backgroundView=[[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    }
    self.navigationController.view.tintColor=HostAccent();
}
- (void)closeActions { [self.navigationController dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return self.groups.count; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.groups[section].children.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.groups[section].title;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UIMenuElement *entry=self.groups[path.section].children[path.row];
    UITableViewCell *cell=[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor=HostCard();
    UIListContentConfiguration *content=cell.defaultContentConfiguration;
    content.text=entry.title;
    content.textProperties.numberOfLines=0;
    content.textProperties.font=[UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    content.directionalLayoutMargins=NSDirectionalEdgeInsetsMake(15,16,15,16);
    content.image=entry.image;
    content.imageProperties.preferredSymbolConfiguration=[UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    BOOL nested=[entry isKindOfClass:UIMenu.class];
    UIAction *action=nested?nil:(UIAction *)entry;
    BOOL danger=(action.attributes & UIMenuElementAttributesDestructive)!=0;
    content.textProperties.color=danger?UIColor.systemRedColor:HostText();
    content.imageProperties.tintColor=danger?UIColor.systemRedColor:HostAccent();
    cell.contentConfiguration=content;
    if(nested)cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator;
    if(self.switches){
        UISwitch *control=[UISwitch new];
        control.accessibilityIdentifier=action.identifier;
        control.accessibilityLabel=action.title;
        control.onTintColor=HostAccent();
        NSNumber *saved=self.values[action.identifier];
        control.on=saved?saved.boolValue:action.state==UIMenuElementStateOn;
        [control addAction:action forControlEvents:UIControlEventValueChanged];
        NSMutableDictionary *values=self.values;
        [control addAction:[UIAction actionWithHandler:^(UIAction *event){
            values[action.identifier]=@([(UISwitch *)event.sender isOn]);
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView=control;
        cell.selectionStyle=UITableViewCellSelectionStyleNone;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    UIMenuElement *entry=self.groups[path.section].children[path.row];
    if([entry isKindOfClass:UIMenu.class]){
        ResourceActionsController *page=[[ResourceActionsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        page.title=entry.title;
        page.groups=@[[UIMenu menuWithChildren:((UIMenu *)entry).children]];
        page.values=self.values;
        page.switches=YES;
        [self.navigationController pushViewController:page animated:YES];
        return;
    }
    if(self.switches){
        UISwitch *control=(UISwitch *)[tableView cellForRowAtIndexPath:path].accessoryView;
        [control setOn:!control.on animated:YES];
        [control sendActionsForControlEvents:UIControlEventValueChanged];
        return;
    }
    UIAction *action=(UIAction *)entry;
    if(action.attributes & UIMenuElementAttributesDisabled)return;
    tableView.userInteractionEnabled=NO;
    [self.navigationController dismissViewControllerAnimated:YES completion:^{
        UIControl *sender=[UIControl new];
        [sender addAction:action forControlEvents:UIControlEventPrimaryActionTriggered];
        [sender sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
    }];
}
@end
