#import "HostTheme.h"

static UILabel *ResourceImportCaption(NSString *text) {
    UILabel *label=[UILabel new];
    label.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    label.adjustsFontForContentSizeCategory=YES;
    label.textColor=HostSecondaryText();
    label.numberOfLines=0;
    label.text=text;
    return label;
}

static UIStackView *ResourceImportColumn(NSArray<UIView *> *views) {
    UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:views];
    stack.axis=UILayoutConstraintAxisVertical;
    stack.spacing=8;
    return stack;
}

static UIButton *ResourceImportAction(NSString *title,NSString *icon,id owner,SEL action) {
    UIButton *button=[UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    if(icon.length)[button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.titleLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    button.titleLabel.adjustsFontForContentSizeCategory=YES;
    button.titleLabel.numberOfLines=0;
    button.titleLabel.textAlignment=NSTextAlignmentCenter;
    button.tintColor=HostAccent();
    button.contentEdgeInsets=UIEdgeInsetsMake(6,8,6,8);
    button.layer.cornerRadius=14;
    button.layer.cornerCurve=kCACornerCurveContinuous;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    [button addTarget:owner action:action forControlEvents:UIControlEventTouchUpInside];
    HostInstallPressFeedback(button);
    return button;
}

static void ResourceImportShowFormats(UIViewController *owner) {
    UIAlertController *help=[UIAlertController alertControllerWithTitle:@"支持的格式"
        message:@"可粘贴单条或多条链接、JSON 配置或脚本源码。\n\n支持 TVBox、WeBox、M3U / TXT 直播列表、PY、JS、.webox.js 和 ZIP 文件。可多选文件或导入文件夹。\n\n默认自动识别，识别阶段不会执行脚本。"
        preferredStyle:UIAlertControllerStyleAlert];
    [help addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    [owner presentViewController:help animated:YES completion:nil];
}
