// One DualSense, read through GameController on the main queue. No Apple objects
// on Wine threads. A slow device write cannot hold up a game input read.
#import <AppKit/AppKit.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <QuartzCore/QuartzCore.h>
#include <os/lock.h>
#include "dualsense.h"

typedef struct wm_dualsense Sample;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static Sample latest, request;
static double written;
static bool stopped;

// GameInput bit order, matching gameinput.rs. Create and touchpad click both
// mean View. The OS keeps the PS button. Up on the thumbsticks is positive.
static Sample read_pad(GCDualSenseGamepad *p)
{
    GCControllerButtonInput *buttons[] = {
        p.buttonMenu, p.buttonOptions, p.buttonA, p.buttonB, p.buttonX, p.buttonY,
        p.dpad.up, p.dpad.down, p.dpad.left, p.dpad.right,
        p.leftShoulder, p.rightShoulder, p.leftThumbstickButton, p.rightThumbstickButton
    };
    Sample s = {
        .sticks = {p.leftThumbstick.xAxis.value, p.leftThumbstick.yAxis.value,
                   p.rightThumbstick.xAxis.value, p.rightThumbstick.yAxis.value},
        .triggers = {p.leftTrigger.value, p.rightTrigger.value}
    };
    for (unsigned i = 0; i < sizeof(buttons) / sizeof(buttons[0]); i++)
        if (buttons[i].isPressed) s.buttons |= 1ULL << i;
    if (p.touchpadButton.isPressed) s.buttons |= 2;
    return s;
}

// The lock covers just copies. Drop a late request from an old pad. Expire
// feedback if the game stops refreshing it, including during a load.
static Sample exchange(Sample input, double now, bool focused)
{
    os_unfair_lock_lock(&lock);
    if (input.connection != latest.connection || !focused || now - written > 0.35)
        request = (Sample){0};
    latest = input;
    Sample out = request;
    os_unfair_lock_unlock(&lock);
    return out;
}

static void submit(Sample *a, double now)
{
    os_unfair_lock_lock(&lock);
    if (a->op == 0) *a = latest;
    else if (a->op == 1 && a->connection && a->connection == latest.connection) {
        request = *a;
        written = now;
    }
    os_unfair_lock_unlock(&lock);
}

// Everything below runs on the main queue. A handle engine can be absent,
// even when the pad has adaptive triggers. Keep input and L2/R2 independent.
static GCController *controller;
static uint64_t generation;
static CHHapticEngine *engine;
static id<CHHapticPatternPlayer> player;
static double retry;
static uint64_t last_low, last_high;
static dispatch_source_t timer;
static float left_effect, right_effect;
static GCColor *old_color;
static bool colored;

// An optional cardinal swipe pulses the corresponding D-pad direction.
// GameController reports (0,0) when no finger is on the surface. Ignore slow
// movement, a held click and two-finger contact. Require lift before rearming.
struct swipe {
    double began, until;
    float x, y;
    uint64_t bit;
    bool tracking, blocked;
};
static struct swipe gesture;
static bool swipes;

static uint64_t swipe(struct swipe *g, float x, float y, bool cancel, double now)
{
    if (cancel) {
        *g = (struct swipe){.blocked = true};
    } else if (x == 0 && y == 0) {
        g->tracking = g->blocked = false;
    } else if (!g->blocked) {
        if (!g->tracking) {
            g->x = x;
            g->y = y;
            g->began = now;
            g->tracking = true;
        }
        float dx = x - g->x, dy = y - g->y;
        if (now - g->began > 0.4) g->blocked = true;
        else if (fmaxf(fabsf(dx), fabsf(dy)) > 0.55f) {
            if (fabsf(dx) > fabsf(dy)) g->bit = dx > 0 ? 512 : 256;
            else g->bit = dy > 0 ? 64 : 128;
            g->blocked = true;
            g->until = now + 0.08;
        }
    }
    return now < g->until ? g->bit : 0;
}

static void stop_handles(void)
{
    [player stopAtTime:CHHapticTimeImmediate error:nil];
    player = nil;
    [engine stopWithCompletionHandler:nil];
    engine = nil;
    last_low = last_high = 0;
}

static void handles_failed(NSError *error)
{
    fprintf(stderr, "winmac_metal: DualSense grip feedback unavailable (%s)\n",
            error.localizedDescription.UTF8String ?: "no player");
    stop_handles();
    retry = CACurrentMediaTime() + 5;
}

static void start_handles(GCDeviceHaptics *h)
{
    if (!h || !h.supportedLocalities.count || CACurrentMediaTime() < retry) return;
    GCHapticsLocality where = [h.supportedLocalities containsObject:GCHapticsLocalityHandles]
        ? GCHapticsLocalityHandles : GCHapticsLocalityDefault;
    engine = [h createEngineWithLocality:where];
    if (!engine) { handles_failed(nil); return; }
    __weak CHHapticEngine *owner = engine;
    void (^lost)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (owner && engine == owner) stop_handles();
        });
    };
    engine.resetHandler = lost;
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) { lost(); };
    [engine startWithCompletionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!owner || engine != owner) return;
            if (error) { handles_failed(error); return; }
            CHHapticEventParameter *intensity = [[CHHapticEventParameter alloc]
                initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1];
            CHHapticEventParameter *sharpness = [[CHHapticEventParameter alloc]
                initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0];
            CHHapticEvent *event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                parameters:@[intensity, sharpness] relativeTime:0 duration:GCHapticDurationInfinite];
            NSError *err = nil;
            CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&err];
            if (pattern) player = [engine createPlayerWithPattern:pattern error:&err];
            if (!player) handles_failed(err);
        });
    }];
}

// Map the Xbox motors to a single continuous effect. Low is a soft thud, high
// a sharper buzz. Update a running player rather than restarting on each call.
static void handles(uint64_t low, uint64_t high)
{
    if (low == last_low && high == last_high) return;
    if (!engine) start_handles(controller.haptics);
    if (!player) return;
    NSError *error = nil;
    if (!low && !high) {
        [player stopAtTime:CHHapticTimeImmediate error:&error];
    } else {
        CHHapticDynamicParameter *volume = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
            value:fminf(1, hypotf(low, high) / 65535.f) relativeTime:0];
        CHHapticDynamicParameter *tone = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl
            value:(float)high / (low + high) relativeTime:0];
        [player sendParameters:@[volume, tone] atTime:CHHapticTimeImmediate error:&error];
        if (!error && !last_low && !last_high)
            [player startAtTime:CHHapticTimeImmediate error:&error];
    }
    if (error) { handles_failed(error); return; }
    last_low = low;
    last_high = high;
}

static void trigger(GCDualSenseAdaptiveTrigger *button, uint64_t level, float *last)
{
    // The game supplies an amplitude per trigger, not the position of a stop.
    float amount = fminf(1, level / 65535.f);
    if (amount == *last) return;
    if (amount == 0) [button setModeOff];
    else [button setModeVibrationWithStartPosition:0.05f amplitude:amount frequency:0.35f];
    *last = amount;
}

static void release_pad(void)
{
    GCDualSenseGamepad *p = (id)controller.extendedGamepad;
    trigger(p.leftTrigger, 0, &left_effect);
    trigger(p.rightTrigger, 0, &right_effect);
    stop_handles();
    if (colored && old_color) controller.light.color = old_color;
    colored = false;
    old_color = nil;
    retry = 0;
    gesture = (struct swipe){0};
}

static void light(void)
{
    if (colored || !controller.light) return;
    const char *hex = getenv("WINMAC_DUALSENSE_LIGHT");
    if (!hex || strlen(hex) != 6 || strspn(hex, "0123456789abcdefABCDEF") != 6) return;
    unsigned rgb = (unsigned)strtoul(hex, NULL, 16);
    old_color = controller.light.color;
    controller.light.color = [[GCColor alloc] initWithRed:(rgb >> 16) / 255.f
        green:((rgb >> 8) & 255) / 255.f blue:(rgb & 255) / 255.f];
    colored = true;
}

static void select_pad(void)
{
    NSArray<GCController *> *pads = GCController.controllers;
    if (controller && [pads containsObject:controller]) return;
    if (controller) {
        release_pad();
        controller = nil;
        fprintf(stderr, "winmac_metal: DualSense disconnected\n");
    }
    for (GCController *c in pads) {
        if (![c.extendedGamepad isKindOfClass:GCDualSenseGamepad.class]) continue;
        controller = c;
        generation++;
        fprintf(stderr, "winmac_metal: native DualSense connected (haptics %s, light %s)\n",
                c.haptics.supportedLocalities.count ? "available" : "unavailable", c.light ? "yes" : "no");
        break;
    }
}

static void tick(void)
{
    static double scan;
    static uint64_t packet;
    static bool was_focused;
    double now = CACurrentMediaTime();
    if (now >= scan) { select_pad(); scan = now + 0.10; }
    bool focused = controller && (!NSApp || NSApp.isActive);
    if (!focused && was_focused) release_pad();
    was_focused = focused;
    GCDualSenseGamepad *p = (id)controller.extendedGamepad;
    Sample s = focused ? read_pad(p) : (Sample){0};
    if (focused && swipes) {
        GCControllerDirectionPad *one = p.touchpadPrimary, *two = p.touchpadSecondary;
        bool cancel = p.touchpadButton.isPressed || two.xAxis.value != 0 || two.yAxis.value != 0;
        s.buttons |= swipe(&gesture, one.xAxis.value, one.yAxis.value, cancel, now);
    }
    s.connection = controller ? generation : 0;
    s.packet = ++packet;
    Sample out = exchange(s, now, focused);
    if (!focused) return;
    light();
    handles(out.motors[0], out.motors[1]);
    trigger(p.leftTrigger, out.motors[2], &left_effect);
    trigger(p.rightTrigger, out.motors[3], &right_effect);
}

static void shutdown_pad(void)
{
    stopped = true;
    if (timer) { dispatch_source_cancel(timer); timer = nil; }
    release_pad();
    controller = nil;
    exchange((Sample){0}, 0, false);
}

uint32_t wm_dualsense_call(void *args)
{
    Sample *a = args;
    if (a->op == 2) {
        // The Wine suspension thread asks early, before TerminateProcess.
        if (NSThread.isMainThread) {
            shutdown_pad();
        } else {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_main_queue(), ^{
                shutdown_pad();
                dispatch_semaphore_signal(done);
            });
            // A closing window may already have stopped its run loop.
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC));
        }
        return 0;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (stopped) return;
            const char *env = getenv("WINMAC_DUALSENSE_SWIPES");
            swipes = env && !strcmp(env, "1");
            timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 120, NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { tick(); } });
            dispatch_resume(timer);
        });
    });
    submit(a, CACurrentMediaTime());
    return 0;
}
