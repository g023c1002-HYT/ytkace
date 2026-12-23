// YouTube's tabs in the iPhone Duo's system vertical tab bar.
//
// On the Duo (iOS 27.1 and later) the system draws a tab bar controller's tabs
// in the vertical bar beside the status items: a glass column that expands
// with labels when held or dragged. YouTube's Duo layout draws its own floating
// column instead (YTFloatingPivotBarView), which has none of that behavior.
//
// While the vertical bar shows, YouTube's tabs are mirrored into the system bar
// with DuoKit's DUOMirroredTabBar (Vendor/DuoKit). Choosing a tab presses
// YouTube's own tab, so YouTube's navigation runs unchanged; YouTube's column
// stays laid out but is not drawn or touchable. Unfolded portrait has no
// vertical bar, so there the tabs go to the system's floating bottom tab bar.
// On other iPhones nothing changes.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "DuoKit.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

void YTKACESelectPivotItem(UIView *item);

NSString * const YTKACEDuoNativeTabBarKey = @"YTKACE.Preference.Tabs.DuoNativeBar";

// YTKACE draws some tabs' icons and labels in its own views, with YouTube's
// button image and title hidden or empty (TabBarHooks.mm): its own tab with
// the first pair of tags, and added tabs such as History with the second.
static const NSInteger YTKACETabIconTags[] = {0x59414345, 0x59414349};
static const NSInteger YTKACETabLabelTags[] = {0x59414347, 0x5941434A};

#pragma mark - Reading YouTube's tabs

static void YTKACECollectItems(UIView *view, NSMutableArray<UIView *> *items) {
    for (UIView *subview in view.subviews) {
        if ([NSStringFromClass(subview.class) isEqualToString:@"YTPivotBarItemView"]) {
            if (!subview.hidden && CGRectGetWidth(subview.bounds) > 0.0) [items addObject:subview];
            continue;
        }
        YTKACECollectItems(subview, items);
    }
}

static NSArray<UIView *> *YTKACEBarItems(UIView *bar) {
    NSMutableArray<UIView *> *items = [NSMutableArray array];
    YTKACECollectItems(bar, items);
    [items sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGRect fa = [a convertRect:a.bounds toView:bar];
        CGRect fb = [b convertRect:b.bounds toView:bar];
        if (fabs(CGRectGetMinY(fa) - CGRectGetMinY(fb)) > 1.0) {
            return CGRectGetMinY(fa) < CGRectGetMinY(fb) ? NSOrderedAscending : NSOrderedDescending;
        }
        return CGRectGetMinX(fa) < CGRectGetMinX(fb) ? NSOrderedAscending : NSOrderedDescending;
    }];
    return items;
}

static UIButton *YTKACEItemButton(UIView *item) {
    SEL selector = NSSelectorFromString(@"navigationButton");
    id button = [item respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(item, selector) : nil;
    return [button isKindOfClass:UIButton.class] ? button : nil;
}

static NSString *YTKACEItemTitle(UIView *item) {
    for (NSInteger tag : YTKACETabLabelTags) {
        UILabel *custom = (UILabel *)[item viewWithTag:tag];
        if ([custom isKindOfClass:UILabel.class] && custom.text.length) return custom.text;
    }
    NSString *title = YTKACEItemButton(item).titleLabel.text;
    if (title.length) return title;
    for (UIView *subview in item.subviews) {
        if (subview.accessibilityLabel.length) return subview.accessibilityLabel;
    }
    return item.accessibilityLabel ?: @"";
}

static UIImage *YTKACEItemImage(UIView *item) {
    for (NSInteger tag : YTKACETabIconTags) {
        UIImageView *custom = (UIImageView *)[item viewWithTag:tag];
        if ([custom isKindOfClass:UIImageView.class] && !custom.hidden && custom.image) return custom.image;
    }
    UIButton *button = YTKACEItemButton(item);
    return button.imageView.image ?: button.currentImage;
}

static BOOL YTKACEItemSelected(UIView *item) {
    SEL selector = NSSelectorFromString(@"isSelected");
    if ([item respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(item, selector)) return YES;
    return (item.accessibilityTraits & UIAccessibilityTraitSelected) != 0;
}

#pragma mark - Mirroring

static DUOMirroredTabBar *YTKACEDuoTabs;
static __weak UIView *YTKACEDuoBar;
static NSPointerArray *YTKACEDuoItems;
// YouTube shows a filled icon on the selected tab only, so each tab's outline
// and filled icons are remembered by title as they appear.
static NSMutableDictionary<NSString *, UIImage *> *YTKACEDuoIcons;
static NSMutableDictionary<NSString *, UIImage *> *YTKACEDuoSelectedIcons;

// With YTKACE's debug logs on, records each change in what one bar decided
// and why, so a case seen only on a phone can be read back from its log.
static void YTKACELogDuoDecision(UIView *bar, NSString *decision) {
    static NSMapTable<UIView *, NSString *> *last;
    if (last == nil) last = [NSMapTable weakToStrongObjectsMapTable];
    if ([[last objectForKey:bar] isEqualToString:decision]) return;
    [last setObject:decision forKey:bar];
    YTKACEDebugLog(@"duo-tabs", @"bar %p %@ frame=%@ window=%@ %@", bar, decision,
                   NSStringFromCGRect([bar convertRect:bar.bounds toView:nil]),
                   NSStringFromClass(bar.window.class), NSStringFromCGRect(bar.window.bounds));
}

BOOL YTKACEDuoWatchExpanded(void);
BOOL YTKACEDuoWatchCollapsedRecently(void);

// YouTube's search screen has no tab bar. Its view covers YouTube's own bar without
// moving it, so the bar still counted as showing and the system bar stayed up over
// the search screen (until a rotation happened to move YouTube's bar).
static __weak UIViewController *YTKACEDuoSearch;
BOOL YTKACEDuoShortsOnScreen(UIView *bar);

static BOOL YTKACEDuoSearchShowing(UIWindow *window) {
    UIViewController *search = YTKACEDuoSearch;
    return search != nil && search.isViewLoaded && search.view.window != nil &&
        (window == nil || search.view.window == window) && !search.view.hidden;
}

// A sheet or page presented over the app (Now Playing while casting, Settings, a
// sheet): the system tab bar belongs to the app's root screen, but it was drawn in
// front of the sheet and could be tapped while the sheet stayed up. It goes away
// while anything is presented, except the menus and cards that open from a button
// (YouTube's contextual cards, popovers, YTKACE's hidden cards under native menus).
// YouTube's own sheets (Now Playing while casting, the Shorts comments, the
// companion sheet) are engagement panels laid over the app's screen, not presented
// view controllers, so they're followed directly.
static NSHashTable<UIView *> *YTKACEDuoPanels;

// A view inside an engagement panel (comments, description, Now Playing) on screen.
// The tab bar is put away while one shows, so the panel may use the bar's column
// (DuoStatusBar.mm's safe-area hook asks).
BOOL YTKACEDuoInPanel(UIView *view) {
    UIWindow *window = view.window;
    if (window == nil || YTKACEDuoPanels.count == 0) return NO;
    for (UIView *panel in YTKACEDuoPanels.allObjects) {
        if (panel.window != window || panel.hidden || CGRectGetHeight(panel.bounds) < 80.0) continue;
        if (view == panel || [view isDescendantOfView:panel]) return YES;
    }
    return NO;
}

static BOOL YTKACEDuoPanelShowing(UIWindow *window) {
    for (UIView *panel in YTKACEDuoPanels.allObjects) {
        if (panel.window == nil || panel.window != window) continue;
        if (CGRectGetHeight(panel.bounds) < 80.0) continue;
        if (DUOViewShowing(panel)) return YES;
    }
    return NO;
}

// Anything UIKit puts in the window beside the app's own screen (a presentation's
// container, from whichever view controller presented it) that is big and visible.
static BOOL YTKACEDuoWindowOverlay(UIWindow *window) {
    UIView *rootView = window.rootViewController.viewIfLoaded;
    CGFloat area = CGRectGetWidth(window.bounds) * CGRectGetHeight(window.bounds);
    if (rootView == nil || area <= 0.0) return NO;
    for (UIView *sub in window.subviews) {
        if (sub == rootView || [rootView isDescendantOfView:sub] || sub.hidden || sub.alpha < 0.01) continue;
        if (![NSStringFromClass(sub.class) containsString:@"TransitionView"]) continue;
        // YTKACE's hidden card under a native menu sits in a container that takes no
        // touches; that's not something over the app.
        if (!sub.userInteractionEnabled) continue;
        for (UIView *content in sub.subviews) {
            if (content.hidden || content.alpha < 0.01 || !content.userInteractionEnabled) continue;
            CGRect frame = [content convertRect:content.bounds toView:window];
            if (CGRectGetWidth(frame) * CGRectGetHeight(frame) < area * 0.2) continue;
            // The presented view controller's own view, found a few levels down: it
            // decides (hidden card, a menu's card, a popover, an alert: not covering).
            UIViewController *presented = nil;
            NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:content];
            for (NSUInteger visited = 0; queue.count != 0 && visited < 40 && presented == nil; visited++) {
                UIView *view = queue.firstObject;
                [queue removeObjectAtIndex:0];
                if ([view.nextResponder isKindOfClass:UIViewController.class]) {
                    presented = (UIViewController *)view.nextResponder;
                    break;
                }
                [queue addObjectsFromArray:view.subviews];
            }
            if (presented == nil) continue;
            NSString *name = NSStringFromClass(presented.class);
            if ([name containsString:@"Contextual"] || [name containsString:@"Popover"] ||
                [presented isKindOfClass:UIAlertController.class]) continue;
            if (!presented.isViewLoaded || presented.view.alpha < 0.01 || presented.view.hidden ||
                !presented.view.userInteractionEnabled) continue;
            return YES;
        }
    }
    return NO;
}

static BOOL YTKACEDuoCoveredByPresentation(UIWindow *window) {
    if (YTKACEDuoPanelShowing(window) || YTKACEDuoWindowOverlay(window)) return YES;
    static Class contextual, popover;
    if (contextual == Nil) contextual = NSClassFromString(@"YTContextualSheetViewController");
    if (popover == Nil) popover = NSClassFromString(@"YTPopoverViewController");
    for (UIViewController *c = window.rootViewController.presentedViewController; c != nil;
         c = c.presentedViewController) {
        if (c.isBeingDismissed) continue;
        if ((contextual != Nil && [c isKindOfClass:contextual]) || (popover != Nil && [c isKindOfClass:popover])) continue;
        if (c.modalPresentationStyle == UIModalPresentationPopover) continue;
        if ([c isKindOfClass:UIAlertController.class]) continue;
        if (!c.isViewLoaded || c.view.alpha < 0.01 || !c.view.userInteractionEnabled) continue;
        return YES;
    }
    return NO;
}

static void YTKACEUpdateDuoTabs(UIView *bar) {
    BOOL enabled = YTKACEFeatureEnabled(YTKACEDuoNativeTabBarKey);
    // The open watch page covers YouTube's bar without moving or hiding it
    // (always so with forced glass), but the system bar sits above the app.
    BOOL expanded = YTKACEDuoWatchExpanded();
    // Collapsing the watch page slides YouTube's bar back in from off screen;
    // waiting for it to be half on screen showed YouTube's own bar first and
    // swapped in the system bar after. Right after a collapse, show the system
    // bar at once, while YouTube's bar is still covered.
    BOOL collapsing = YTKACEDuoWatchCollapsedRecently() && bar.window != nil && !bar.hidden && bar.alpha >= 0.01;
    BOOL showing = !expanded && !YTKACEDuoSearchShowing(bar.window) &&
        !YTKACEDuoCoveredByPresentation(bar.window) && (DUOViewShowing(bar) || collapsing);
    NSArray<UIView *> *items = enabled && showing ? YTKACEBarItems(bar) : @[];
    NSInteger edge = DUOVerticalBarEdge(bar.window);
    // The closed screen always has the vertical bar, except while the watch page has
    // it turned off (DuoStatusBar.mm). Right after it's turned back on the edge can
    // still read 0 for a moment; showing then would put the tabs in a bottom bar and
    // move them a moment later. Wait for the bar instead.
    CGSize windowSize = bar.window.bounds.size;
    BOOL closedScreen = bar.window != nil && MAX(windowSize.width, windowSize.height) < 800.0;
    static NSUInteger waits;
    if (!(closedScreen && edge == 0 && !expanded && enabled)) waits = 0;
    if (closedScreen && edge == 0 && !expanded && enabled) {
        if (waits++ < 12) {
            __weak UIView *weakBar = bar;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIView *strong = weakBar;
                if (strong != nil) YTKACEUpdateDuoTabs(strong);
            });
            return;
        }
    }
    // Unfolded portrait has no vertical bar; on a Duo the system's floating
    // bottom tab bar takes YouTube's tabs there, so every pose has the same
    // bar. Other iPhones keep YouTube's own bar.
    DUOObserveHinge(bar);
    BOOL bottomBar = DUOIsDuo();
    if (items.count == 0 || (edge == 0 && !bottomBar)) {
        YTKACELogDuoDecision(bar, [NSString stringWithFormat:@"youtube column: enabled=%d showing=%d items=%lu edge=%ld alpha=%.2f hidden=%d",
                                   enabled, showing, (unsigned long)items.count, (long)edge, bar.alpha, bar.hidden]);
        if (YTKACEDuoBar == bar || YTKACEDuoBar == nil) [YTKACEDuoTabs hide];
        // Keep YouTube's bar covered while the system bar is only hidden for
        // the watch page or the bar is off screen, so it never shows on its
        // way back in.
        BOOL keepCovered = enabled && bottomBar && YTKACEDuoBar == bar && YTKACEDuoTabs != nil;
        DUOSetViewCovered(bar, keepCovered);
        return;
    }
    if (YTKACEDuoTabs == nil) {
        YTKACEDuoIcons = [NSMutableDictionary dictionary];
        YTKACEDuoSelectedIcons = [NSMutableDictionary dictionary];
        YTKACEDuoTabs = [[DUOMirroredTabBar alloc] initWithSelectHandler:^(NSUInteger index) {
            UIView *item = index < YTKACEDuoItems.count
                ? (__bridge UIView *)[YTKACEDuoItems pointerAtIndex:index] : nil;
            if (item != nil) YTKACESelectPivotItem(item);
        }];
    }
    YTKACEDuoBar = bar;
    YTKACEDuoItems = [NSPointerArray weakObjectsPointerArray];
    NSMutableArray<DUOMirroredTab *> *tabs = [NSMutableArray array];
    NSUInteger selectedIndex = NSNotFound;
    for (UIView *item in items) {
        NSString *title = YTKACEItemTitle(item);
        BOOL selected = YTKACEItemSelected(item);
        if (selected) selectedIndex = tabs.count;
        UIImage *image = YTKACEItemImage(item);
        if (image != nil) (selected ? YTKACEDuoSelectedIcons : YTKACEDuoIcons)[title] = image;
        [tabs addObject:[DUOMirroredTab tabWithTitle:title
                                               image:YTKACEDuoIcons[title]
                                       selectedImage:YTKACEDuoSelectedIcons[title]]];
        [YTKACEDuoItems addPointer:(__bridge void *)item];
    }
    YTKACEDuoTabs.showsBottomBar = bottomBar;
    // Shorts are dark whatever the system's appearance; so is the glass bar over them.
    UIUserInterfaceStyle style = YTKACEDuoShortsOnScreen(bar) ? UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified;
    UIView *host = YTKACEDuoTabs.hostView;
    if (host != nil && host.overrideUserInterfaceStyle != style) host.overrideUserInterfaceStyle = style;
    BOOL shown = [YTKACEDuoTabs showTabs:tabs selectedIndex:selectedIndex inWindow:bar.window];
    YTKACELogDuoDecision(bar, [NSString stringWithFormat:@"%@: %lu tabs, edge=%ld",
                               shown ? @"system bar" : @"youtube column (system bar refused)",
                               (unsigned long)tabs.count, (long)edge]);
    DUOSetViewCovered(bar, shown);
}

// Layout runs often; update once per run loop turn.
static void YTKACEScheduleDuoTabs(UIView *bar) {
    static NSHashTable<UIView *> *pending;
    if (pending == nil) pending = [NSHashTable weakObjectsHashTable];
    if ([pending containsObject:bar]) return;
    [pending addObject:bar];
    __weak UIView *weakBar = bar;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strongBar = weakBar;
        if (strongBar == nil) return;
        [pending removeObject:strongBar];
        YTKACEUpdateDuoTabs(strongBar);
    });
}

static UIView *YTKACEFloatingBarAncestor(UIView *view) {
    for (UIView *current = view; current != nil; current = current.superview) {
        if ([NSStringFromClass(current.class) isEqualToString:@"YTFloatingPivotBarView"]) return current;
    }
    return nil;
}

#pragma mark - Hooks

static IMP YTKACEOrigFloatingLayout;
static IMP YTKACEOrigFloatingMoveToWindow;

static void YTKACEFloatingLayout(UIView *self, SEL _cmd) {
    ((void (*)(id, SEL))YTKACEOrigFloatingLayout)(self, _cmd);
    YTKACEScheduleDuoTabs(self);
}

static void YTKACEFloatingMoveToWindow(UIView *self, SEL _cmd) {
    if (YTKACEOrigFloatingMoveToWindow) ((void (*)(id, SEL))YTKACEOrigFloatingMoveToWindow)(self, _cmd);
    YTKACEScheduleDuoTabs(self);
}

// Called from DuoStatusBar.mm right before the vertical bar is turned off.
void YTKACEDuoTabsHideNow(void) {
    [YTKACEDuoTabs hide];
}

// Called from DuoStatusBar.mm when the watch page opens or closes, which does
// not lay out YouTube's bar.
void YTKACEDuoTabsRefresh(void) {
    UIView *bar = YTKACEDuoBar;
    if (bar != nil) YTKACEScheduleDuoTabs(bar);
}

// Called from TabBarHooks.mm's setSelected: hook (a method is hooked once).
void YTKACEDuoTabsSelectionChanged(UIView *item) {
    if (!DUOIsDuo()) return;
    UIView *bar = YTKACEFloatingBarAncestor(item);
    if (bar != nil) YTKACEScheduleDuoTabs(bar);
}

// The search screen keeps the vertical bar's column empty: with the tab bar put away
// the system could hand the column back (after a rotation the search field ran under
// the clock), so the screen reserves it itself. Every pose with a vertical bar (closed,
// and open in landscape) gets the same clean gap; open portrait has none.
static void YTKACEDuoReserveSearchColumn(UIViewController *search) {
    UIWindow *window = search.viewIfLoaded.window;
    if (window == nil) return;
    CGSize size = window.bounds.size;
    BOOL openPortrait = MAX(size.width, size.height) >= 800.0 && size.width < size.height;
    NSInteger edge = DUOVerticalBarEdge(window);
    if (edge == 0 && !openPortrait) edge = 2;
    UIEdgeInsets extra = UIEdgeInsetsZero;
    if (!openPortrait) {
        // Measured against the window, which our own additional inset doesn't change.
        UIEdgeInsets windowSafe = window.safeAreaInsets;
        if (edge == 2) extra.right = MAX(0.0, DUOVerticalBarColumnWidth - windowSafe.right);
        if (edge == 1) extra.left = MAX(0.0, DUOVerticalBarColumnWidth - windowSafe.left);
    }
    if (!UIEdgeInsetsEqualToEdgeInsets(search.additionalSafeAreaInsets, extra)) {
        search.additionalSafeAreaInsets = extra;
        YTKACEDebugLog(@"duo-tabs", @"search column %@", NSStringFromUIEdgeInsets(extra));
    }
}

static IMP YTKACEOrigSearchWillAppear, YTKACEOrigSearchWillDisappear, YTKACEOrigSearchWillLayout;

static void YTKACESearchWillAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    ((void (*)(id, SEL, BOOL))YTKACEOrigSearchWillAppear)(self, _cmd, animated);
    YTKACEDuoSearch = self;
    // Put away at once, as the search screen comes in.
    [YTKACEDuoTabs hide];
    YTKACEDuoReserveSearchColumn(self);
}

static void YTKACESearchWillDisappear(UIViewController *self, SEL _cmd, BOOL animated) {
    ((void (*)(id, SEL, BOOL))YTKACEOrigSearchWillDisappear)(self, _cmd, animated);
    if (YTKACEDuoSearch == self) YTKACEDuoSearch = nil;
    UIView *bar = YTKACEDuoBar;
    if (bar != nil) YTKACEScheduleDuoTabs(bar);
}

static void YTKACESearchWillLayout(UIViewController *self, SEL _cmd) {
    ((void (*)(id, SEL))YTKACEOrigSearchWillLayout)(self, _cmd);
    YTKACEDuoReserveSearchColumn(self);
}

// Presentations come and go without YouTube's bar laying out, so the tab bar is
// looked at again whenever a presented screen appears or goes. Hooked on
// UIViewController itself: subclasses reach it through their calls to super.
static IMP YTKACEOrigVCWillAppear, YTKACEOrigVCDidDisappear;

static void YTKACEDuoPresentationChanged(UIViewController *controller) {
    if (controller.presentingViewController == nil) return;
    UIView *bar = YTKACEDuoBar;
    if (bar == nil) return;
    if (YTKACEDuoCoveredByPresentation(bar.window)) {
        // Away as the screen comes up, not after.
        [YTKACEDuoTabs hide];
    }
    YTKACEScheduleDuoTabs(bar);
}

static void YTKACEVCWillAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    ((void (*)(id, SEL, BOOL))YTKACEOrigVCWillAppear)(self, _cmd, animated);
    YTKACEDuoPresentationChanged(self);
}

static void YTKACEVCDidDisappear(UIViewController *self, SEL _cmd, BOOL animated) {
    ((void (*)(id, SEL, BOOL))YTKACEOrigVCDidDisappear)(self, _cmd, animated);
    if (self.presentingViewController == nil && !self.isBeingDismissed) {
        // Already gone from its presenter: look again anyway.
        UIView *bar = YTKACEDuoBar;
        if (bar != nil) YTKACEScheduleDuoTabs(bar);
        return;
    }
    YTKACEDuoPresentationChanged(self);
}

static IMP YTKACEOrigPanelLayout, YTKACEOrigPanelMoveToWindow;

void YTKACEDuoRefreshSafeArea(UIView *root);

static void YTKACEDuoPanelChanged(UIView *panel) {
    if (YTKACEDuoPanels == nil) YTKACEDuoPanels = [NSHashTable weakObjectsHashTable];
    if (panel.window != nil && ![YTKACEDuoPanels containsObject:panel]) {
        [YTKACEDuoPanels addObject:panel];
        // Its rows may have laid out before it was known as a panel.
        __weak UIView *weakPanel = panel;
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACEDuoRefreshSafeArea(weakPanel); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *strong = weakPanel;
            if (strong.window != nil) YTKACEDuoRefreshSafeArea(strong);
        });
    } else if (panel.window == nil) {
        [YTKACEDuoPanels removeObject:panel];
    }
    UIView *bar = YTKACEDuoBar;
    if (bar == nil) return;
    if (YTKACEDuoPanelShowing(bar.window)) [YTKACEDuoTabs hide];
    YTKACEScheduleDuoTabs(bar);
}

// A panel over Shorts on the closed screen spans the window, but YouTube lays its
// content out to the Shorts player's width (the window less the bar's column), leaving
// an empty strip on the right while the tab bar is away. The outermost views that stop
// exactly at the column are widened to the panel's edge; their own layout follows.
static void YTKACEDuoStretchPanel(UIView *panel) {
    UIWindow *window = panel.window;
    if (window == nil) return;
    CGSize size = window.bounds.size;
    if (MAX(size.width, size.height) >= 800.0) return;
    const CGFloat column = DUOVerticalBarColumnWidth;
    if (window.safeAreaInsets.right < column - 1.0) return;
    CGRect inWindow = [panel convertRect:panel.bounds toView:window];
    if (CGRectGetMaxX(inWindow) < size.width - 1.0) return;
    const CGFloat width = CGRectGetWidth(panel.bounds);
    const CGFloat short_ = width - column;

    static NSHashTable *dumped;
    if (dumped == nil) dumped = [NSHashTable weakObjectsHashTable];
    BOOL dump = YTKACEDebugLogsEnabled() && ![dumped containsObject:panel];
    if (dump) [dumped addObject:panel];
    NSMutableString *tree = dump ? [NSMutableString string] : nil;

    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:panel];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSUInteger visited = 0, stretched = 0;
    while (queue.count > 0 && visited < 300) {
        UIView *view = queue.firstObject; [queue removeObjectAtIndex:0];
        NSInteger depth = depths.firstObject.integerValue; [depths removeObjectAtIndex:0];
        visited++;
        CGRect frame = [view convertRect:view.bounds toView:panel];
        if (tree != nil && depth <= 5 && CGRectGetWidth(frame) > 100) {
            [tree appendFormat:@"\n%*s%@ %@", (int)depth, "", NSStringFromClass(view.class), NSStringFromCGRect(frame)];
        }
        if (view != panel && !view.hidden && CGRectGetMinX(frame) < 24.0 &&
            fabs(CGRectGetMaxX(frame) - short_) < 2.0 && CGRectGetWidth(frame) > 200.0 &&
            [view.superview convertRect:view.superview.bounds toView:panel].size.width >= width - 1.0) {
            CGRect f = view.frame;
            f.size.width += column;
            view.frame = f;
            stretched++;
            continue;
        }
        if (depth >= 6) continue;
        for (UIView *sub in view.subviews) { [queue addObject:sub]; [depths addObject:@(depth + 1)]; }
    }
    if (tree != nil) YTKACEDebugLog(@"duo-panel", @"tree width=%.0f stretched=%lu%@", width, (unsigned long)stretched, tree);
    else if (stretched > 0) YTKACEDebugLog(@"duo-panel", @"stretched %lu view(s)", (unsigned long)stretched);
}

static void YTKACEPanelLayout(UIView *self, SEL _cmd) {
    ((void (*)(id, SEL))YTKACEOrigPanelLayout)(self, _cmd);
    YTKACEDuoPanelChanged(self);
    YTKACEDuoStretchPanel(self);
}

static void YTKACEPanelMoveToWindow(UIView *self, SEL _cmd) {
    if (YTKACEOrigPanelMoveToWindow != NULL) ((void (*)(id, SEL))YTKACEOrigPanelMoveToWindow)(self, _cmd);
    YTKACEDuoPanelChanged(self);
}

void YTKACEInstallDuoTabBarHooks(void) {
    if (!DUOIsDuo()) return;
    YTKACEInstallInstanceHook(@"YTEngagementPanelView", @"layoutSubviews",
                              (IMP)YTKACEPanelLayout, &YTKACEOrigPanelLayout);
    YTKACEInstallInstanceHook(@"YTEngagementPanelView", @"didMoveToWindow",
                              (IMP)YTKACEPanelMoveToWindow, &YTKACEOrigPanelMoveToWindow);
    YTKACEInstallInstanceHook(@"UIViewController", @"viewWillAppear:",
                              (IMP)YTKACEVCWillAppear, &YTKACEOrigVCWillAppear);
    YTKACEInstallInstanceHook(@"UIViewController", @"viewDidDisappear:",
                              (IMP)YTKACEVCDidDisappear, &YTKACEOrigVCDidDisappear);
    YTKACEInstallInstanceHook(@"YTSearchViewController", @"viewWillAppear:",
                              (IMP)YTKACESearchWillAppear, &YTKACEOrigSearchWillAppear);
    YTKACEInstallInstanceHook(@"YTSearchViewController", @"viewWillDisappear:",
                              (IMP)YTKACESearchWillDisappear, &YTKACEOrigSearchWillDisappear);
    YTKACEInstallInstanceHook(@"YTSearchViewController", @"viewWillLayoutSubviews",
                              (IMP)YTKACESearchWillLayout, &YTKACEOrigSearchWillLayout);
    if (NSClassFromString(@"YTFloatingPivotBarView") == Nil) return;
    YTKACEInstallInstanceHook(@"YTFloatingPivotBarView", @"layoutSubviews",
                              (IMP)YTKACEFloatingLayout, &YTKACEOrigFloatingLayout);
    YTKACEInstallInstanceHook(@"YTFloatingPivotBarView", @"didMoveToWindow",
                              (IMP)YTKACEFloatingMoveToWindow, &YTKACEOrigFloatingMoveToWindow);
}
