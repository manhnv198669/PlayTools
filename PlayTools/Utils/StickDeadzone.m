//
//  StickDeadzone.m
//  PlayTools
//
//  Per-app thumbstick deadzone compensation for games that read the controller natively.
//
//  Some games ignore stick input below a large internal threshold (e.g. ~0.4), so the
//  first half of the stick travel does nothing. When enabled, this remaps the radial
//  magnitude the game sees from [noiseFloor, 1] to [compensation, 1], keeping direction,
//  so a light push already crosses the game's threshold.
//
//  Enabled only for games listed in BuiltInCompensation() below, or when this file exists
//  and has a positive `stickDeadzoneCompensation` (the file also overrides built-in values):
//    ~/Library/Containers/io.playcover.PlayCover/PlayTools-Overrides/<bundleID>.plist
//  Optional keys: `stickNoiseFloor` (default 0.02), `stickDeadzoneLogging` (default NO).
//
//  Covers the three ways a game can read a thumbstick:
//    - -[GCControllerAxisInput value]                     (polling / inside gamepad handlers)
//    - -[GCControllerDirectionPad setValueChangedHandler:] (handler receives x, y floats)
//    - -[GCControllerAxisInput setValueChangedHandler:]    (handler receives one axis value)
//

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#include <math.h>

static float gCompensation = 0;
static float gNoiseFloor = 0.02f;
static BOOL gLogging = NO;
static NSInteger gLogBudget = 200;

// Original implementations, keyed by the class we replaced the method on.
static NSMutableDictionary<NSString *, NSValue *> *gOriginals;
static NSMutableSet<NSString *> *gHooked;

typedef float (*ValueIMP)(id, SEL);
typedef void (*SetHandlerIMP)(id, SEL, id);

static NSString *Key(Class cls, SEL sel) {
    return [NSString stringWithFormat:@"%s|%s", class_getName(cls), sel_getName(sel)];
}

// Walk up the class chain to find the original IMP we saved for `sel`.
static IMP OriginalIMP(id obj, SEL sel) {
    @synchronized (gOriginals) {
        for (Class cls = object_getClass(obj); cls != Nil; cls = class_getSuperclass(cls)) {
            NSValue *value = gOriginals[Key(cls, sel)];
            if (value) {
                return (IMP)value.pointerValue;
            }
        }
    }
    return NULL;
}

static BOOL IsThumbstick(GCControllerElement *element) {
    if (![element isKindOfClass:[GCControllerDirectionPad class]]) {
        return NO;
    }
    for (NSString *alias in element.aliases) {
        if ([alias rangeOfString:@"Thumbstick" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

// Scale factor applied to both axes so the magnitude maps [floor, 1] -> [compensation, 1].
static float ScaleFor(float x, float y) {
    float magnitude = hypotf(x, y);
    if (magnitude <= gNoiseFloor) {
        return 1;
    }
    float mapped = gCompensation + (1 - gCompensation) * (magnitude - gNoiseFloor) / (1 - gNoiseFloor);
    return mapped / magnitude;
}

static void LogRemap(NSString *source, float x, float y, float scale) {
    if (!gLogging || gLogBudget <= 0 || scale == 1) {
        return;
    }
    gLogBudget--;
    NSLog(@"[PlayTools][StickDeadzone] %@ in=(%+.3f,%+.3f)|%.3f| out=(%+.3f,%+.3f)|%.3f|",
          source, x, y, hypotf(x, y), x * scale, y * scale, hypotf(x, y) * scale);
}

static float RawAxisValue(GCControllerAxisInput *axis) {
    ValueIMP original = (ValueIMP)OriginalIMP(axis, @selector(value));
    return original ? original(axis, @selector(value)) : 0;
}

#pragma mark - Hooks

static float Hooked_AxisValue(GCControllerAxisInput *self, SEL _cmd) {
    ValueIMP original = (ValueIMP)OriginalIMP(self, _cmd);
    float raw = original ? original(self, _cmd) : 0;
    GCControllerElement *parent = self.collection;
    if (!IsThumbstick(parent)) {
        return raw;
    }
    GCControllerDirectionPad *pad = (GCControllerDirectionPad *)parent;
    float x = RawAxisValue(pad.xAxis), y = RawAxisValue(pad.yAxis);
    float scale = ScaleFor(x, y);
    LogRemap(@"axis.value", x, y, scale);
    return raw * scale;
}

static void Hooked_PadSetHandler(GCControllerDirectionPad *self, SEL _cmd,
                                 GCControllerDirectionPadValueChangedHandler handler) {
    SetHandlerIMP original = (SetHandlerIMP)OriginalIMP(self, _cmd);
    if (!original) {
        return;
    }
    if (handler == nil || !IsThumbstick(self)) {
        original(self, _cmd, handler);
        return;
    }
    GCControllerDirectionPadValueChangedHandler wrapped =
        ^(GCControllerDirectionPad *pad, float xValue, float yValue) {
            float scale = ScaleFor(xValue, yValue);
            LogRemap(@"pad.handler", xValue, yValue, scale);
            handler(pad, xValue * scale, yValue * scale);
        };
    original(self, _cmd, wrapped);
}

static void Hooked_AxisSetHandler(GCControllerAxisInput *self, SEL _cmd,
                                  GCControllerAxisValueChangedHandler handler) {
    SetHandlerIMP original = (SetHandlerIMP)OriginalIMP(self, _cmd);
    if (!original) {
        return;
    }
    if (handler == nil) {
        original(self, _cmd, handler);
        return;
    }
    GCControllerAxisValueChangedHandler wrapped = ^(GCControllerAxisInput *axis, float value) {
        GCControllerElement *parent = axis.collection;
        if (!IsThumbstick(parent)) {
            handler(axis, value);
            return;
        }
        GCControllerDirectionPad *pad = (GCControllerDirectionPad *)parent;
        float x = RawAxisValue(pad.xAxis), y = RawAxisValue(pad.yAxis);
        float scale = ScaleFor(x, y);
        LogRemap(@"axis.handler", x, y, scale);
        handler(axis, value * scale);
    };
    original(self, _cmd, wrapped);
}

#pragma mark - Installation

static void Hook(Class cls, SEL sel, IMP replacement) {
    if (cls == Nil) {
        return;
    }
    NSString *key = Key(cls, sel);
    @synchronized (gOriginals) {
        if ([gHooked containsObject:key]) {
            return;
        }
        Method method = class_getInstanceMethod(cls, sel);
        if (method == NULL) {
            return;
        }
        // Resolve the IMP this class currently uses (possibly inherited), then install ours
        // on this exact class so subclasses that override the method are covered too.
        IMP current = method_getImplementation(method);
        if (current == replacement) {
            [gHooked addObject:key];
            return;
        }
        gOriginals[key] = [NSValue valueWithPointer:(const void *)current];
        class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(method));
        [gHooked addObject:key];
    }
}

static void HookAxisClass(Class cls) {
    Hook(cls, @selector(value), (IMP)Hooked_AxisValue);
    Hook(cls, @selector(setValueChangedHandler:), (IMP)Hooked_AxisSetHandler);
}

static void HookPadClass(Class cls) {
    Hook(cls, @selector(setValueChangedHandler:), (IMP)Hooked_PadSetHandler);
}

// Concrete controller objects may be private subclasses that override the public methods,
// so hook the runtime classes of the actual thumbstick objects as well.
static void HookController(GCController *controller) {
    GCExtendedGamepad *pad = controller.extendedGamepad;
    if (pad == nil) {
        return;
    }
    for (GCControllerDirectionPad *stick in @[pad.leftThumbstick, pad.rightThumbstick]) {
        HookPadClass(object_getClass(stick));
        HookAxisClass(object_getClass(stick.xAxis));
        HookAxisClass(object_getClass(stick.yAxis));
    }
}

// Games known to ignore stick input below a large internal threshold.
static NSNumber *BuiltInCompensation(NSString *bundleID) {
    NSDictionary<NSString *, NSNumber *> *games = @{
        // Where Winds Meet: ignores roughly the first 0.35-0.5 of stick travel.
        @"com.netease.yysls": @0.4,
    };
    return games[bundleID];
}

static BOOL LoadSettings(void) {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    if (bundleID.length == 0) {
        return NO;
    }
    NSString *path = [NSString stringWithFormat:
        @"/Users/%@/Library/Containers/io.playcover.PlayCover/PlayTools-Overrides/%@.plist",
        NSUserName(), bundleID];
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:path];
    NSNumber *compensation = settings[@"stickDeadzoneCompensation"] ?: BuiltInCompensation(bundleID);
    if (![compensation isKindOfClass:[NSNumber class]] || compensation.floatValue <= 0) {
        return NO;
    }
    gCompensation = fminf(compensation.floatValue, 0.95f);
    NSNumber *floor = settings[@"stickNoiseFloor"];
    if ([floor isKindOfClass:[NSNumber class]]) {
        gNoiseFloor = fmaxf(0, fminf(floor.floatValue, 0.5f));
    }
    gLogging = [settings[@"stickDeadzoneLogging"] boolValue];
    return YES;
}

__attribute__((visibility("hidden")))
@interface StickDeadzoneLoader : NSObject
@end

@implementation StickDeadzoneLoader
+ (void)load {
    if (!LoadSettings()) {
        return;
    }
    gOriginals = [NSMutableDictionary dictionary];
    gHooked = [NSMutableSet set];

    // Only hook the concrete runtime classes of real thumbstick objects (not the public base
    // classes too): hooking both a class and a subclass that calls super would recurse.
    // Our observer is registered here, before the game's, so hooks are in place before the
    // game gets the controller and installs its handlers.
    for (GCController *controller in GCController.controllers) {
        HookController(controller);
    }
    [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidConnectNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
        if ([note.object isKindOfClass:[GCController class]]) {
            HookController(note.object);
        }
    }];
    NSLog(@"[PlayTools][StickDeadzone] enabled: compensation=%.3f noiseFloor=%.3f logging=%d",
          gCompensation, gNoiseFloor, gLogging);
}
@end
