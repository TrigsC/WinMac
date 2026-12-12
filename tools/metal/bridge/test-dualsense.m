#include <assert.h>
#include "dualsense.m"

// A minimal test double for the GameController properties we use. nil
// siblings act like the optional buttons absent from a controller.
@interface WMTestPad : NSObject
@property bool isPressed;
@property float value, effect;
@property WMTestPad *buttonA, *buttonB, *buttonX, *buttonY, *buttonMenu, *buttonOptions;
@property WMTestPad *leftThumbstickButton, *rightThumbstickButton, *touchpadButton;
@property WMTestPad *leftShoulder, *rightShoulder, *leftTrigger, *rightTrigger;
@property WMTestPad *leftThumbstick, *rightThumbstick, *xAxis, *yAxis;
@property WMTestPad *dpad, *up, *down, *left, *right;
@end

@implementation WMTestPad
- (void)setModeOff { self.effect = 0; }
- (void)setModeVibrationWithStartPosition:(float)start amplitude:(float)amount frequency:(float)hz
{
    assert(start >= 0 && start <= 1 && hz >= 0 && hz <= 1);
    self.effect = amount;
}
@end

static void tests(void)
{
    struct swipe g = {0};
    assert(!swipe(&g, -0.5, 0.1, false, 1));
    assert(swipe(&g, 0.4, 0.2, false, 1.12) == 512);
    assert(swipe(&g, 0, 0, false, 1.15) == 512);
    assert(!swipe(&g, 0, 0, false, 1.25));
    assert(!swipe(&g, 0.1, -0.5, false, 2));
    assert(!swipe(&g, 0.1, 0.9, false, 2.5)); // slow drag
    assert(!swipe(&g, 0, 0, false, 3));
    assert(!swipe(&g, 0.1, -0.5, false, 3.1));
    assert(!swipe(&g, 0.1, 0.9, true, 3.2)); // click or second finger

    WMTestPad *p = [WMTestPad new], *key = [WMTestPad new];
    key.isPressed = true;
    p.dpad = [WMTestPad new];
    p.leftThumbstick = [WMTestPad new];
    p.leftThumbstick.yAxis = [WMTestPad new];
    p.leftThumbstick.yAxis.value = -0.5;
    p.rightTrigger = [WMTestPad new];
    p.rightTrigger.value = 0.75;
    p.buttonA = p.touchpadButton = p.dpad.up = p.dpad.right = p.rightThumbstickButton = key;
    Sample s = read_pad((id)p);
    assert(s.buttons == (4 | 2 | 64 | 512 | 8192));
    assert(s.sticks[1] == -0.5 && s.triggers[1] == 0.75 && !s.triggers[0]);
    p.touchpadButton = nil;
    p.buttonOptions = p.buttonMenu = key;
    assert((read_pad((id)p).buttons & 3) == 3);
    s.connection = 1;
    exchange(s, 1, true);
    Sample poll = {0};
    submit(&poll, 1);
    assert(poll.connection == 1 && poll.buttons == s.buttons);
    Sample out = {.op = 1, .connection = 1, .motors = {123, 456, 789, 32768}};
    submit(&out, 1);
    Sample sent = exchange(s, 1.01, true);
    assert(!memcmp(sent.motors, out.motors, sizeof(out.motors)));
    float last = 0;
    trigger((id)p.rightTrigger, sent.motors[3], &last);
    assert(fabs(p.rightTrigger.effect - 0.5) < 0.001);
    trigger((id)p.rightTrigger, 0, &last);
    assert(!p.rightTrigger.effect);
    assert(!exchange(s, 1.4, true).connection); // no refresh
    submit(&out, 2);
    assert(!exchange(s, 2.01, false).connection); // focus lost
    submit(&out, 3);
    s.connection = 2;
    assert(!exchange(s, 3.01, true).connection); // reconnected
    submit(&out, 3.02);
    assert(!exchange(s, 3.03, true).connection); // late write
    shutdown_pad();
    poll = (Sample){0};
    submit(&poll, 4);
    assert(!poll.connection);
    puts("DualSense input, feedback, idle, focus and reconnect checks passed");
}

static int live(void)
{
    puts("Connect one DualSense. L2/R2 test light feedback. Options exits. Stops after 60 seconds.");
    double until = CACurrentMediaTime() + 60;
    bool seen = false;
    Sample prev = {0};
    while (CACurrentMediaTime() < until) {
        @autoreleasepool {
            Sample a = {0};
            wm_dualsense_call(&a);
            if (a.connection) {
                seen = true;
                if (a.buttons != prev.buttons || a.connection != prev.connection ||
                    fabs(a.triggers[0] - prev.triggers[0]) + fabs(a.triggers[1] - prev.triggers[1]) > 0.05) {
                    printf("buttons %04llx  L2 %.2f  R2 %.2f\n", a.buttons, a.triggers[0], a.triggers[1]);
                    prev = a;
                }
                if (a.buttons & 1) break;
                a.op = 1;
                a.motors[0] = a.motors[2] = a.triggers[0] * 16000;
                a.motors[1] = a.motors[3] = a.triggers[1] * 16000;
                wm_dualsense_call(&a);
            }
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.016]];
        }
    }
    shutdown_pad();
    return seen ? 0 : 1;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--live")) return live();
        tests();
        return 0;
    }
}
