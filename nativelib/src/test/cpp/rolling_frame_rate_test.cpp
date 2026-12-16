#include "rolling_frame_rate.h"

#include <cassert>
#include <cmath>
#include <cstdint>
#include <iostream>

namespace {

void AssertNear(double actual, double expected, double tolerance) {
    assert(std::fabs(actual - expected) <= tolerance);
}

void TestSteadyRateAndStartupWindow() {
    RollingFrameRateTracker tracker(3000);
    // Startup partial window: 100 FPS for 500 ms (50 frame intervals).
    for (int i = 0; i <= 50; ++i) {
        tracker.Record(1000 + i * 10, static_cast<uint64_t>(i + 1));
    }
    AssertNear(tracker.GetRate(1500), 100.0, 0.5);

    // Full steady window: continue to 4500 ms.
    for (int i = 51; i <= 350; ++i) {
        tracker.Record(1000 + i * 10, static_cast<uint64_t>(i + 1));
    }
    AssertNear(tracker.GetRate(4500), 100.0, 0.5);
}

void TestStallRecoveryDoesNotMaskGap() {
    RollingFrameRateTracker tracker(3000);
    uint64_t frames = 0;

    // 100 FPS for 1.0 s: t = 1000..2000 ms (100 intervals).
    for (int t = 1000; t <= 2000; t += 10) {
        frames++;
        tracker.Record(t, frames);
    }
    AssertNear(tracker.GetRate(2000), 100.0, 0.5);

    // Stall for 2.5 s (t = 2000..4500 ms: no frames), then recover at 100 FPS
    // for 0.5 s (t = 4510..5000 ms: 50 frames).
    for (int t = 4510; t <= 5000; t += 10) {
        frames++;
        tracker.Record(t, frames);
    }

    // At t = 5000 ms (cutoff = 2000 ms): 50 frames in 3.0 s => ~16.67 FPS.
    AssertNear(tracker.GetRate(5000), 50.0 / 3.0, 0.5);

    // Continue for another 50 ms (t = 5010..5050 ms: 5 more frames).
    for (int t = 5010; t <= 5050; t += 10) {
        frames++;
        tracker.Record(t, frames);
    }

    // At t = 5050 ms (cutoff = 2050 ms): pre-stall sample at t = 2000 ms has
    // aged past cutoffMs, yet the 2.5 s stall must still be counted instead of
    // snapping baseline to t = 4510 ms (which would falsely report ~100 FPS).
    // 55 frames arrived in (2050, 5050] => 55 / 3.0 = ~18.33 FPS.
    AssertNear(tracker.GetRate(5050), 55.0 / 3.0, 0.5);
}

void TestQueryBeforeLatestReturnsZero() {
    RollingFrameRateTracker tracker(3000);
    tracker.Record(1000, 1);
    tracker.Record(1010, 2);
    assert(tracker.GetRate(1009) == 0.0);
    AssertNear(tracker.GetRate(1010), 100.0, 0.5);
}

}  // namespace

int main() {
    TestSteadyRateAndStartupWindow();
    TestStallRecoveryDoesNotMaskGap();
    TestQueryBeforeLatestReturnsZero();
    std::cout << "rolling frame rate tests passed\n";
    return 0;
}
