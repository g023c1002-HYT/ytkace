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

BOOL YTKACEDuoWatchCollapsedRecently(void) {
    return YTKACECollapseTime > 0 && CACurrentMediaTime() - YTKACECollapseTime < 0.8;
}

void YTKACEDuoTabsRefresh(void);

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

static void YTKACERefreshStatusBar(UIViewController *watch) {
    UIWindow *window = watch.isViewLoaded ? watch.view.window : nil;
    if (window == nil) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (candidate.isKeyWindow) window = candidate;
            }
        }
    }
    [UIView animateWithDuration:0.2 animations:^{
        [watch setNeedsStatusBarAppearanceUpdate];
        for (UIViewController *c = window.rootViewController; c != nil; c = c.presentedViewController) {
            [c setNeedsStatusBarAppearanceUpdate];
        }
    }];
}

static void YTKACEUpdateDuoStatusBar(UIViewController *watch) {
    BOOL hide = NO;
    NSInteger edge = 0;
    if (YTKACEFeatureEnabled(YTKACEDuoStatusBarHiddenKey) && YTKACEDuoWatchExpanded()) {
        UIWindow *window = watch.isViewLoaded ? watch.view.window : nil;
        edge = DUOVerticalBarEdge(window);
        // Only on the closed (folded) screen, where the status items sit at
        // the top of the vertical bar column right over the video. Open, the
        // status bar stays: hiding it there changed the space YouTube lays the
        // watch page and the miniplayer out in, so switching between them
        // jumped. Same closed test as FullscreenControls.mm (longest side
        // under 800 pt; closed 466 x 678, open 951 x 669).
        CGSize size = window.bounds.size;
        BOOL closed = window != nil && MAX(size.width, size.height) < 800.0;
        hide = edge != 0 && closed;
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
    YTKACERefreshStatusBar(watch);
}

// Called from ShortsPiP.mm's setWatchViewLayout: hook.
void YTKACEDuoWatchLayoutChanged(id watchObject, long long layout) {
    if (!DUOIsDuo() || ![watchObject isKindOfClass:UIViewController.class]) return;
    UIViewController *watch = (UIViewController *)watchObject;
    BOOL wasExpanded = YTKACEDuoWatchExpanded();
    YTKACELastWatch = watch;
    YTKACELastWatchLayout = layout;
    if (wasExpanded && !YTKACEDuoWatchExpanded()) YTKACECollapseTime = CACurrentMediaTime();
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
        NSString *line = [NSString stringWithFormat:@"layout=%lld player=%@ safe=%@ window=%@ status=%d",
                          YTKACELastWatchLayout,
                          NSStringFromCGRect([player convertRect:player.bounds toView:window]),
                          NSStringFromUIEdgeInsets(window.safeAreaInsets),
                          NSStringFromCGRect(window.bounds), YTKACEStatusHidden];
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

void YTKACEInstallDuoStatusBarHooks(void) {
    if (!DUOIsDuo()) return;
    YTKACEInstallInstanceHook(@"YTWatchLayerViewController", @"prefersStatusBarHidden",
                              (IMP)YTKACEWatchStatusHidden, &YTKACEOrigWatchStatusHidden);
}
