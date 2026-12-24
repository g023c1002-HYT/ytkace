// iPhone Duo: the status items (camera, clock, Wi-Fi, Live Activities) sit at
// the top of the vertical bar column, and YouTube's watch page runs its video
// under them, so they cover the picture's top corner. While the watch page is
// open, the app hides the status bar the way video apps do in full screen; the
// video keeps its full width and only the camera is left over it. Hiding the
// status bar does not change the window's safe area.
//
// On YouTube 21.49 the player view's responder chain no longer reaches
// YTWatchLayerViewController, so the watch page is followed through its
// setWatchViewLayout: calls (ShortsPiP.mm hooks that method; YTKACE hooks a
// method once) instead of from the player's layout.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import "DuoKit.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

NSString * const YTKACEDuoStatusBarHiddenKey = @"YTKACE.Preference.Player.DuoStatusBarHidden";

// YTWatchLayerViewController's watch view layouts, as logged: 0 closed,
// 1 miniplayer, 2 open. Anything above 2 is treated as open too.
static const long long YTKACEWatchLayoutOpen = 2;

static __weak UIViewController *YTKACELastWatch;
static long long YTKACELastWatchLayout;
static BOOL YTKACEStatusHidden;
static CFTimeInterval YTKACECollapseTime;
// Whether the vertical bar is turned off for the watch page (see YTKACESetVerticalBarOff).
static BOOL YTKACEVerticalBarOff;
// Top-right player buttons moved clear of the camera (see YTKACEDuoKeepTopRowClear).
static NSHashTable<UIView *> *YTKACEShiftedTopRows;
// The layout before a transition that YouTube may still cancel (a drag let go).
static long long YTKACEPreTransitionLayout = -1;

// The size a fold or unfold is taking the window to, while it runs.
static CGSize YTKACETransitionSize;
static void YTKACEUpdateDuoStatusBarAnimated(UIViewController *watch,
                                             id<UIViewControllerTransitionCoordinator> coordinator);

// Called from FullscreenControls.mm's viewWillTransitionToSize: hook on the
// watch page (a method is hooked once). Closing the Duo with the watch page
// open hides the status bar along with the fold, instead of after it.
void YTKACEDuoStatusBarWillTransition(UIViewController *watch, CGSize size,
                                      id<UIViewControllerTransitionCoordinator> coordinator) {
    if (!DUOIsDuo() || watch == nil) return;
    YTKACETransitionSize = size;
    if (YTKACELastWatch == nil) YTKACELastWatch = watch;
    YTKACEUpdateDuoStatusBarAnimated(YTKACELastWatch, coordinator);
    void (^finish)(id) = ^(__unused id context) {
        YTKACETransitionSize = CGSizeZero;
        UIViewController *current = YTKACELastWatch;
        if (current != nil) YTKACEUpdateDuoStatusBarAnimated(current, nil);
    };
    if (coordinator != nil) [coordinator animateAlongsideTransition:nil completion:finish];
    else finish(nil);
}

BOOL YTKACEDuoWatchCollapsedRecently(void) {
    return YTKACECollapseTime > 0 && CACurrentMediaTime() - YTKACECollapseTime < 0.8;
}

void YTKACEDuoTabsRefresh(void);
void YTKACEDuoTabsHideNow(void);

// Read by NavigationBehaviorHooks.mm, so whichever view controller YouTube
// asks about the status bar (YTAppViewController on newer builds) hides it too.
BOOL YTKACEDuoStatusBarShouldHide(void) {
    return YTKACEStatusHidden;
}

// Read by DuoTabBar.mm: YouTube's glass tab bar (forced Liquid Glass) stays in
// place under the open watch page instead of sliding off, so it still counts
// as showing, but the system bar the tabs are mirrored into sits above the app.
BOOL YTKACEDuoWatchExpanded(void) {
    UIViewController *watch = YTKACELastWatch;
    if (watch == nil || YTKACELastWatchLayout < YTKACEWatchLayoutOpen) return NO;
    if (watch.isViewLoaded && (watch.view.window == nil || watch.view.hidden)) return NO;
    return YES;
}

static void YTKACERefreshStatusBar(UIViewController *watch, id<UIViewControllerTransitionCoordinator> coordinator) {
    UIWindow *window = watch.isViewLoaded ? watch.view.window : nil;
    if (window == nil) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (candidate.isKeyWindow) window = candidate;
            }
        }
    }
    void (^update)(void) = ^{
        [watch setNeedsStatusBarAppearanceUpdate];
        for (UIViewController *c = window.rootViewController; c != nil; c = c.presentedViewController) {
            [c setNeedsStatusBarAppearanceUpdate];
        }
    };
    if (coordinator != nil) {
        [coordinator animateAlongsideTransition:^(__unused id context) { update(); } completion:nil];
        return;
    }
    // Layout still pending (the app's first screen, while it starts) would otherwise
    // be animated along with the status bar: placeholders grew out of the top-left
    // corner at launch.
    static CFTimeInterval firstCall;
    if (firstCall == 0) firstCall = CACurrentMediaTime();
    if (window == nil || CACurrentMediaTime() - firstCall < 2.0 ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        [UIView performWithoutAnimation:update];
        return;
    }
    [window layoutIfNeeded];
    [UIView animateWithDuration:0.2 animations:update];
}

// The closed screen keeps the vertical bar's column (84 pt) out of the safe area,
// for the tab bar. With the watch page open the tab bar is put away, so the column
// was left empty: the seek bar, description, chapters and comments all stopped short
// of the right edge. YouTube's panels read the safe area from their own views (not
// through the watch page's view controller), so while the watch page is open on the
// closed screen every view in that window reads the safe area without the column.
// Only the camera is up there, and the video already runs under it.
static NSInteger YTKACEReclaimedEdge;
static __weak UIWindow *YTKACEReclaimWindow;
static IMP YTKACEOrigSafeAreaInsets;

// Which views get the column: the window itself (YouTube's panels read the window's
// safe area) and the watch page's own views. The pages under it (Home, Library) keep
// theirs, so closing the watch page into the miniplayer doesn't lay them out again.
// The player's top row (pause toggle, cast, captions, settings) keeps it too, so it
// stays clear of the camera.
static __weak UIView *YTKACEReclaimRoot;

static BOOL YTKACEInPlayerTopRow(UIView *view, UIWindow *window) {
    BOOL overlay = NO;
    for (UIView *current = view.superview; current != nil; current = current.superview) {
        if ([NSStringFromClass(current.class) containsString:@"PlayerOverlay"]) { overlay = YES; break; }
    }
    if (!overlay && ![NSStringFromClass(view.class) containsString:@"PlayerOverlay"]) return NO;
    CGRect frame = [view convertRect:view.bounds toView:window];
    // A row along the top, not the whole overlay.
    return CGRectGetMinY(frame) < 60.0 && CGRectGetHeight(frame) < 120.0;
}

// Diagnostics (debug logs on): which views ask for the safe area while the column is
// given back, and whether they got it. Logged when the watch page closes.
static NSCountedSet<NSString *> *YTKACESafeAreaAsks;

// Which views get the column, switchable from the log screen while tracking this
// down: 0 the watch page only (default), 1 the window only, 2 both, 3 none,
// 4 iOS's own vertical bar switch instead.
NSInteger YTKACEDuoColumnScope(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:@"YTKACE.Debug.DuoColumnScope2"];
}

// With the vertical bar off the closed screen keeps an 82 pt band along the top for
// the camera, even with the status bar hidden, which left the video sitting low.
// The watch page's views read a top inset of 0, so the video runs up to the top
// edge (under the camera). The player's own controls keep the band, so its top row
// (autoplay, cast, captions, settings) stays clear of the camera.
static BOOL YTKACEInPlayerControls(UIView *view) {
    for (UIView *current = view; current != nil; current = current.superview) {
        NSString *name = NSStringFromClass(current.class);
        if ([name containsString:@"PlayerOverlay"] || [name containsString:@"ControlsOverlay"]) return YES;
        if ([name isEqualToString:@"YTPlayerView"]) return NO;
    }
    return NO;
}

static UIEdgeInsets YTKACETopForWatchPage(UIView *view, UIEdgeInsets insets) {
    if (!YTKACEVerticalBarOff || insets.top <= 0.0) return insets;
    UIViewController *watch = YTKACELastWatch;
    UIView *root = watch.isViewLoaded ? watch.view : nil;
    if (root == nil || view.window == nil || view.window != root.window) return insets;
    if (view != root && ![view isDescendantOfView:root]) return insets;
    if (YTKACEInPlayerControls(view)) return insets;
    insets.top = 0.0;
    return insets;
}

static BOOL YTKACEInMiniplayer(UIView *view, UIView *root) {
    for (UIView *current = view; current != nil && current != root; current = current.superview) {
        NSString *name = NSStringFromClass(current.class);
        if ([name containsString:@"Miniplayer"] || [name containsString:@"MiniPlayer"]) return YES;
    }
    return NO;
}

BOOL YTKACEDuoInPanel(UIView *view);

// Asked on every safe-area read: the stored choice, read at most once a second.
static NSInteger YTKACECachedColumnScope(void) {
    static NSInteger scope = -1;
    static CFTimeInterval read;
    if (scope < 0 || CACurrentMediaTime() - read > 1.0) { scope = YTKACEDuoColumnScope(); read = CACurrentMediaTime(); }
    return scope;
}

static UIEdgeInsets YTKACESafeAreaInsets(UIView *self, SEL _cmd) {
    UIEdgeInsets insets = ((UIEdgeInsets (*)(id, SEL))YTKACEOrigSafeAreaInsets)(self, _cmd);
    if (YTKACEVerticalBarOff && ![self isKindOfClass:UIWindow.class]) return YTKACETopForWatchPage(self, insets);
    // A panel over Shorts (comments, description) on the closed screen: the tab bar
    // is put away while it shows, so its rows reach the edge instead of stopping at
    // the empty column. Panels on the watch page are covered below.
    if ((insets.right >= DUOVerticalBarColumnWidth || insets.left >= DUOVerticalBarColumnWidth) &&
        ![self isKindOfClass:UIWindow.class] && YTKACECachedColumnScope() != 3) {
        UIWindow *window = self.window;
        BOOL closed = window != nil && MAX(CGRectGetWidth(window.bounds), CGRectGetHeight(window.bounds)) < 800.0;
        BOOL watchHandles = YTKACEReclaimedEdge != 0 && YTKACEReclaimRoot != nil && [self isDescendantOfView:YTKACEReclaimRoot];
        if (closed && !watchHandles && YTKACEDuoInPanel(self)) {
            if (insets.right >= DUOVerticalBarColumnWidth) insets.right -= DUOVerticalBarColumnWidth;
            else insets.left -= DUOVerticalBarColumnWidth;
            if (YTKACEDebugLogsEnabled()) {
                if (YTKACESafeAreaAsks == nil) YTKACESafeAreaAsks = [NSCountedSet set];
                [YTKACESafeAreaAsks addObject:[NSString stringWithFormat:@"panel + %@", NSStringFromClass(self.class)]];
            }
            return insets;
        }
    }
    if (YTKACEReclaimedEdge == 0) return insets;
    BOOL isWindow = [self isKindOfClass:UIWindow.class];
    UIWindow *window = isWindow ? (UIWindow *)self : self.window;
    if (window == nil || window != YTKACEReclaimWindow) return insets;
    NSInteger scope = YTKACECachedColumnScope();
    BOOL give = YES;
    NSString *why = @"";
    if (isWindow) {
        // Not by default: parts of the pages under the watch page (Home's feed, as it
        // refreshed while a new video played) laid out from the window's safe area and
        // kept the column until scrolled.
        // Never, whatever the debug scope says (the "Win"/"Both" choices were left
        // on by accident and brought this back).
        give = NO;
        why = @"window";
    } else {
        UIView *root = YTKACEReclaimRoot;
        BOOL inWatch = root != nil && [self isDescendantOfView:root];
        BOOL topRow = inWatch && YTKACEInPlayerTopRow(self, window);
        // The miniplayer lives in the watch page too; given the column it was placed
        // under the tab bar when the page closed.
        BOOL mini = inWatch && YTKACEInMiniplayer(self, root);
        give = inWatch && !topRow && !mini && (scope == 0 || scope == 2);
        why = !inWatch ? @"outside" : (topRow ? @"toprow" : (mini ? @"mini" : @"watch"));
    }
    if (YTKACEDebugLogsEnabled()) {
        if (YTKACESafeAreaAsks == nil) YTKACESafeAreaAsks = [NSCountedSet set];
        [YTKACESafeAreaAsks addObject:[NSString stringWithFormat:@"%@ %@ %@", why, give ? @"+" : @"-",
                                       NSStringFromClass(self.class)]];
    }
    if (!give) return insets;
    if (YTKACEReclaimedEdge == 2) insets.right = MAX(0.0, insets.right - DUOVerticalBarColumnWidth);
    else insets.left = MAX(0.0, insets.left - DUOVerticalBarColumnWidth);
    return insets;
}

static void YTKACENotifySafeArea(UIView *root);

// A panel came up over Shorts on the closed screen: its rows had laid out from the
// safe area before the panel was known, so they're told it changed.
void YTKACEDuoRefreshSafeArea(UIView *root) {
    if (root == nil) return;
    YTKACENotifySafeArea(root);
    if (YTKACEDebugLogsEnabled()) {
        UIWindow *window = root.window;
        CGRect frame = window != nil ? [root convertRect:root.bounds toView:window] : root.frame;
        YTKACEDebugLog(@"duo-panel", @"%@ frame=%@ safe=%@ asks=%@", NSStringFromClass(root.class),
                       NSStringFromCGRect(frame), NSStringFromUIEdgeInsets(root.safeAreaInsets),
                       [[YTKACESafeAreaAsks.allObjects filteredArrayUsingPredicate:
                         [NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'panel'"]] componentsJoinedByString:@","]);
    }
}

// Views cache layout from the safe area; tell them it changed.
static void YTKACENotifySafeArea(UIView *root) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (queue.count != 0 && visited++ < 4000) {
        UIView *view = queue.lastObject;
        [queue removeLastObject];
        [view safeAreaInsetsDidChange];
        [view setNeedsLayout];
        [queue addObjectsFromArray:view.subviews];
    }
}

static void YTKACEReclaimBarColumn(UIViewController *watch, NSInteger edge,
                                   id<UIViewControllerTransitionCoordinator> coordinator) {
    UIWindow *window = watch.isViewLoaded ? watch.view.window : nil;
    if (YTKACEOrigSafeAreaInsets == NULL) edge = 0;
    if (edge == YTKACEReclaimedEdge && (edge == 0 || window == YTKACEReclaimWindow)) return;
    UIWindow *target = window ?: YTKACEReclaimWindow;
    YTKACEDebugLog(@"duo-status", @"column edge=%ld (was %ld)", (long)edge, (long)YTKACEReclaimedEdge);
    UIView *root = watch.isViewLoaded ? watch.view : nil;
    if (edge == 0 && YTKACESafeAreaAsks.count != 0) {
        NSArray *sorted = [YTKACESafeAreaAsks.allObjects sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            NSUInteger ca = [YTKACESafeAreaAsks countForObject:a], cb = [YTKACESafeAreaAsks countForObject:b];
            return ca > cb ? NSOrderedAscending : (ca < cb ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableString *line = [NSMutableString string];
        NSUInteger shown = 0;
        for (NSString *key in sorted) {
            if (shown++ >= 40) break;
            [line appendFormat:@"\n  %4lu %@", (unsigned long)[YTKACESafeAreaAsks countForObject:key], key];
        }
        YTKACEDebugLog(@"duo-asks", @"scope=%ld safe area asks while open:%@", (long)YTKACEDuoColumnScope(), line);
        [YTKACESafeAreaAsks removeAllObjects];
    }
    void (^apply)(void) = ^{
        YTKACEReclaimedEdge = edge;
        YTKACEReclaimWindow = edge != 0 ? window : nil;
        if (edge != 0) YTKACEReclaimRoot = root;
        if (target == nil) return;
        // Only the watch page lays out again; the pages under it are left alone.
        [target safeAreaInsetsDidChange];
        if (root != nil) {
            YTKACENotifySafeArea(root);
            [root layoutIfNeeded];
        }
        if (edge == 0) {
            for (UIView *row in YTKACEShiftedTopRows.allObjects) row.transform = CGAffineTransformIdentity;
        }
        if (edge == 0) YTKACEReclaimRoot = nil;
    };
    if (coordinator != nil) {
        [coordinator animateAlongsideTransition:^(__unused id context) { apply(); } completion:nil];
    } else if (edge != 0) {
        // Opening: at once, before YouTube works out its opening animation, so the
        // video grows straight to the full width (animated in, it grew first to the
        // narrow width and overlapped as it widened).
        [UIView performWithoutAnimation:apply];
    } else if (target != nil) {
        [UIView animateWithDuration:0.3 delay:0.0 usingSpringWithDamping:1.0 initialSpringVelocity:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState animations:apply completion:nil];
    } else {
        apply();
    }
}

// iOS 27.1: UIViewController.preferredVerticalBarBehavior. Returning Disabled (1)
// takes the vertical bar away: its column leaves the safe area and the status bar
// goes back to the top edge, with the system's own animation. UIKit's header names
// a fullscreen video player as the case for it. While the watch page is open on the
// closed screen, every view controller in the app answers Disabled (the preference
// flows up to the window, or to the nearest presentation, such as a sheet).
static IMP YTKACEOrigVerticalBarBehavior;

static NSInteger YTKACEVerticalBarBehavior(UIViewController *self, SEL _cmd) {
    if (YTKACEVerticalBarOff) return 1;
    return YTKACEOrigVerticalBarBehavior != NULL
        ? ((NSInteger (*)(id, SEL))YTKACEOrigVerticalBarBehavior)(self, _cmd) : 0;
}

static BOOL YTKACESystemVerticalBarControl(void) {
    // Off: turning the bar off made iOS lay out the whole app again (status bar axis,
    // safe area) on every open and close, and kept an 82 pt band at the top. Kept for
    // reference behind the debug switch (scope 4).
    if (YTKACEDuoColumnScope() != 4) return NO;
    return YTKACEOrigVerticalBarBehavior != NULL &&
        [UIViewController instancesRespondToSelector:NSSelectorFromString(@"setNeedsUpdateOfVerticalBarConfiguration")] &&
        YTKACEDuoColumnScope() != 3;
}

static void YTKACESetVerticalBarOff(UIWindow *window, BOOL off) {
    if (off == YTKACEVerticalBarOff) return;
    // The tab bar goes first, at once: with the bar off the system turns it into a
    // bottom bar, which showed for a moment while it slid away.
    if (off) YTKACEDuoTabsHideNow();
    YTKACEVerticalBarOff = off;
    YTKACEDebugLog(@"duo-status", @"vertical bar %@", off ? @"off (watch page)" : @"back");
    SEL update = NSSelectorFromString(@"setNeedsUpdateOfVerticalBarConfiguration");
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    if (window != nil) [windows addObject:window];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (![windows containsObject:candidate]) [windows addObject:candidate];
        }
    }
    for (UIWindow *each in windows) {
        for (UIViewController *c = each.rootViewController; c != nil; c = c.presentedViewController) {
            if ([c respondsToSelector:update]) ((void (*)(id, SEL))objc_msgSend)(c, update);
        }
    }
    YTKACEDuoTabsRefresh();
    // YouTube keeps the watch page laid out for the old width when the system changes
    // the safe area under it (closing the Duo with the watch page open left the column
    // empty until the page was reopened). Lay it out again once the change is in, and
    // again after the system's animation.
    UIViewController *watch = YTKACELastWatch;
    UIView *root = watch.isViewLoaded ? watch.view : nil;
    if (root == nil) return;
    YTKACENotifySafeArea(root);
    __weak UIView *weakRoot = root;
    for (NSNumber *delay in @[@0.05, @0.45]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *strong = weakRoot;
            if (strong == nil || strong.window == nil) return;
            YTKACENotifySafeArea(strong);
            [strong layoutIfNeeded];
        });
    }
}

static void YTKACEUpdateDuoStatusBarAnimated(UIViewController *watch,
                                             id<UIViewControllerTransitionCoordinator> coordinator) {
    BOOL hide = NO;
    BOOL closedOpenWatch = NO;
    UIWindow *window = watch.isViewLoaded ? watch.view.window : nil;
    NSInteger edge = DUOVerticalBarEdge(window);
    if (YTKACEDuoWatchExpanded()) {
        // Only on the closed (folded) screen, where the status items sit at
        // the top of the vertical bar column right over the video. Open, the
        // status bar stays: hiding it there changed the space YouTube lays the
        // watch page and the miniplayer out in, so switching between them
        // jumped. Same closed test as FullscreenControls.mm (longest side
        // under 800 pt; closed 466 x 678, open 951 x 669).
        // Mid-fold the window still has its old size; go by where it ends up.
        BOOL transitioning = YTKACETransitionSize.width > 0.0;
        CGSize size = transitioning ? YTKACETransitionSize : window.bounds.size;
        BOOL closed = (window != nil || transitioning) && MAX(size.width, size.height) < 800.0;
        // The vertical bar's edge also lags the fold; a closed Duo always has it.
        // With the bar turned off for the watch page the edge reads 0; that's ours,
        // not the screen opening, so it still counts as the closed screen's bar.
        closedOpenWatch = closed && (edge != 0 || transitioning || YTKACEVerticalBarOff);
        hide = closedOpenWatch && YTKACEFeatureEnabled(YTKACEDuoStatusBarHiddenKey);
    }
    if (YTKACESystemVerticalBarControl()) {
        // iOS 27.1's own switch: the system removes the bar, its column from the safe
        // area, and turns the status bar back to the top, animated. Nothing to give
        // back by hand. The status bar that comes back along the top is hidden (with the
        // Duo status bar option on), as video apps do: shown, it pushed the video down.
        YTKACESetVerticalBarOff(window, closedOpenWatch);
    } else {
        YTKACEReclaimBarColumn(watch, closedOpenWatch ? (edge != 0 ? edge : 2) : 0, coordinator);
    }
    if (YTKACEDebugLogsEnabled()) {
        static NSString *last;
        NSString *line = [NSString stringWithFormat:@"layout=%lld expanded=%d edge=%ld hide=%d enabled=%d",
                          YTKACELastWatchLayout, YTKACEDuoWatchExpanded(), (long)edge, hide,
                          YTKACEFeatureEnabled(YTKACEDuoStatusBarHiddenKey)];
        if (![line isEqualToString:last]) {
            last = line;
            YTKACEDebugLog(@"duo-status", @"%@", line);
        }
    }
    if (hide == YTKACEStatusHidden) return;
    YTKACEStatusHidden = hide;
    YTKACERefreshStatusBar(watch, coordinator);
}

static void YTKACEUpdateDuoStatusBar(UIViewController *watch) {
    YTKACEUpdateDuoStatusBarAnimated(watch, nil);
}

// Diagnostics: the watch page's views along the top band and the right-hand column,
// with frames in window coordinates and their own (unchanged) safe area, once the
// watch page has settled open.
static void YTKACEDumpWatchViews(UIViewController *watch) {
    if (!YTKACEDebugLogsEnabled() || !watch.isViewLoaded) return;
    UIWindow *window = watch.view.window;
    if (window == nil) return;
    CGFloat width = CGRectGetWidth(window.bounds);
    NSMutableString *out = [NSMutableString string];
    UIEdgeInsets windowSafe = YTKACEOrigSafeAreaInsets != NULL
        ? ((UIEdgeInsets (*)(id, SEL))YTKACEOrigSafeAreaInsets)(window, @selector(safeAreaInsets)) : window.safeAreaInsets;
    [out appendFormat:@"window=%@ %@ safe=%@ root=%@ watchView=%@ %@",
        NSStringFromClass(window.class), NSStringFromCGRect(window.bounds), NSStringFromUIEdgeInsets(windowSafe),
        NSStringFromClass(window.rootViewController.class), NSStringFromClass(watch.view.class),
        NSStringFromCGRect([watch.view convertRect:watch.view.bounds toView:nil])];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:@[watch.view, @0]];
    NSUInteger lines = 0;
    while (stack.count != 0 && lines < 260) {
        NSArray *item = stack.lastObject;
        [stack removeLastObject];
        UIView *view = item[0];
        NSInteger depth = [item[1] integerValue];
        if (view.hidden || view.alpha < 0.01) continue;
        CGRect frame = [view convertRect:view.bounds toView:nil];
        BOOL top = CGRectGetMinY(frame) < 140.0 && CGRectGetHeight(frame) < 200.0;
        BOOL right = CGRectGetMaxX(frame) > width - 90.0 && CGRectGetMaxX(frame) < width - 1.0 &&
            CGRectGetWidth(frame) > width * 0.5;
        if (top || right || depth < 3) {
            UIEdgeInsets safe = YTKACEOrigSafeAreaInsets != NULL
                ? ((UIEdgeInsets (*)(id, SEL))YTKACEOrigSafeAreaInsets)(view, @selector(safeAreaInsets)) : view.safeAreaInsets;
            [out appendFormat:@"\n%@%@ %@ safeR=%.0f marginR=%.0f%@%@",
                [@"" stringByPaddingToLength:(NSUInteger)MIN(depth, 30) withString:@" " startingAtIndex:0],
                NSStringFromClass(view.class), NSStringFromCGRect(frame), safe.right, view.layoutMargins.right,
                view.insetsLayoutMarginsFromSafeArea ? @"" : @" noSafeMargins", top ? @" [top]" : (right ? @" [short]" : @"")];
            lines++;
        }
        if (depth < 40) {
            for (UIView *sub in view.subviews.reverseObjectEnumerator) [stack addObject:@[sub, @(depth + 1)]];
        }
    }
    YTKACEDebugLog(@"duo-dump", @"%@", out);
}

// Called from ShortsPiP.mm's setWatchViewLayout: hook.
// Fullscreen, or on the way there (FullscreenControls.mm's landscape hold asks).
BOOL YTKACEDuoWatchInFullscreenLayout(void) {
    return YTKACELastWatch != nil && YTKACELastWatchLayout == 3;
}

void YTKACEFullscreenLayoutSettled(long long layout);

void YTKACEDuoWatchLayoutChanged(id watchObject, long long layout) {
    if (!DUOIsDuo() || ![watchObject isKindOfClass:UIViewController.class]) return;
    UIViewController *watch = (UIViewController *)watchObject;
    BOOL wasExpanded = YTKACEDuoWatchExpanded();
    YTKACELastWatch = watch;
    YTKACELastWatchLayout = layout;
    YTKACEPreTransitionLayout = -1;
    YTKACEFullscreenLayoutSettled(layout);
    if (wasExpanded && !YTKACEDuoWatchExpanded()) YTKACECollapseTime = CACurrentMediaTime();
    if (layout == 2 && YTKACEDebugLogsEnabled()) {
        __weak UIViewController *weakDump = watch;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *strong = weakDump;
            if (strong != nil && YTKACEDuoWatchExpanded()) YTKACEDumpWatchViews(strong);
        });
    }
    // The layout is set before the watch page finishes moving; check again
    // once it has, since the window and edge can change with it.
    YTKACEUpdateDuoStatusBar(watch);
    if (wasExpanded != YTKACEDuoWatchExpanded()) YTKACEDuoTabsRefresh();
    __weak UIViewController *weakWatch = watch;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *strongWatch = weakWatch;
        if (strongWatch == nil || strongWatch != YTKACELastWatch) return;
        YTKACEUpdateDuoStatusBar(strongWatch);
        YTKACEDuoTabsRefresh();
    });
}

// The moment the watch page starts to open or close (YouTube's own "will
// transition" notice, from a tap or a released drag): the tab bar, the bar column
// and the status bar move with YouTube's animation instead of after it. Waiting for
// setWatchViewLayout: (sent when the move is done) had the video resize again after
// opening, and the tab bar push the miniplayer aside after closing.

static void YTKACEDuoWatchWillChangeLayout(UIViewController *watch, long long target, NSString *source) {
    if (!DUOIsDuo() || target < 0 || target > 8) return;
    UIViewController *current = watch ?: YTKACELastWatch;
    if (current == nil) return;
    BOOL wasExpanded = YTKACEDuoWatchExpanded();
    if (YTKACEPreTransitionLayout < 0) YTKACEPreTransitionLayout = YTKACELastWatchLayout;
    YTKACELastWatch = current;
    YTKACELastWatchLayout = target;
    YTKACEDebugLog(@"duo-status", @"will layout=%lld (%@)", target, source);
    if (wasExpanded && !YTKACEDuoWatchExpanded()) YTKACECollapseTime = CACurrentMediaTime();
    YTKACEUpdateDuoStatusBar(current);
    if (wasExpanded != YTKACEDuoWatchExpanded()) YTKACEDuoTabsRefresh();
}

// A drag let go before the switch: back to where it was.
static void YTKACEDuoWatchCancelledChange(void) {
    if (YTKACEPreTransitionLayout < 0) return;
    long long previous = YTKACEPreTransitionLayout;
    YTKACEPreTransitionLayout = -1;
    UIViewController *watch = YTKACELastWatch;
    if (watch == nil) return;
    BOOL wasExpanded = YTKACEDuoWatchExpanded();
    YTKACELastWatchLayout = previous;
    YTKACEDebugLog(@"duo-status", @"cancelled, back to layout=%lld", previous);
    YTKACEUpdateDuoStatusBar(watch);
    if (wasExpanded != YTKACEDuoWatchExpanded()) YTKACEDuoTabsRefresh();
}

static NSMutableDictionary<NSString *, NSValue *> *YTKACETransitionOriginals;

static IMP YTKACETransitionOriginal(id receiver, SEL selector) {
    for (Class cls = object_getClass(receiver); cls != Nil; cls = class_getSuperclass(cls)) {
        NSValue *value = YTKACETransitionOriginals[[NSString stringWithFormat:@"%@|%@",
                                                    NSStringFromClass(cls), NSStringFromSelector(selector)]];
        if (value != nil) return (IMP)value.pointerValue;
    }
    return NULL;
}

static UIViewController *YTKACEWatchFrom(id receiver) {
    Class watchClass = NSClassFromString(@"YTWatchLayerViewController");
    if (watchClass != Nil && [receiver isKindOfClass:watchClass]) return receiver;
    return nil;
}

static void YTKACEWillTransitionToLayout(id self, SEL _cmd, long long layout) {
    YTKACEDuoWatchWillChangeLayout(YTKACEWatchFrom(self), layout, NSStringFromSelector(_cmd));
    IMP original = YTKACETransitionOriginal(self, _cmd);
    if (original != NULL) ((void (*)(id, SEL, long long))original)(self, _cmd, layout);
}

static void YTKACEBeganTransitionFromTo(id self, SEL _cmd, long long from, long long to) {
    YTKACEDuoWatchWillChangeLayout(YTKACEWatchFrom(self), to, NSStringFromSelector(_cmd));
    IMP original = YTKACETransitionOriginal(self, _cmd);
    if (original != NULL) ((void (*)(id, SEL, long long, long long))original)(self, _cmd, from, to);
}

static void YTKACECancelledTransition(id self, SEL _cmd, long long from, id completion) {
    YTKACEDuoWatchCancelledChange();
    IMP original = YTKACETransitionOriginal(self, _cmd);
    if (original != NULL) ((void (*)(id, SEL, long long, id))original)(self, _cmd, from, completion);
}

// The class that sends these isn't named in YTKACE, so the watch classes that
// implement them are found at launch, and only hooked with the argument types
// expected (q: the layout number; @?: a completion block).
static void YTKACEInstallWatchTransitionHooks(void) {
    YTKACETransitionOriginals = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSArray *> *wanted = @{
        @"notifyWatchViewWillTransitionToLayout:": @[@"q", [NSValue valueWithPointer:(const void *)YTKACEWillTransitionToLayout]],
        @"handleWatchViewLayoutBeganTransitionFromLayout:toLayout:": @[@"qq", [NSValue valueWithPointer:(const void *)YTKACEBeganTransitionFromTo]],
        @"handleWatchViewLayoutCancelledTransitionFromLayout:withCompletion:": @[@"q@?", [NSValue valueWithPointer:(const void *)YTKACECancelledTransition]],
    };
    for (NSString *name in YTKACEAppClassNames()) {
        if (![name containsString:@"Watch"]) continue;
        Class cls = NSClassFromString(name);
        if (cls == Nil) continue;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *selector = NSStringFromSelector(method_getName(methods[i]));
            NSArray *entry = wanted[selector];
            if (entry == nil) continue;
            // Argument types after self and _cmd, without offsets.
            NSMutableString *args = [NSMutableString string];
            unsigned int argCount = method_getNumberOfArguments(methods[i]);
            for (unsigned int a = 2; a < argCount; a++) {
                char *type = method_copyArgumentType(methods[i], a);
                if (type != NULL) { [args appendString:@(type)]; free(type); }
            }
            const char *returnType = method_copyReturnType(methods[i]);
            BOOL voidReturn = returnType != NULL && returnType[0] == 'v';
            free((void *)returnType);
            if (!voidReturn || ![args isEqualToString:entry[0]]) {
                YTKACEDebugLog(@"duo-status", @"skip %@ %@ args=%@", name, selector, args);
                continue;
            }
            IMP original = NULL;
            if (YTKACEInstallInstanceHook(name, selector, (IMP)[entry[1] pointerValue], &original) && original != NULL) {
                YTKACETransitionOriginals[[NSString stringWithFormat:@"%@|%@", name, selector]] =
                    [NSValue valueWithPointer:(const void *)original];
                YTKACEDebugLog(@"duo-status", @"hooked %@ %@", name, selector);
            }
        }
        free(methods);
    }
}

// The player's top-right buttons (autoplay switch, cast, captions, settings) are
// placed by the controls overlay from its own safe area, which has the column while
// the watch page is open, so they ran under the camera. After each overlay layout,
// the top-right group is moved back left of the column. Undone when the column is.

static void YTKACECollectTopRightControls(UIView *view, CGFloat limit, CGFloat width,
                                          NSMutableArray<UIView *> *found, NSInteger depth) {
    if (depth > 25) return;
    for (UIView *sub in view.subviews) {
        if (sub.hidden || sub.alpha < 0.01) continue;
        if ([sub isKindOfClass:UIControl.class]) {
            CGRect frame = [sub convertRect:sub.bounds toView:nil];
            if (CGRectGetMinY(frame) < 70.0 && CGRectGetHeight(frame) < 70.0 &&
                CGRectGetMaxX(frame) > limit && CGRectGetMinX(frame) > width * 0.3) {
                [found addObject:sub];
            }
            continue;
        }
        YTKACECollectTopRightControls(sub, limit, width, found, depth + 1);
    }
}

void YTKACEDuoKeepTopRowClear(UIView *controls) {
    if (!DUOIsDuo() || controls == nil) return;
    if (YTKACEShiftedTopRows == nil) YTKACEShiftedTopRows = [NSHashTable weakObjectsHashTable];
    UIWindow *window = controls.window;
    BOOL active = YTKACEReclaimedEdge == 2 && window != nil && window == YTKACEReclaimWindow &&
        YTKACEDuoColumnScope() != 3;
    // Back where YouTube put them, then measure.
    for (UIView *row in YTKACEShiftedTopRows.allObjects) {
        if ([row isDescendantOfView:controls]) row.transform = CGAffineTransformIdentity;
    }
    if (!active) return;
    CGFloat width = CGRectGetWidth(window.bounds);
    CGFloat limit = width - DUOVerticalBarColumnWidth - 4.0;
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    YTKACECollectTopRightControls(controls, limit, width, found, 0);
    if (found.count == 0) return;
    // One container for the whole group: the deepest view that holds every button
    // found. Moving each button's own container moved nested ones twice.
    UIView *common = found.firstObject.superview;
    while (common != nil && common != controls) {
        BOOL holdsAll = YES;
        for (UIView *control in found) {
            if (![control isDescendantOfView:common]) { holdsAll = NO; break; }
        }
        if (holdsAll) break;
        common = common.superview;
    }
    if (common == nil) return;
    CGRect commonFrame = [common convertRect:common.bounds toView:nil];
    // Not a container that spans the overlay (the collapse button on the left would move
    // too): then each button moves on its own.
    NSArray<UIView *> *targets = (common != controls && CGRectGetMinY(commonFrame) < 70.0 &&
                                  CGRectGetWidth(commonFrame) < width * 0.75) ? @[common] : found;
    CGFloat right = 0.0;
    for (UIView *control in found) right = MAX(right, CGRectGetMaxX([control convertRect:control.bounds toView:nil]));
    CGFloat overlap = ceil(right - limit);
    if (overlap <= 0.5) return;
    for (UIView *target in targets) {
        target.transform = CGAffineTransformMakeTranslation(-overlap, 0.0);
        [YTKACEShiftedTopRows addObject:target];
    }
    YTKACEDebugLog(@"duo-toprow", @"moved %lu view(s) (%@) by %.0f", (unsigned long)targets.count,
                   NSStringFromClass(targets.firstObject.class), overlap);
}

// Called from DuoDeskPlayer.mm's YTKACEDuoPlayerLayout on every player layout:
// folding, unfolding or rotating with the watch page open changes the edge
// without a new watch layout.
void YTKACEDuoStatusBarPlayerLayout(UIView *player) {
    if (player.window == nil) return;
    if (YTKACEDebugLogsEnabled()) {
        // For size jumps between the miniplayer and the watch page: every
        // change in the player's frame or the window's safe area.
        static NSString *last;
        UIWindow *window = player.window;
        // What the watch page and the status bar report at the same moment: a jump of the
        // player in open portrait (82 -> 40 -> 82) follows one of them.
        UIViewController *watch = YTKACELastWatch;
        CGFloat watchTop = watch.isViewLoaded ? watch.view.safeAreaInsets.top : -1;
        CGFloat bar = window.windowScene.statusBarManager.statusBarFrame.size.height;
        NSString *line = [NSString stringWithFormat:@"layout=%lld player=%@ safe=%@ window=%@ status=%d watchTop=%.0f sb=%.0f",
                          YTKACELastWatchLayout,
                          NSStringFromCGRect([player convertRect:player.bounds toView:window]),
                          NSStringFromUIEdgeInsets(window.safeAreaInsets),
                          NSStringFromCGRect(window.bounds), YTKACEStatusHidden, watchTop, bar];
        if (![line isEqualToString:last]) {
            last = line;
            YTKACEDebugLog(@"duo-layout", @"%@", line);
        }
    }
    UIViewController *watch = YTKACELastWatch;
    if (watch != nil && YTKACEDuoWatchExpanded()) YTKACEUpdateDuoStatusBar(watch);
}

static IMP YTKACEOrigWatchStatusHidden;

static BOOL YTKACEWatchStatusHidden(UIViewController *self, SEL _cmd) {
    if (YTKACEStatusHidden) return YES;
    return ((BOOL (*)(id, SEL))YTKACEOrigWatchStatusHidden)(self, _cmd);
}

// A sheet over the watch page (the player's settings) answered "status bar shown"
// while the watch page answered "hidden": every sheet layout flipped the status bar,
// which laid the sheet out again, until iOS killed the app as frozen. While the
// status bar is hidden for the watch page, sheets and cards over it agree.
static NSMutableDictionary<NSString *, NSValue *> *YTKACESheetStatusOriginals;

static BOOL YTKACESheetStatusHidden(UIViewController *self, SEL _cmd) {
    if (YTKACEStatusHidden) return YES;
    for (Class cls = object_getClass(self); cls != Nil; cls = class_getSuperclass(cls)) {
        NSValue *value = YTKACESheetStatusOriginals[NSStringFromClass(cls)];
        if (value != nil) return ((BOOL (*)(id, SEL))value.pointerValue)(self, _cmd);
    }
    return NO;
}

void YTKACEInstallDuoStatusBarHooks(void) {
    if (!DUOIsDuo()) return;
    if ([UIViewController instancesRespondToSelector:NSSelectorFromString(@"preferredVerticalBarBehavior")]) {
        YTKACEInstallInstanceHook(@"UIViewController", @"preferredVerticalBarBehavior",
                                  (IMP)YTKACEVerticalBarBehavior, &YTKACEOrigVerticalBarBehavior);
    }
    YTKACEInstallWatchTransitionHooks();
    YTKACESheetStatusOriginals = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"YTBottomSheetController", @"YTContextualSheetViewController",
                             @"YTPopoverViewController"]) {
        IMP original = NULL;
        if (YTKACEInstallInstanceHook(name, @"prefersStatusBarHidden",
                                      (IMP)YTKACESheetStatusHidden, &original) && original != NULL) {
            YTKACESheetStatusOriginals[name] = [NSValue valueWithPointer:(const void *)original];
        }
    }
    YTKACEInstallInstanceHook(@"UIView", @"safeAreaInsets",
                              (IMP)YTKACESafeAreaInsets, &YTKACEOrigSafeAreaInsets);
    YTKACEInstallInstanceHook(@"YTWatchLayerViewController", @"prefersStatusBarHidden",
                              (IMP)YTKACEWatchStatusHidden, &YTKACEOrigWatchStatusHidden);
}
