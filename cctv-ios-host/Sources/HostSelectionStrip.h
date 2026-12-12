#import <UIKit/UIKit.h>

// Reveal a new selection once. A later layout pass must not undo manual scrolling.
static inline void HostRevealStripItem(UIScrollView *strip, UIButton *item, BOOL animated) {
    if (!item || strip.tracking || strip.dragging || strip.decelerating) return;
    CGFloat width=CGRectGetWidth(strip.bounds);
    if (width<=0 || ![item isDescendantOfView:strip]) return;
    CGRect frame=[item convertRect:item.bounds toView:strip];
    CGFloat margin=MIN(14,MAX(0,(width-frame.size.width)/2));
    CGRect visible=CGRectInset(strip.bounds,margin,0);
    if (CGRectGetMinX(frame)>=CGRectGetMinX(visible) && CGRectGetMaxX(frame)<=CGRectGetMaxX(visible)) return;
    CGFloat limit=MAX(0,strip.contentSize.width-width);
    CGFloat x=MIN(limit,MAX(0,CGRectGetMidX(frame)-width/2));
    [strip setContentOffset:CGPointMake(x,strip.contentOffset.y) animated:animated && !UIAccessibilityIsReduceMotionEnabled()];
}

#import "HostTheme.h"

// Keep repeated controls light without adding a blur view to every cell.
static inline void HostRefineChoice(UIButton *button, BOOL active, BOOL accessory) {
    BOOL contrast=UIAccessibilityDarkerSystemColorsEnabled();
    BOOL solid=contrast || UIAccessibilityIsReduceTransparencyEnabled();
    button.layer.cornerCurve=kCACornerCurveContinuous;
    button.layer.borderWidth=contrast?1.25:0.5;
    if(!active)button.backgroundColor=solid?HostNeutralSurface():[HostNeutralSurface() colorWithAlphaComponent:0.52];
    HostSetLayerBorderColor(button,active?[HostOnAccent() colorWithAlphaComponent:contrast?0.65:0.24]:HostBorder());
    [button setTitleColor:active?HostOnAccent():HostText() forState:UIControlStateHighlighted];
    if(active)button.accessibilityTraits|=UIAccessibilityTraitSelected;
    else button.accessibilityTraits&=~UIAccessibilityTraitSelected;
    if(accessory){
        UIImageSymbolConfiguration *config=[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold];
        UIImage *mark=active?[UIImage systemImageNamed:@"checkmark" withConfiguration:config]:nil;
        [button setImage:mark forState:UIControlStateNormal];
        button.tintColor=active?HostOnAccent():HostText();
        button.imageEdgeInsets=active?UIEdgeInsetsMake(0,-5,0,5):UIEdgeInsetsZero;
    }
}
