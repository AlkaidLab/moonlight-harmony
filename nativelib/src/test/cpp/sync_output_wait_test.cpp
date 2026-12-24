// Keep standalone test checks active in release builds too.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "sync_output_wait.h"

#include <cassert>
#include <queue>
#include <thread>

namespace {
void TestDrainCancellation() {
    SyncOutputWait::DrainControl drain;
    // The output decision is in flight, but no deadline exists when the I-frame arrives.
    const auto old = drain.Generation();
    std::thread keyframe([&] { drain.Cancel(); });
    keyframe.join();
    assert(!drain.TryStart(old, 1048));
    assert(drain.Deadline() == 0);

    // Opposite ordering: a published drain is cleared immediately.
    const auto next = drain.Generation();
    assert(drain.TryStart(next, 2048));
    assert(drain.Deadline() == 2048);
    drain.Cancel();
    assert(drain.Deadline() == 0);
    assert(!drain.TryStart(next, 2048));
    assert(drain.TryStart(drain.Generation(), 3048));
    assert(drain.Deadline() == 3048);
}

void TestBacklogGeneration() {
    using namespace SyncOutputWait;
    BacklogWatch watch;
    DrainControl drain;
    int64_t now = 1000;
    auto slow = [&](uint64_t generation) {
        now += 8;
        return watch.ObserveAndStart(now, now - 34, 120, false, generation, drain);
    };

    // The 60th old frame was in flight when a new keyframe arrived. It
    // must neither arm a drain nor consume the 10-second cooldown.
    const auto old = drain.Generation();
    for (int i = 0; i < 59; ++i) assert(!slow(old));
    drain.Cancel();
    assert(!slow(old));
    assert(drain.Deadline() == 0);

    // No late output at the boundary: 59 old + 1 new is not a slow run.
    const auto next = drain.Generation();
    for (int i = 0; i < 59; ++i) assert(!slow(next));
    drain.Cancel();
    const auto current = drain.Generation();
    for (int i = 0; i < 59; ++i) assert(!slow(current));
    assert(slow(current));
    assert(drain.Deadline() == now + DrainMs(34));

    // A successful drain, unlike a stale proposal, keeps its cooldown.
    drain.Cancel();
    for (int i = 0; i < 60; ++i) assert(!slow(drain.Generation()));
}

void TestDrainExpiry() {
    SyncOutputWait::DrainControl drain;
    std::atomic<bool> recovering{false};
    std::atomic<int64_t> startMs{0};
    auto tick = [&](int64_t now) { return drain.TryExpire(now, recovering, startMs); };

    // Skip a P-frame and then receive nothing. Output must signal exactly once.
    assert(drain.TryStart(drain.Generation(), 1048));
    assert(drain.SkipPredictive(1008, recovering));
    assert(!tick(1047) && !recovering && !drain.IdrRequested());
    assert(tick(1048) && recovering && startMs == 1048);
    assert(drain.Deadline() == 0 && drain.IdrRequested());
    assert(!tick(1049) && !tick(1548));
    assert(!drain.SkipPredictive(1050, recovering)); // stale input snapshot
    assert(drain.IdrRequested() && recovering);
    drain.Cancel();
    assert(!drain.IdrRequested());
    recovering = false;
    startMs = 0;

    // A keyframe cancels even if the output thread already read the deadline.
    assert(drain.TryStart(drain.Generation(), 2048));
    assert(drain.SkipPredictive(2010, recovering));
    const auto deadline = drain.Deadline();
    drain.Cancel();
    assert(!tick(deadline) && !recovering && startMs == 0);

    // A new interval must not inherit a gap from a cancelled drain.
    assert(drain.TryStart(drain.Generation(), 3048));
    assert(!tick(3048) && !recovering && drain.Deadline() == 0);
    assert(drain.TryStart(drain.Generation(), 4048));
    assert(!drain.SkipPredictive(4048, recovering) && !recovering);

    // Input can still win expiry and return DR_NEED_IDR through normal L3.
    assert(drain.TryStart(drain.Generation(), 5048));
    assert(drain.SkipPredictive(5010, recovering));
    assert(!drain.SkipPredictive(5048, recovering));
    assert(recovering && !drain.IdrRequested() && !tick(5048));

    // Competing expiry checks must agree on which side owns the request.
    recovering = false;
    assert(drain.TryStart(drain.Generation(), 6048));
    assert(drain.SkipPredictive(6001, recovering));
    std::thread input([&] { assert(!drain.SkipPredictive(6048, recovering)); });
    const bool outputWon = tick(6048);
    input.join();
    assert(recovering && drain.Deadline() == 0);
    assert(drain.IdrRequested() == outputWon);
    assert(startMs == (outputWon ? 6048 : 0));
}

void TestLostQueuedKeyframe() {
    enum class Type { I, P };
    struct Frame { Type frameType; int target; };
    std::queue<Frame> frames;
    int released = 0;
    auto discard = [&](const Frame& frame) {
        assert(frame.frameType == Type::P);
        assert(frame.target == ++released);
    };
    // Preserve a later independent chain, releasing each abandoned target once.
    frames.push({Type::P, 1});
    frames.push({Type::P, 2});
    frames.push({Type::I, 10});
    frames.push({Type::P, 3});
    assert(SyncOutputWait::DiscardDependents(frames, Type::I, discard) == 2);
    assert(frames.size() == 2 && frames.front().target == 10);
    assert(SyncOutputWait::DiscardDependents(frames, Type::I, discard) == 0);

    // If that I-frame fails too there is no reference left. Request a fresh IDR.
    frames.pop();
    assert(SyncOutputWait::DiscardDependents(frames, Type::I, discard) == 1);
    assert(frames.empty() && released == 3);
    assert(SyncOutputWait::DiscardDependents(frames, Type::I, discard) == 0);
}
} // namespace

int main() {
    TestDrainCancellation();
    TestBacklogGeneration();
    TestDrainExpiry();
    TestLostQueuedKeyframe();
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
    assert(CoalescedQueryUs(false, 0, 10) == 0);
    assert(CoalescedQueryUs(false, 10, 9) == 0);
    assert(CoalescedQueryUs(false, 10, 10) == 5500);
    assert(CoalescedQueryUs(false, 10, 17) == 5500);
    assert(CoalescedQueryUs(false, 10, 18) == 1000);
    assert(CoalescedQueryUs(false, 10, 41) == 1000);
    for (int age = 0; age <= 64; ++age) {
        assert(CoalescedQueryUs(true, 10, 10 + age) == 0);
        auto budget = CoalescedQueryUs(false, 10, 10 + age);
        if (age >= 32) { assert(budget == 0); continue; }
        assert(budget == (age < 8 ? 5500 : 1000));
        // Input queued during a blocking call must be retried without a sleep.
        assert(RetryDelayUs(budget, 300, true) == 0);
        assert(RetryDelayUs(budget, 0, false) == 1000);
        assert(RetryDelayUs(budget, 300, false) == 700);
        assert(RetryDelayUs(budget, 1000, false) == 0);
        assert(RetryDelayUs(budget, 0, true) == 0);
    }

    assert(DrainMs(0) == 0 && DrainMs(12) == 0);
    assert(DrainMs(26) == 14 && DrainMs(57) == 45);
    assert(DrainMs(60) == 48 && DrainMs(1000) == 48);

    BacklogWatch watch;
    DrainControl drain;
    int64_t now = 1000;
    auto sample = [&](int64_t age, double fps = 120, bool busy = false) {
        now += 8;
        const bool started = watch.ObserveAndStart(now, now - age, fps, busy, drain.Generation(), drain);
        if (started) drain.Cancel(); // simulate arrival of the requested IDR
        return started;
    };
    // A recovery, a missing timestamp or a change of frame rate breaks
    // the consecutive slow-output run.
    for (int i = 0; i < 59; ++i) assert(!sample(40));
    assert(!watch.ObserveAndStart(now, 0, 120, false, drain.Generation(), drain));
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
