// Keep standalone test checks active in release builds too.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "sync_output_wait.h"

#include <cassert>

int main() {
    using namespace SyncOutputWait;
    assert(QueryTimeoutUs(false, 0, 10) == 0);
    assert(QueryTimeoutUs(false, 100, 99) == 0);
    assert(QueryTimeoutUs(false, 100, 100) == 3000);
    assert(QueryTimeoutUs(false, 100, 104) == 3000);
    assert(QueryTimeoutUs(false, 100, 105) == 1000);
    assert(QueryTimeoutUs(false, 100, 131) == 1000);
    assert(QueryTimeoutUs(false, 100, 132) == 0);
    assert(QueryTimeoutUs(true, 100, 101) == 0);

    assert(RetryDelayUs(0, 15, false) == 2000);
    assert(RetryDelayUs(0, 15, true) == 1000);
    assert(RetryDelayUs(1000, 150, false) == 850);
    assert(RetryDelayUs(1000, 150, true) == 0);
    assert(RetryDelayUs(1000, 1000, false) == 0);
    assert(RetryDelayUs(1000, 1200, false) == 0);
    assert(RetryDelayUs(3000, 150, false) == 850);
    assert(RetryDelayUs(3000, 1200, false) == 0);
    assert(RetryDelayUs(3000, 150, true) == 0);
    assert(RetryDelayUs(3000, 3100, false) == 0);
    assert(!Is120Fps(118.99) && !Is120Fps(121.01));
    assert(Is120Fps(119) && Is120Fps(119.88) && Is120Fps(121));
    assert(CoalescedQueryUs(false, 10, 11) == 4500);
    assert(CoalescedQueryUs(false, 10, 14) == 3000);
    assert(CoalescedQueryUs(false, 10, 16) == 2500);
    assert(CoalescedQueryUs(false, 10, 41) == 1000);
    assert(CoalescedQueryUs(false, 0, 10) == 0);
    assert(CoalescedQueryUs(false, 10, 9) == 0);
    assert(CoalescedQueryUs(false, 10, 10) == 5500);
    assert(CoalescedQueryUs(false, 10, 12) == 3500);
    assert(CoalescedQueryUs(false, 10, 13) == 3000);
    assert(CoalescedQueryUs(false, 10, 15) == 2500);
    assert(CoalescedQueryUs(false, 10, 17) == 1000);
    for (int age = 0; age <= 64; ++age) {
        assert(CoalescedQueryUs(true, 10, 10 + age) == 0);
        auto budget = CoalescedQueryUs(false, 10, 10 + age);
        if (age >= 32) { assert(budget == 0); continue; }
        assert(budget <= 5500 && budget >= 1000);
        assert(RetryDelayUs(budget, 0, false) == 1000);
        assert(RetryDelayUs(budget, 300, false) == 700);
        assert(RetryDelayUs(budget, 1000, false) == 0);
        assert(RetryDelayUs(budget, 0, true) == 0);
    }

    assert(DrainMs(0) == 0 && DrainMs(12) == 0);
    assert(DrainMs(26) == 14 && DrainMs(57) == 45);
    assert(DrainMs(60) == 48 && DrainMs(1000) == 48);

    BacklogWatch watch;
    int64_t now = 1000;
    auto sample = [&](int64_t age, double fps = 120, bool busy = false) {
        now += 8;
        return watch.Observe(now, now - age, fps, busy);
    };
    // A recovery, a missing timestamp or a change of frame rate breaks
    // the consecutive slow-output run.
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    assert(!watch.Observe(now, 0, 120, false));
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    for (int i = 0; i < 100; ++i) assert(!sample(50, 60));
    for (int i = 0; i < 100; ++i) assert(!sample(50, 144));
    for (int i = 0; i < 100; ++i) assert(!sample(50, 120, true));
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    assert(!sample(25));
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    assert(sample(40));
    for (int i = 0; i < 1249; ++i) assert(!sample(40));
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    assert(sample(40));
    for (int i = 0; i < 1500; ++i) assert(!sample(40));
    for (int i = 0; i < 120; ++i) assert(!sample(9));
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    assert(sample(40));
}
