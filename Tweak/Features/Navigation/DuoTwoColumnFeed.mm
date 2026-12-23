// Experimental (iPhone Duo): two columns in the feeds on the closed screen.
//
// The closed screen is short and narrow (466 x 678 pt, about 382 pt beside the
// vertical bar), so YouTube lays its feeds out one video per row and only a video or
// two fits on screen. With this on, a feed YouTube would lay out in one column on the
// closed screen gets two, the way the Shorts shelf already does.
//
// YouTube works out the column count from the width it has (its responsive grid
// helpers, numberOfColumnsFromContainerWidth:...). The classes that answer aren't named
// in YTKACE, so the app's classes that implement those selectors are found at launch
// and hooked only with the types expected (an NSInteger back; a CGFloat width first).
// Off, nothing is hooked.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "DuoKit.h"

NSString * const YTKACEDuoTwoColumnFeedKey = @"YTKACE.Preference.Experimental.DuoTwoColumnFeed";
// The suggestions under a video on the watch page are never changed: YouTube builds
// that list item by item (each row kept one video) and pages in more with another path,
// so a second column there can't work. The switch that tried it is gone, and a value
// left stored by an older build is removed at launch.
static NSString * const YTKACERetiredTwoColumnWatchKey = @"YTKACE.Preference.Experimental.DuoTwoColumnWatch";

BOOL YTKACEDuoWatchExpanded(void);

static NSMutableDictionary<NSString *, NSValue *> *YTKACEColumnOriginals;

static IMP YTKACEColumnOriginal(id receiver, SEL selector, BOOL classMethod) {
    Class cls = classMethod ? (Class)receiver : object_getClass(receiver);
    for (; cls != Nil; cls = class_getSuperclass(cls)) {
        NSString *name = NSStringFromClass(classMethod ? cls : cls);
        NSValue *value = YTKACEColumnOriginals[[NSString stringWithFormat:@"%@%@|%@", classMethod ? @"+" : @"-",
                                                name, NSStringFromSelector(selector)]];
        if (value != nil) return (IMP)value.pointerValue;
    }
    return NULL;
}

// The closed screen: a Duo window whose longest side is under 800 pt (the same test
// as FullscreenControls.mm).
// Asked from the scene's own size, not a key window: at launch there is no key window
// yet, the first layout came out one column, and the switch to two a moment later was
// animated (placeholders grew out of the top-left corner).
static BOOL YTKACEClosedScreen(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        CGSize size = ((UIWindowScene *)scene).coordinateSpace.bounds.size;
        if (size.width <= 0 || size.height <= 0) continue;
        return MAX(size.width, size.height) < 800.0;
    }
    return NO;
}

// One column becomes two for a width that fits two (a closed-screen feed, not the
// narrow pieces inside a cell).
static NSInteger YTKACEAdjustColumns(id receiver, NSInteger columns, CGFloat width, SEL selector) {
    if (columns != 1 || width < 300.0 || width > 520.0 || !YTKACEClosedScreen()) return columns;
    // The watch page open and given the bar's column (the full 466 pt): its
    // suggestions, left alone. Home, laid out again under the open watch page (when the
    // screen turned), still has the column taken off (382 pt).
    const BOOL watch = YTKACEDuoWatchExpanded() && width > 430.0;
    const BOOL on = !watch && YTKACEFeatureEnabled(YTKACEDuoTwoColumnFeedKey);
    static CFTimeInterval lastLog;
    if (YTKACEDebugLogsEnabled() && CACurrentMediaTime() - lastLog > 1.0) {
        lastLog = CACurrentMediaTime();
        YTKACEDebugLog(@"duo-grid", @"%@ %@ width=%.0f watch=%d: 1 -> %d", NSStringFromClass([receiver class]),
                       NSStringFromSelector(selector), width, watch, on ? 2 : 1);
    }
    return on ? 2 : columns;
}

static NSInteger YTKACEColumnsWidthObjObj(id self, SEL _cmd, CGFloat width, id a, id b) {
    IMP original = YTKACEColumnOriginal(self, _cmd, object_isClass(self));
    NSInteger columns = original != NULL ? ((NSInteger (*)(id, SEL, CGFloat, id, id))original)(self, _cmd, width, a, b) : 1;
    return YTKACEAdjustColumns(self, columns, width, _cmd);
}

static NSInteger YTKACEColumnsWidthHeightObj(id self, SEL _cmd, CGFloat width, CGFloat height, id config) {
    IMP original = YTKACEColumnOriginal(self, _cmd, object_isClass(self));
    NSInteger columns = original != NULL
        ? ((NSInteger (*)(id, SEL, CGFloat, CGFloat, id))original)(self, _cmd, width, height, config) : 1;
    return YTKACEAdjustColumns(self, columns, width, _cmd);
}

static void YTKACEHookColumnMethods(Class cls, BOOL classMethods, NSDictionary<NSString *, NSArray *> *wanted) {
    Class target = classMethods ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(target, &count);
    for (unsigned int i = 0; i < count; i++) {
        NSString *selector = NSStringFromSelector(method_getName(methods[i]));
        NSArray *entry = wanted[selector];
        if (entry == nil) continue;
        char returnType[16] = {0};
        method_getReturnType(methods[i], returnType, sizeof(returnType));
        NSMutableString *args = [NSMutableString string];
        unsigned int argCount = method_getNumberOfArguments(methods[i]);
        for (unsigned int a = 2; a < argCount; a++) {
            char type[16] = {0};
            method_getArgumentType(methods[i], a, type, sizeof(type));
            [args appendString:@(type)];
        }
        BOOL integerReturn = returnType[0] == 'q' || returnType[0] == 'Q' || returnType[0] == 'l';
        if (!integerReturn || ![args isEqualToString:entry[0]]) {
            YTKACEDebugLog(@"duo-grid", @"skip %@%@ %@ ret=%s args=%@", classMethods ? @"+" : @"-",
                           NSStringFromClass(cls), selector, returnType, args);
            continue;
        }
        IMP replacement = (IMP)[entry[1] pointerValue];
        IMP original = method_setImplementation(methods[i], replacement);
        YTKACEColumnOriginals[[NSString stringWithFormat:@"%@%@|%@", classMethods ? @"+" : @"-",
                               NSStringFromClass(cls), selector]] = [NSValue valueWithPointer:(const void *)original];
        YTKACEDebugLog(@"duo-grid", @"hooked %@%@ %@", classMethods ? @"+" : @"-", NSStringFromClass(cls), selector);
    }
    free(methods);
}

void YTKACEInstallDuoTwoColumnFeedHooks(void) {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACERetiredTwoColumnWatchKey];
    if (!DUOIsDuo() || !YTKACEFeatureEnabled(YTKACEDuoTwoColumnFeedKey)) return;
    YTKACEColumnOriginals = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSArray *> *wanted = @{
        @"numberOfColumnsFromContainerWidth:containerLayoutConfig:responsiveContainerMapping:":
            @[@"d@@", [NSValue valueWithPointer:(const void *)YTKACEColumnsWidthObjObj]],
        @"numberOfColumnsFromContainerWidth:height:layoutConfiguration:":
            @[@"dd@", [NSValue valueWithPointer:(const void *)YTKACEColumnsWidthHeightObj]],
    };
    for (NSString *name in YTKACEAppClassNames()) {
        Class cls = NSClassFromString(name);
        if (cls == Nil) continue;
        YTKACEHookColumnMethods(cls, NO, wanted);
        YTKACEHookColumnMethods(cls, YES, wanted);
    }
}
