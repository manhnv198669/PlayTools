//
//  ControllerLaunchGuard.m
//  PlayTools
//
//  Works around games that crash when a controller is already connected at launch.
//
//  Where Winds Meet iterates +[GCController controllers] during startup and calls into an
//  engine callback that is still NULL at that point (EXC_BAD_ACCESS, pc = 0). On iOS the list
//  is usually empty that early, because controllers are discovered asynchronously; on macOS
//  an already-paired controller is visible immediately. Connecting the controller later,
//  once the game reached its menu, works fine.
//
//  For the listed games, this hides controllers from +controllers / +current for a short
//  window after launch, then posts GCControllerDidConnectNotification for each of them, as if
//  they had just been plugged in.
//
//  Window length: built-in per game below, overridable with `controllerLaunchDelay` (seconds)
//  in ~/Library/Containers/io.playcover.PlayCover/PlayTools-Overrides/<bundleID>.plist
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>

static BOOL gHiding = NO;
static IMP gOriginalControllers = NULL;
static IMP gOriginalCurrent = NULL;

typedef id (*ClassGetterIMP)(id, SEL);

// Games that crash when a controller is already connected at launch, with the delay (seconds
// after didFinishLaunching) before controllers are revealed.
static NSNumber *BuiltInLaunchDelay(NSString *bundleID) {
    NSDictionary<NSString *, NSNumber *> *games = @{
        @"com.netease.yysls": @8,
    };
    return games[bundleID];
}

static NSArray<GCController *> *Hooked_Controllers(id self, SEL _cmd) {
    if (gHiding) {
        return @[];
    }
    return ((ClassGetterIMP)gOriginalControllers)(self, _cmd);
}

static GCController *Hooked_Current(id self, SEL _cmd) {
    if (gHiding) {
        return nil;
    }
    return ((ClassGetterIMP)gOriginalCurrent)(self, _cmd);
}

static void RevealControllers(void) {
    gHiding = NO;
    NSArray<GCController *> *controllers = GCController.controllers;
    NSLog(@"[PlayTools][ControllerLaunchGuard] revealing %lu controller(s)",
          (unsigned long)controllers.count);
    for (GCController *controller in controllers) {
        [[NSNotificationCenter defaultCenter] postNotificationName:GCControllerDidConnectNotification
                                                            object:controller];
    }
}

static NSTimeInterval LaunchDelay(NSString *bundleID) {
    NSString *path = [NSString stringWithFormat:
        @"/Users/%@/Library/Containers/io.playcover.PlayCover/PlayTools-Overrides/%@.plist",
        NSUserName(), bundleID];
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:path];
    NSNumber *delay = settings[@"controllerLaunchDelay"] ?: BuiltInLaunchDelay(bundleID);
    return [delay isKindOfClass:[NSNumber class]] ? delay.doubleValue : 0;
}

__attribute__((visibility("hidden")))
@interface ControllerLaunchGuard : NSObject
@end

@implementation ControllerLaunchGuard
+ (void)load {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    if (bundleID.length == 0) {
        return;
    }
    NSTimeInterval delay = LaunchDelay(bundleID);
    if (delay <= 0) {
        return;
    }

    Class meta = object_getClass([GCController class]);
    Method controllers = class_getInstanceMethod(meta, @selector(controllers));
    Method current = class_getInstanceMethod(meta, @selector(current));
    if (controllers == NULL) {
        return;
    }
    gHiding = YES;
    gOriginalControllers = method_setImplementation(controllers, (IMP)Hooked_Controllers);
    if (current != NULL) {
        gOriginalCurrent = method_setImplementation(current, (IMP)Hooked_Current);
    }

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            RevealControllers();
        });
    }];
    NSLog(@"[PlayTools][ControllerLaunchGuard] hiding controllers for %.1fs after launch", delay);
}
@end
