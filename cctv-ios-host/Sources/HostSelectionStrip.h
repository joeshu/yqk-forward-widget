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
