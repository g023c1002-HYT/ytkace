#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import "DuoKit.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>

static NSString *const YTKACEAutoFullscreenKey = @"YTKACE.Preference.Player.AutoFullscreen";
static NSString *const YTKACEExitFullscreenKey = @"YTKACE.Preference.Player.ExitFullscreenAtEnd";
static NSString *const YTKACEPortraitFullscreenKey = @"YTKACE.Preference.Player.PortraitFullscreen";

// Time to let the watch page finish opening or resizing before toggling fullscreen.
static const NSTimeInterval YTKACEFullscreenSettleDelay = 0.6;
// The Duo's outer screen is 466x678pt, the inner one 951x669pt.
static const CGFloat YTKACEDuoClosedMaxSide = 800.0;

static NSString *YTKACEFullscreenEnteredVideo;
static NSString *YTKACEFullscreenExitedVideo;

static IMP OriginalAllowedFullscreenOrientations;
static IMP OriginalWatchSupportedOrientations;
static IMP OriginalLegacyUpdateOrientations;
static IMP OriginalRequestFullscreenGeometry;
static IMP OriginalCompleteFullscreenPresentation;
static IMP OriginalWatchTransitionToSize;

static UIInterfaceOrientation YTKACEPreferredFullscreenOrientation(void) {
    if (!YTKACEMasterEnabled()) return UIInterfaceOrientationUnknown;

    id value = YTKACEPreferenceObject(YTKACEFullscreenOrientationKey);
    if ([value isEqual:@(YTKACEFullscreenOrientationLeft)]) return UIInterfaceOrientationLandscapeLeft;
    if ([value isEqual:@(YTKACEFullscreenOrientationRight)]) return UIInterfaceOrientationLandscapeRight;
    return UIInterfaceOrientationUnknown;
}

static UIInterfaceOrientationMask YTKACEFullscreenMask(UIInterfaceOrientation orientation) {
    return (UIInterfaceOrientationMask)(1UL << orientation);
}

static UIInterfaceOrientationMask YTKACEConstrainFullscreenLandscape(UIInterfaceOrientationMask mask) {
    if (!(mask & UIInterfaceOrientationMaskLandscape)) return mask;

    UIInterfaceOrientation preferred = YTKACEPreferredFullscreenOrientation();
    if (preferred == UIInterfaceOrientationUnknown) return mask;
    return (mask & ~UIInterfaceOrientationMaskLandscape) | YTKACEFullscreenMask(preferred);
}

// Keep YouTube's choice (vertical videos stay portrait) and only pick the
// landscape side. Portrait Fullscreen lets any video stay upright: YouTube's
// own swipe up then goes fullscreen without forcing a rotation.
static UIInterfaceOrientationMask YTKACEAllowedFullscreenOrientations(id receiver, SEL selector) {
    UIInterfaceOrientationMask mask =
        ((UIInterfaceOrientationMask (*)(id, SEL))OriginalAllowedFullscreenOrientations)(receiver, selector);
    if (YTKACEFeatureEnabled(YTKACEPortraitFullscreenKey)) mask |= UIInterfaceOrientationMaskAllButUpsideDown;
    return YTKACEConstrainFullscreenLandscape(mask);
}

static BOOL YTKACEWatchIsFullscreen(id receiver) {
    SEL selector = NSSelectorFromString(@"isWatchFullScreen");
    return [receiver respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(receiver, selector);
}

static BOOL YTKACEWatchHasLensOverlay(id receiver) {
    Ivar lens = class_getInstanceVariable(object_getClass(receiver), "_lensPostCaptureViewController");
    return lens != NULL && ivar_getTypeEncoding(lens)[0] == '@' && object_getIvar(receiver, lens) != nil;
}

// Landscape fullscreen on the closed Duo, held sideways while the phone itself is
// upright: pulling down Notification Center and letting go made the system match the
// phone again (portrait), and YouTube left fullscreen. The system doesn't go back to
// landscape by itself afterwards either: any later look at the orientations (the
// player's settings sheet opening or closing) turned the screen upright. So from then
// on, for as long as the video stays fullscreen, every level UIKit asks (the app, its
// root screen, the watch page) answers landscape. It ends with fullscreen: the watch
// page leaving that layout, YouTube asking for portrait, the phone turned upright by
// hand, or the Duo opened.
static BOOL YTKACEHoldLandscape;
static BOOL YTKACEHoldSawLandscape;            // the phone itself was sideways
static CFTimeInterval YTKACEHoldActiveSince;   // app active again; 0 while inactive

BOOL YTKACEDuoWatchInFullscreenLayout(void);

static UIWindow *YTKACEHoldWindow(void) {
    id player = YTKACESponsorActiveController();
    return [player isKindOfClass:UIViewController.class] ? ((UIViewController *)player).viewIfLoaded.window : nil;
}

// A screen on top that can't be sideways at all is left alone: with no orientation in
// common UIKit may raise an exception.
static BOOL YTKACEHoldTopAllowsLandscape(void) {
    UIViewController *top = YTKACEHoldWindow().rootViewController.presentedViewController;
    if (top == nil) return YES;
    while (top.presentedViewController != nil) top = top.presentedViewController;
    // Its answer can come back through the hooks below.
    static BOOL asking;
    if (asking) return YES;
    asking = YES;
    BOOL allows = (top.supportedInterfaceOrientations & UIInterfaceOrientationMaskLandscape) != 0;
    asking = NO;
    return allows;
}

// The layout is asked live, so a swipe down that is let go again keeps the hold.
static BOOL YTKACEHoldingLandscape(void) {
    return YTKACEHoldLandscape && YTKACEDuoWatchInFullscreenLayout();
}

static void YTKACEReleaseLandscape(NSString *why) {
    if (!YTKACEHoldLandscape) return;
    YTKACEHoldLandscape = NO;
    YTKACEDebugLog(@"fullscreen", @"hold released (%@)", why);
    // The system still has the landscape-only answer: have it ask again.
    if (@available(iOS 16.0, *)) {
        [YTKACEHoldWindow().rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
    }
}

// The watch page finished moving to a layout (DuoStatusBar.mm); 3 is fullscreen.
void YTKACEFullscreenLayoutSettled(long long layout) {
    if (layout != 3) YTKACEReleaseLandscape([NSString stringWithFormat:@"layout %lld", layout]);
}

// Portrait asked for while held. With the app inactive that is the phone's own
// orientation showing through: dropped. With the app active it is a way out of
// fullscreen (the button, the end of the video): the hold ends and it goes through.
static BOOL YTKACEHoldDropsPortrait(NSString *who, UIInterfaceOrientationMask mask) {
    if (!YTKACEHoldingLandscape() || (mask & UIInterfaceOrientationMaskLandscape) != 0) return NO;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        YTKACEDebugLog(@"fullscreen", @"hold: dropped %@ request for %lu", who, (unsigned long)mask);
        return YES;
    }
    YTKACEReleaseLandscape([NSString stringWithFormat:@"%@ asked for %lu", who, (unsigned long)mask]);
    return NO;
}

// Turned from sideways to upright by hand: leaves fullscreen as usual. With rotation
// locked the phone never reports sideways, so the hold stays. The first moment after
// Notification Center is skipped, since the phone's orientation is reported again then.
static void YTKACEHoldDeviceTurned(void) {
    if (!YTKACEHoldLandscape || YTKACEHoldActiveSince == 0 ||
        CACurrentMediaTime() - YTKACEHoldActiveSince < 1.0) return;
    UIDeviceOrientation orientation = UIDevice.currentDevice.orientation;
    if (UIDeviceOrientationIsLandscape(orientation)) YTKACEHoldSawLandscape = YES;
    else if (orientation == UIDeviceOrientationPortrait && YTKACEHoldSawLandscape) YTKACEReleaseLandscape(@"phone turned upright");
}

static UIInterfaceOrientationMask YTKACEHeldMask(UIInterfaceOrientationMask mask, NSString *who) {
    if (!YTKACEHoldTopAllowsLandscape()) return mask;
    UIInterfaceOrientationMask held = mask & UIInterfaceOrientationMaskLandscape;
    if (held == 0) held = UIInterfaceOrientationMaskLandscape;
    static CFTimeInterval lastLog;
    if (held != mask && CACurrentMediaTime() - lastLog > 0.3) {
        lastLog = CACurrentMediaTime();
        YTKACEDebugLog(@"fullscreen", @"hold: %@ asked, %lu -> %lu", who, (unsigned long)mask, (unsigned long)held);
    }
    return held;
}

static IMP OriginalAppOrientationsForWindow, OriginalDelegateOrientationsForWindow, OriginalRootOrientations;
static IMP OriginalSceneGeometryRequest;

static UIInterfaceOrientationMask YTKACEAppOrientationsForWindow(id receiver, SEL selector, UIWindow *window) {
    UIInterfaceOrientationMask mask =
        ((UIInterfaceOrientationMask (*)(id, SEL, id))OriginalAppOrientationsForWindow)(receiver, selector, window);
    return YTKACEHoldingLandscape() ? YTKACEHeldMask(mask, @"app") : mask;
}

static UIInterfaceOrientationMask YTKACEDelegateOrientationsForWindow(id receiver, SEL selector, id app, UIWindow *window) {
    UIInterfaceOrientationMask mask =
        ((UIInterfaceOrientationMask (*)(id, SEL, id, id))OriginalDelegateOrientationsForWindow)(receiver, selector, app, window);
    return YTKACEHoldingLandscape() ? YTKACEHeldMask(mask, @"delegate") : mask;
}

static UIInterfaceOrientationMask YTKACERootOrientations(id receiver, SEL selector) {
    UIInterfaceOrientationMask mask = ((UIInterfaceOrientationMask (*)(id, SEL))OriginalRootOrientations)(receiver, selector);
    return YTKACEHoldingLandscape() ? YTKACEHeldMask(mask, NSStringFromClass([receiver class])) : mask;
}

// Whoever asks the scene to turn upright while the hold is on (YouTube leaving
// fullscreen because the phone is upright): not now.
static void YTKACESceneGeometryRequest(id receiver, SEL selector, id preferences, void (^errorHandler)(NSError *)) {
    if (YTKACEHoldingLandscape() && [preferences respondsToSelector:@selector(interfaceOrientations)]) {
        UIInterfaceOrientationMask mask = ((UIInterfaceOrientationMask (*)(id, SEL))objc_msgSend)(preferences, @selector(interfaceOrientations));
        if (YTKACEHoldDropsPortrait(@"scene", mask)) return;
    }
    ((void (*)(id, SEL, id, id))OriginalSceneGeometryRequest)(receiver, selector, preferences, errorHandler);
}

static UIInterfaceOrientationMask YTKACEWatchSupportedOrientations(id receiver, SEL selector) {
    UIInterfaceOrientationMask mask =
        ((UIInterfaceOrientationMask (*)(id, SEL))OriginalWatchSupportedOrientations)(receiver, selector);
    if (YTKACEHoldingLandscape()) return YTKACEHeldMask(mask, @"watch");
    // The watch layer also handles fullscreen without presenting a separate controller.
    if ((mask == UIInterfaceOrientationMaskLandscape || YTKACEWatchIsFullscreen(receiver)) &&
        !YTKACEWatchHasLensOverlay(receiver)) {
        return YTKACEConstrainFullscreenLandscape(mask);
    }
    return mask;
}

static void YTKACELegacyUpdateOrientations(id receiver, SEL selector, UIInterfaceOrientation orientation) {
    if (UIInterfaceOrientationIsLandscape(orientation)) {
        UIInterfaceOrientation preferred = YTKACEPreferredFullscreenOrientation();
        if (preferred != UIInterfaceOrientationUnknown) orientation = preferred;
    }
    ((void (*)(id, SEL, UIInterfaceOrientation))OriginalLegacyUpdateOrientations)(receiver, selector, orientation);
}

static void YTKACERequestFullscreenGeometry(id receiver, SEL selector, UIInterfaceOrientationMask mask,
                                           void (^errorHandler)(NSError *)) {
    if (YTKACEHoldDropsPortrait(@"watch", mask)) return;
    ((void (*)(id, SEL, UIInterfaceOrientationMask, void (^)(NSError *)))OriginalRequestFullscreenGeometry)(
        receiver, selector, YTKACEConstrainFullscreenLandscape(mask), errorHandler);
}

static void YTKACECompleteFullscreenPresentation(UIViewController *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalCompleteFullscreenPresentation)(receiver, selector);
    UIInterfaceOrientation preferred = YTKACEPreferredFullscreenOrientation();
    if (preferred == UIInterfaceOrientationUnknown || !YTKACEWatchIsFullscreen(receiver) ||
        YTKACEWatchHasLensOverlay(receiver)) return;

    if (@available(iOS 16.0, *)) {
        // YouTube can skip its geometry request when the scene is already in landscape.
        // Only the side: a vertical video in portrait fullscreen stays portrait.
        UIWindowScene *scene = receiver.viewIfLoaded.window.windowScene;
        if (scene == nil || scene.interfaceOrientation == preferred ||
            !UIInterfaceOrientationIsLandscape(scene.interfaceOrientation)) return;
        YTKACEDebugLog(@"fullscreen", @"turning to side %ld from %ld", (long)preferred,
                       (long)scene.interfaceOrientation);

        [receiver setNeedsUpdateOfSupportedInterfaceOrientations];
        UIWindowSceneGeometryPreferencesIOS *geometry = [[UIWindowSceneGeometryPreferencesIOS alloc]
            initWithInterfaceOrientations:YTKACEFullscreenMask(preferred)];
        [scene requestGeometryUpdateWithPreferences:geometry errorHandler:^(NSError *error) {
            YTKACEDebugLog(@"fullscreen", @"preferred landscape request failed: %@", error.localizedDescription);
        }];
    }
}

static id YTKACEFullscreenGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static double YTKACEFullscreenDouble(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSString *YTKACEFullscreenVideoID(id player) {
    id value = YTKACEFullscreenGet(player, @"currentVideoID");
    return [value isKindOfClass:NSString.class] ? value : nil;
}

// Only the watch page player, not feed previews or Shorts.
static id YTKACEMainOverlay(id player) {
    id overlay = YTKACEFullscreenGet(player, @"activeVideoPlayerOverlay");
    Class main = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    return main != Nil && [overlay isKindOfClass:main] ? overlay : nil;
}

static BOOL YTKACEPlayerIsFullscreen(id overlay) {
    SEL selector = NSSelectorFromString(@"isFullscreen");
    return [overlay respondsToSelector:selector] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(overlay, selector);
}

// The miniplayer and a backgrounded app shouldn't jump into fullscreen.
static BOOL YTKACEPlayerOnScreen(id player) {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return NO;
    UIView *view = [player isKindOfClass:UIViewController.class] ? ((UIViewController *)player).view : nil;
    UIWindow *window = view.window;
    if (window == nil || view.hidden || CGRectIsEmpty(window.bounds)) return NO;
    CGRect frame = [view convertRect:view.bounds toView:window];
    return CGRectGetWidth(frame) >= CGRectGetWidth(window.bounds) * 0.5;
}

// The overlay has the toggle on new versions, the player on older ones.
static void YTKACEToggleFullscreen(id player, NSString *stage) {
    SEL toggle = NSSelectorFromString(@"didPressToggleFullscreen");
    id overlay = YTKACEMainOverlay(player);
    id target = [overlay respondsToSelector:toggle] ? overlay
        : [player respondsToSelector:toggle] ? player : nil;
    if (target == nil) {
        YTKACEDebugLog(@"fullscreen", @"%@ toggle unavailable", stage);
        return;
    }
    ((void (*)(id, SEL))objc_msgSend)(target, toggle);
    YTKACEDebugLog(@"fullscreen", @"%@ toggled on %@", stage, NSStringFromClass([target class]));
}

static BOOL YTKACEDuoWindowIsClosed(CGSize size) {
    return MAX(size.width, size.height) < YTKACEDuoClosedMaxSide;
}

// iPhone Duo closed: the app runs on the small outer screen. The option keeps
// videos upright on it.
static BOOL YTKACEDuoClosed(id player) {
    if (!DUOIsDuo() || !YTKACEFeatureEnabled(@"YTKACE.Preference.Player.AutoFullscreenDuoOpenOnly")) return NO;
    UIWindow *window = [player isKindOfClass:UIView.class] ? ((UIView *)player).window : nil;
    if (window == nil && [player respondsToSelector:@selector(view)]) window = ((UIViewController *)player).view.window;
    if (window == nil) return NO;
    const CGSize size = window.bounds.size;
    return YTKACEDuoWindowIsClosed(size);
}

void YTKACEFullscreenVideoActivated(id player) {
    if (!YTKACEFeatureEnabled(YTKACEAutoFullscreenKey) || YTKACEMainOverlay(player) == nil) return;
    NSString *videoID = YTKACEFullscreenVideoID(player);
    if (videoID.length == 0 || [videoID isEqualToString:YTKACEFullscreenEnteredVideo]) return;
    YTKACEFullscreenEnteredVideo = [videoID copy];
    __weak id weakPlayer = player;
    // wait for the watch page to finish opening
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(YTKACEFullscreenSettleDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id strong = weakPlayer;
        id overlay = YTKACEMainOverlay(strong);
        if (overlay == nil || ![YTKACEFullscreenVideoID(strong) isEqualToString:videoID]) return;
        if (YTKACEPlayerIsFullscreen(overlay)) return;
        if (!YTKACEPlayerOnScreen(strong)) {
            YTKACEDebugLog(@"fullscreen", @"auto skipped video=%@ not on screen", videoID);
            return;
        }
        if (YTKACEDuoClosed(strong)) {
            YTKACEDebugLog(@"fullscreen", @"auto skipped video=%@ Duo closed", videoID);
            return;
        }
        YTKACEToggleFullscreen(strong, @"auto");
    });
}

// Unfolding the Duo resizes the window from the outer screen to the inner one without
// starting a video, so the check at activation never runs again. The player either
// drops out of fullscreen or is left minimized; put it back into fullscreen.
void YTKACEDuoStatusBarWillTransition(UIViewController *watch, CGSize size,
                                      id<UIViewControllerTransitionCoordinator> coordinator);

static void YTKACEWatchTransitionToSize(UIViewController *receiver, SEL selector, CGSize size,
                                        id<UIViewControllerTransitionCoordinator> coordinator) {
    // DuoStatusBar.mm hides the status bar along with a fold (a method is hooked once).
    YTKACEDuoStatusBarWillTransition(receiver, size, coordinator);
    UIWindow *window = receiver.viewIfLoaded.window;
    YTKACEDebugLog(@"fullscreen", @"watch size %.0fx%.0f -> %.0fx%.0f state=%ld",
                   window.bounds.size.width, window.bounds.size.height, size.width, size.height,
                   (long)UIApplication.sharedApplication.applicationState);
    if (!YTKACEDuoWindowIsClosed(size)) YTKACEReleaseLandscape(@"opened");
    const BOOL unfolding = DUOIsDuo() && YTKACEFeatureEnabled(@"YTKACE.Preference.Player.FullscreenOnUnfold") &&
        window != nil && YTKACEDuoWindowIsClosed(window.bounds.size) && !YTKACEDuoWindowIsClosed(size);
    id player = unfolding ? YTKACESponsorActiveController() : nil;
    id overlay = YTKACEMainOverlay(player);
    // Only a video the viewer was watching: fullscreen, or open on the watch page (not the miniplayer).
    const BOOL wasFullscreen = overlay != nil && YTKACEPlayerIsFullscreen(overlay);
    const BOOL wasWatching = overlay != nil && (wasFullscreen || YTKACEPlayerOnScreen(player));

    ((void (*)(id, SEL, CGSize, id))OriginalWatchTransitionToSize)(receiver, selector, size, coordinator);
    if (!wasWatching) return;

    NSString *videoID = YTKACEFullscreenVideoID(player);
    __weak id weakPlayer = player;
    // wait for the resize to settle, since YouTube rebuilds the player for the new size
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(YTKACEFullscreenSettleDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id strong = weakPlayer;
        id current = YTKACEMainOverlay(strong);
        if (current == nil || ![YTKACEFullscreenVideoID(strong) isEqualToString:videoID]) return;
        if (YTKACEPlayerIsFullscreen(current)) return;
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        YTKACEToggleFullscreen(strong, @"unfold");
    });
}

// Notification Center or Control Center pulled down over a fullscreen video on the
// closed Duo screen: YouTube dropped out of fullscreen while the app was inactive.
// Remember the video when the app goes inactive and put it back when it returns.
static NSString *YTKACEInactiveFullscreenVideo;
static __weak id YTKACEInactiveFullscreenPlayer;

static void YTKACEFullscreenWillResignActive(void) {
    YTKACEInactiveFullscreenVideo = nil;
    YTKACEHoldActiveSince = 0;
    if (!DUOIsDuo()) return;
    id player = YTKACESponsorActiveController();
    id overlay = YTKACEMainOverlay(player);
    if (overlay == nil || !YTKACEPlayerIsFullscreen(overlay)) return;
    UIWindow *window = [player isKindOfClass:UIViewController.class] ? ((UIViewController *)player).viewIfLoaded.window : nil;
    if (window != nil && !YTKACEDuoWindowIsClosed(window.bounds.size)) return;
    YTKACEInactiveFullscreenVideo = [YTKACEFullscreenVideoID(player) copy];
    YTKACEInactiveFullscreenPlayer = player;
    if (window != nil && window.bounds.size.width > window.bounds.size.height) {
        if (!YTKACEHoldLandscape) {
            YTKACEHoldLandscape = YES;
            YTKACEHoldSawLandscape = UIDeviceOrientationIsLandscape(UIDevice.currentDevice.orientation);
        }
        // The system keeps its own copy of what the app supports and turned the screen
        // upright from that copy on return, without asking again: hand it the held one
        // now. It stays until YouTube next updates it (leaving fullscreen does).
        if (@available(iOS 16.0, *)) {
            [window.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
            YTKACEDebugLog(@"fullscreen", @"hold: told the system landscape only");
        }
    }
    YTKACEDebugLog(@"fullscreen", @"inactive while fullscreen video=%@", YTKACEInactiveFullscreenVideo);
}

static void YTKACEFullscreenDidBecomeActive(void) {
    YTKACEHoldActiveSince = CACurrentMediaTime();
    NSString *videoID = YTKACEInactiveFullscreenVideo;
    YTKACEInactiveFullscreenVideo = nil;
    if (videoID.length == 0) return;
    __weak id weakPlayer = YTKACEInactiveFullscreenPlayer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id strong = weakPlayer;
        id overlay = YTKACEMainOverlay(strong);
        if (overlay == nil || ![YTKACEFullscreenVideoID(strong) isEqualToString:videoID]) return;
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        if (YTKACEPlayerIsFullscreen(overlay)) {
            YTKACEDebugLog(@"fullscreen", @"active again, still fullscreen");
            return;
        }
        // Left fullscreen anyway. Putting it back from an upright screen turned the
        // screen sideways under a phone held upright, so only while still sideways.
        UIWindow *window = [strong isKindOfClass:UIViewController.class] ? ((UIViewController *)strong).viewIfLoaded.window : nil;
        BOOL sideways = window != nil && window.bounds.size.width > window.bounds.size.height;
        YTKACEDebugLog(@"fullscreen", @"active again, fullscreen lost sideways=%d", sideways);
        if (window == nil || !sideways || !YTKACEDuoWindowIsClosed(window.bounds.size)) return;
        YTKACEToggleFullscreen(strong, @"restore");
    });
}

static BOOL YTKACELoopOn(void) {
    return YTKACEFeatureEnabled(YTKACELoopKey) &&
        [NSUserDefaults.standardUserDefaults boolForKey:@"defaultLoop_enabled"];
}

@interface YTKACEFullscreenObserver : NSObject
@end

@implementation YTKACEFullscreenObserver

- (void)timeChanged:(NSNotification *)notification {
    if (!YTKACEFeatureEnabled(YTKACEExitFullscreenKey)) return;
    id player = notification.object;
    id overlay = YTKACEMainOverlay(player);
    if (overlay == nil) return;
    const double time = [notification.userInfo[@"time"] doubleValue];
    const double total = YTKACEFullscreenDouble(player, @"currentVideoTotalMediaTime");
    if (total <= 1.0 || time < total - 0.35) return;
    NSString *videoID = YTKACEFullscreenVideoID(player);
    if (videoID.length == 0 || [videoID isEqualToString:YTKACEFullscreenExitedVideo]) return;
    YTKACEFullscreenExitedVideo = [videoID copy];
    if (!YTKACEPlayerIsFullscreen(overlay) || YTKACELoopOn() || YTKACEQueueVideoIsLive(videoID, player)) return;
    YTKACEToggleFullscreen(player, @"end");
}

@end

void YTKACEInstallFullscreenHooks(void) {
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
        NSString *watchLayer = @"YTWatchLayerViewController";
        YTKACEInstallInstanceHook(@"YTWatchViewController", @"allowedFullScreenOrientations",
                                  (IMP)YTKACEAllowedFullscreenOrientations, &OriginalAllowedFullscreenOrientations);
        YTKACEInstallInstanceHook(watchLayer, @"supportedInterfaceOrientations",
                                  (IMP)YTKACEWatchSupportedOrientations, &OriginalWatchSupportedOrientations);
        YTKACEInstallInstanceHook(watchLayer, @"updateSupportedInterfaceOrientations:",
                                  (IMP)YTKACELegacyUpdateOrientations, &OriginalLegacyUpdateOrientations);
        YTKACEInstallInstanceHook(watchLayer, @"requestGeometryUpdateWithInterfaceOrientationMask:errorHandler:",
                                  (IMP)YTKACERequestFullscreenGeometry, &OriginalRequestFullscreenGeometry);
        YTKACEInstallInstanceHook(watchLayer, @"didCompleteFullscreenPresentAnimation",
                                  (IMP)YTKACECompleteFullscreenPresentation, &OriginalCompleteFullscreenPresentation);
        if (DUOIsDuo()) {
            YTKACEInstallInstanceHook(watchLayer, @"viewWillTransitionToSize:withTransitionCoordinator:",
                                      (IMP)YTKACEWatchTransitionToSize, &OriginalWatchTransitionToSize);
        }
    }

    if (DUOIsDuo()) {
        YTKACEInstallInstanceHook(@"UIApplication", @"supportedInterfaceOrientationsForWindow:",
                                  (IMP)YTKACEAppOrientationsForWindow, &OriginalAppOrientationsForWindow);
        YTKACEInstallInstanceHook(@"YTAppViewControllerImpl", @"supportedInterfaceOrientations",
                                  (IMP)YTKACERootOrientations, &OriginalRootOrientations);
        YTKACEInstallInstanceHook(@"UIWindowScene", @"requestGeometryUpdateWithPreferences:errorHandler:",
                                  (IMP)YTKACESceneGeometryRequest, &OriginalSceneGeometryRequest);
        // The app delegate, if it answers too (only once it exists).
        void (^hookDelegate)(void) = ^{
            id delegate = UIApplication.sharedApplication.delegate;
            SEL sel = @selector(application:supportedInterfaceOrientationsForWindow:);
            if (delegate != nil && [delegate respondsToSelector:sel]) {
                YTKACEInstallInstanceHook(NSStringFromClass([delegate class]), NSStringFromSelector(sel),
                                          (IMP)YTKACEDelegateOrientationsForWindow, &OriginalDelegateOrientationsForWindow);
            }
        };
        hookDelegate();
        dispatch_async(dispatch_get_main_queue(), hookDelegate);
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) { YTKACEFullscreenWillResignActive(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) { YTKACEFullscreenDidBecomeActive(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIDeviceOrientationDidChangeNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) { YTKACEHoldDeviceTurned(); }];
    }

    static YTKACEFullscreenObserver *observer;
    observer = [YTKACEFullscreenObserver new];
    [NSNotificationCenter.defaultCenter addObserver:observer
                                           selector:@selector(timeChanged:)
                                               name:@"YTKACEPlaybackTimeDidChange"
                                             object:nil];
}
