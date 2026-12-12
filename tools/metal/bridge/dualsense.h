// Entry 24 in metal-bridge.sh. Same layout as winmac_gpu::MetalDualSense.
// Only values cross the bridge. An output belongs to one connection.
#pragma once
#include <stdint.h>

struct wm_dualsense {
    uint64_t op, connection, packet, buttons;
    double sticks[4], triggers[2];
    uint64_t motors[4]; // low, high, left trigger, right trigger, each 0..65535
};
_Static_assert(sizeof(struct wm_dualsense) == 112, "DualSense ABI");
uint32_t wm_dualsense_call(void *args);
