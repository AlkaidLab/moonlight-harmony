// Keep standalone test checks active in release builds too.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "presentation_scheduler.h"
#include "two_step_presentation_scheduler.h"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <iostream>
#include <iterator>

namespace {
constexpr int64_t kMs = 1000000LL;
constexpr int64_t kUsToNs = 1000LL;
constexpr int64_t kStartNs = 1000 * kMs;

void TestDecodeTimeConsumesPreparedLead() {
    PtsPresentationScheduler postDecode;
    TwoStepPresentationScheduler twoStep;
    postDecode.Configure(120.0);
    twoStep.Configure(120.0);

    constexpr int64_t kDecodeNs = 4 * kMs;
    assert(twoStep.PrepareFrame(0, kStartNs));
    const PreparedPresentationPlan prepared = twoStep.PlanDecodedFrame(
        0, kStartNs + kDecodeNs);
    const PresentationPlan post = postDecode.PlanFrame(
        0, kStartNs + kDecodeNs);

    assert(prepared.action == PreparedPresentationAction::SCHEDULE);
    assert(post.action == PresentationAction::SCHEDULE);
    assert(post.targetTimeNs - prepared.targetTimeNs == kDecodeNs);
}

void TestExpiredPreparedTargetRendersImmediately() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    assert(scheduler.PrepareFrame(0, kStartNs));
    const PreparedPresentationPlan plan = scheduler.PlanDecodedFrame(
        0, kStartNs + 12 * kMs);

    assert(plan.action == PreparedPresentationAction::IMMEDIATE);
    assert(plan.event == PreparedPresentationEvent::EXPIRED_TARGET);
}

void TestMissingTargetDoesNotPoisonNewTimeline() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    const PreparedPresentationPlan stale = scheduler.PlanDecodedFrame(
        1000000, kStartNs);
    assert(stale.action == PreparedPresentationAction::IMMEDIATE);
    assert(stale.event == PreparedPresentationEvent::MISSING_TARGET);

    assert(scheduler.PrepareFrame(0, kStartNs + kMs));
    const PreparedPresentationPlan first = scheduler.PlanDecodedFrame(
        0, kStartNs + 3 * kMs);
    assert(first.action == PreparedPresentationAction::SCHEDULE);
}

void TestStaleHandleCannotDiscardTargetAfterReset() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    const PresentationTargetHandle stale = scheduler.PrepareFrame(0, kStartNs);
    scheduler.Reset();
    const PresentationTargetHandle current = scheduler.PrepareFrame(
        0, kStartNs + kMs);

    assert(stale);
    assert(current);
    scheduler.DiscardFrame(stale);
    assert(scheduler.GetPendingTargetCount() == 1);
    const PreparedPresentationPlan plan = scheduler.PlanDecodedFrame(
        0, kStartNs + 3 * kMs);
    assert(plan.action == PreparedPresentationAction::SCHEDULE);
}

void TestHandleDiscardsExactDuplicateTarget() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(60.0);

    const PresentationTargetHandle older = scheduler.PrepareFrame(
        1000, kStartNs);
    const PresentationTargetHandle newer = scheduler.PrepareFrame(
        1000, kStartNs + 17 * kMs);

    assert(older);
    assert(newer);
    scheduler.DiscardFrame(older);
    assert(scheduler.GetPendingTargetCount() == 1);
    const PreparedPresentationPlan plan = scheduler.PlanDecodedFrame(
        1000, kStartNs + 18 * kMs);
    assert(plan.action == PreparedPresentationAction::SCHEDULE);
}

void TestFarFutureTargetRendersImmediately() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    assert(scheduler.PrepareFrame(0, kStartNs));
    assert(scheduler.PrepareFrame(33333, kStartNs));
    const PreparedPresentationPlan plan = scheduler.PlanDecodedFrame(
        33333, kStartNs);

    assert(plan.action == PreparedPresentationAction::IMMEDIATE);
    assert(plan.event == PreparedPresentationEvent::FUTURE_TARGET);
}

void TestTargetsFollowPtsAcrossOutputLookup() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    assert(scheduler.PrepareFrame(0, kStartNs));
    assert(scheduler.PrepareFrame(8333, kStartNs + 8 * kMs));

    const PreparedPresentationPlan newer = scheduler.PlanDecodedFrame(
        8333, kStartNs + 9 * kMs);
    const PreparedPresentationPlan older = scheduler.PlanDecodedFrame(
        0, kStartNs + 10 * kMs);

    assert(newer.action == PreparedPresentationAction::SCHEDULE);
    assert(older.action == PreparedPresentationAction::DROP);
    assert(older.event == PreparedPresentationEvent::NON_MONOTONIC_PTS);
}

void TestSyncDrainKeepsOnlyLatestPreparedTarget() {
    PtsPresentationScheduler postDecode;
    TwoStepPresentationScheduler twoStep;
    postDecode.Configure(120.0);
    twoStep.Configure(120.0);

    constexpr int64_t kPtsUs[] = {0, 8333, 16667, 25000, 33333};
    for (int64_t ptsUs : kPtsUs) {
        assert(twoStep.PrepareFrame(
            ptsUs, kStartNs + ptsUs * kUsToNs));
    }

    const int64_t burstDecodedAtNs = kStartNs + 34 * kMs;
    int64_t maxPostDecodeLeadNs = 0;
    for (size_t index = 0; index < std::size(kPtsUs); ++index) {
        const PresentationPlan post = postDecode.PlanFrame(
            kPtsUs[index], burstDecodedAtNs);
        if (post.action == PresentationAction::SCHEDULE) {
            maxPostDecodeLeadNs = std::max(
                maxPostDecodeLeadNs, post.targetTimeNs - burstDecodedAtNs);
        }
        if (index + 1 < std::size(kPtsUs)) {
            twoStep.DiscardFrame(kPtsUs[index]);
        }
    }

    const PreparedPresentationPlan latest = twoStep.PlanDecodedFrame(
        kPtsUs[4], burstDecodedAtNs);
    assert(twoStep.GetPendingTargetCount() == 0);
    assert(latest.action == PreparedPresentationAction::SCHEDULE);
    assert(maxPostDecodeLeadNs > postDecode.GetInitialLeadNs() + 3 * 8 * kMs);
    assert(latest.targetLeadNs < twoStep.GetInitialLeadNs());
}

void TestSynthetic120FpsAverageWaitIsLower() {
    PtsPresentationScheduler postDecode;
    TwoStepPresentationScheduler twoStep;
    postDecode.Configure(120.0);
    twoStep.Configure(120.0);

    constexpr double kFrameUs = 1000000.0 / 120.0;
    constexpr int64_t kDecodePatternMs[] = {2, 3, 4, 6, 5};
    int64_t postWaitNs = 0;
    int64_t twoStepWaitNs = 0;
    int scheduledFrames = 0;

    for (int frame = 0; frame < 1200; ++frame) {
        const int64_t ptsUs = static_cast<int64_t>(
            std::llround(frame * kFrameUs));
        const int64_t preparedAtNs = kStartNs + ptsUs * kUsToNs;
        const int64_t decodedAtNs = preparedAtNs +
            kDecodePatternMs[frame % std::size(kDecodePatternMs)] * kMs;

        assert(twoStep.PrepareFrame(ptsUs, preparedAtNs));
        const PreparedPresentationPlan prepared =
            twoStep.PlanDecodedFrame(ptsUs, decodedAtNs);
        const PresentationPlan post = postDecode.PlanFrame(ptsUs, decodedAtNs);

        assert(prepared.action == PreparedPresentationAction::SCHEDULE);
        assert(post.action == PresentationAction::SCHEDULE);
        postWaitNs += std::max<int64_t>(0, post.targetTimeNs - decodedAtNs);
        twoStepWaitNs += prepared.targetLeadNs;
        scheduledFrames++;
    }

    const int64_t averagePostWaitNs = postWaitNs / scheduledFrames;
    const int64_t averageTwoStepWaitNs = twoStepWaitNs / scheduledFrames;
    std::cout << "synthetic 120 fps average wait: post-decode="
              << averagePostWaitNs / 1000 << " us, two-step="
              << averageTwoStepWaitNs / 1000 << " us\n";
    assert(averagePostWaitNs - averageTwoStepWaitNs > kMs);
}

void TestPreparedTargetStorageIsBounded() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    for (int frame = 0; frame < 256; ++frame) {
        const int64_t ptsUs = frame * 8333LL;
        scheduler.PrepareFrame(ptsUs, kStartNs + ptsUs * kUsToNs);
    }

    assert(scheduler.GetPendingTargetCount() == 64);
}

void TestNtscCadencePreservesPreparedTargets() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(119.88);
    constexpr double kFrameUs = 1000000.0 / 119.88;

    int64_t previousPtsUs = 0;
    int64_t previousTargetNs = 0;
    for (int frame = 0; frame <= 2500; ++frame) {
        const int64_t ptsUs = static_cast<int64_t>(
            std::llround(frame * kFrameUs));
        const int64_t preparedAtNs = kStartNs + ptsUs * kUsToNs;
        assert(scheduler.PrepareFrame(ptsUs, preparedAtNs));
        const PreparedPresentationPlan plan = scheduler.PlanDecodedFrame(
            ptsUs, preparedAtNs + 3 * kMs);

        assert(plan.action == PreparedPresentationAction::SCHEDULE);
        if (frame > 0) {
            assert(plan.targetTimeNs - previousTargetNs ==
                (ptsUs - previousPtsUs) * kUsToNs);
        }
        previousPtsUs = ptsUs;
        previousTargetNs = plan.targetTimeNs;
    }
}

void TestDiscontinuityClearsOldTargets() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(60.0);

    assert(scheduler.PrepareFrame(1000000, kStartNs));
    assert(scheduler.PrepareFrame(1016667, kStartNs + 16 * kMs));
    assert(scheduler.GetPendingTargetCount() == 2);

    assert(scheduler.PrepareFrame(0, kStartNs + 32 * kMs));
    assert(scheduler.GetPendingTargetCount() == 1);
    const PreparedPresentationPlan plan = scheduler.PlanDecodedFrame(
        0, kStartNs + 35 * kMs);
    assert(plan.action == PreparedPresentationAction::SCHEDULE);
    assert(scheduler.GetPendingTargetCount() == 0);
}

void TestDuplicateOutputIsDroppedOnce() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(60.0);

    assert(scheduler.PrepareFrame(1000, kStartNs));
    assert(scheduler.PrepareFrame(1000, kStartNs + 17 * kMs));
    const PreparedPresentationPlan first = scheduler.PlanDecodedFrame(
        1000, kStartNs + 18 * kMs);
    const PreparedPresentationPlan duplicate = scheduler.PlanDecodedFrame(
        1000, kStartNs + 19 * kMs);

    assert(first.action == PreparedPresentationAction::SCHEDULE);
    assert(duplicate.action == PreparedPresentationAction::DROP);
    assert(duplicate.event == PreparedPresentationEvent::NON_MONOTONIC_PTS);
    assert(scheduler.GetPendingTargetCount() == 0);
}

void TestRebufferClearsOldTargets() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(60.0);

    // Two frames in flight on the current timeline.
    assert(scheduler.PrepareFrame(0, kStartNs));
    assert(scheduler.PrepareFrame(16667, kStartNs + 16 * kMs));
    assert(scheduler.GetPendingTargetCount() == 2);

    // Two severe late frames force a REBUFFER re-anchor. The first is dropped
    // outright, the second re-anchors and must invalidate the stale targets.
    assert(!scheduler.PrepareFrame(33333, kStartNs + 200 * kMs));
    assert(scheduler.PrepareFrame(50000, kStartNs + 400 * kMs));
    assert(scheduler.GetPendingTargetCount() == 1);
}

void TestDuplicatePtsLeavesNoZombieTarget() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(60.0);

    assert(scheduler.PrepareFrame(1000, kStartNs));
    // A repeated PTS re-anchors the timeline; the earlier target for the same
    // PTS must not linger and inflate the pending count.
    assert(scheduler.PrepareFrame(1000, kStartNs + 17 * kMs));
    assert(scheduler.GetPendingTargetCount() == 1);

    const PreparedPresentationPlan plan =
        scheduler.PlanDecodedFrame(1000, kStartNs + 20 * kMs);
    assert(plan.action == PreparedPresentationAction::SCHEDULE);
    assert(scheduler.GetPendingTargetCount() == 0);
}

void TestDiagnosticsCountWithoutChangingTimelineReset() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(120.0);

    assert(scheduler.PrepareFrame(0, kStartNs));
    assert(scheduler.PlanDecodedFrame(0, kStartNs + 3 * kMs).action ==
        PreparedPresentationAction::SCHEDULE);
    assert(scheduler.PlanDecodedFrame(8333, kStartNs + 8 * kMs).event ==
        PreparedPresentationEvent::MISSING_TARGET);

    scheduler.Reset();
    assert(scheduler.PrepareFrame(0, kStartNs + 20 * kMs));
    assert(scheduler.PlanDecodedFrame(0, kStartNs + 32 * kMs).event ==
        PreparedPresentationEvent::EXPIRED_TARGET);

    scheduler.Reset();
    assert(scheduler.PrepareFrame(0, kStartNs));
    assert(scheduler.PrepareFrame(33333, kStartNs));
    assert(scheduler.PlanDecodedFrame(33333, kStartNs).event ==
        PreparedPresentationEvent::FUTURE_TARGET);

    scheduler.Reset();
    assert(scheduler.PrepareFrame(1000, kStartNs));
    assert(scheduler.PlanDecodedFrame(1000, kStartNs + 3 * kMs).action ==
        PreparedPresentationAction::SCHEDULE);
    assert(scheduler.PlanDecodedFrame(1000, kStartNs + 4 * kMs).event ==
        PreparedPresentationEvent::NON_MONOTONIC_PTS);
    scheduler.NoteRenderAtTimeFallback();

    const TwoStepPresentationStats stats = scheduler.GetStats();
    assert(stats.preparedTargets == 5);
    assert(stats.scheduledFrames == 2);
    assert(stats.expiredTargets == 1);
    assert(stats.missingTargets == 1);
    assert(stats.futureTargets == 1);
    assert(stats.nonMonotonicDrops == 1);
    assert(stats.renderAtTimeFallbacks == 1);
    assert(stats.leadUnder1Ms == 1);
    assert(stats.lead1To2Ms == 0);
    assert(stats.lead2To4Ms == 0);
    assert(stats.lead4To8Ms == 2);
    assert(stats.leadAtLeast8Ms == 1);
    assert(stats.pendingHighWater == 2);

    scheduler.Reset();
    assert(scheduler.GetStats().scheduledFrames == 2);
    scheduler.ResetStats();
    assert(scheduler.GetStats().preparedTargets == 0);
}

void TestSignedLeadBuckets() {
    TwoStepPresentationScheduler scheduler;
    scheduler.Configure(90);
    for (int64_t lead : {-2000001, -2000000, -1, 0, 499999, 500000, 999999, 1000000}) {
        scheduler.Reset();
        assert(scheduler.PrepareFrame(0, kStartNs));
        auto plan = scheduler.PlanDecodedFrame(0, kStartNs + scheduler.GetInitialLeadNs() - lead);
        assert(plan.event == PreparedPresentationEvent::EXPIRED_TARGET);
        assert(plan.targetLeadNs == lead);
    }
    const auto stats = scheduler.GetStats();
    assert(stats.expiredTargets == 8 && stats.leadUnder1Ms == 7 && stats.lead1To2Ms == 1);
    assert(stats.leadLateOver2Ms == 1 && stats.leadLateUpTo2Ms == 2);
    assert(stats.leadUnder500Us == 2 && stats.lead500UsTo1Ms == 2);
    scheduler.ResetStats();
    const auto cleared = scheduler.GetStats();
    assert(cleared.leadLateOver2Ms + cleared.leadLateUpTo2Ms +
           cleared.leadUnder500Us + cleared.lead500UsTo1Ms == 0);
}

void TestFutureFeedbackKeepsInflightTargetsAndWatermark() {
    TwoStepPresentationScheduler s;
    s.Configure(120);
    assert(s.PrepareFrame(0, kStartNs));
    s.DiscardFrame(int64_t{0});
    // A step in host PTS leaves two more targets in flight when feedback fires.
    for (int i = 0; i < 10; ++i) {
        assert(s.PrepareFrame(60000 + i * 8333, kStartNs + i * 8333 * kUsToNs));
        if (i < 2) continue;
        const int64_t inputUs = (i - 2) * 8333;
        auto plan = s.PlanDecodedFrame(60000 + inputUs, kStartNs + (inputUs + 18000) * kUsToNs);
        assert(plan.event == PreparedPresentationEvent::FUTURE_TARGET);
    }
    assert(s.PrepareFrame(143330, kStartNs + 83330 * kUsToNs));
    assert(s.GetPendingTargetCount() == 3);
    assert(s.PlanDecodedFrame(60000, kStartNs + 84 * kMs).action == PreparedPresentationAction::DROP);
    for (int i = 8; i < 10; ++i) {
        auto plan = s.PlanDecodedFrame(60000 + i * 8333, kStartNs + (i * 8333 + 18000) * kUsToNs);
        assert(plan.event == PreparedPresentationEvent::FUTURE_TARGET);
    }
    auto recovered = s.PlanDecodedFrame(143330, kStartNs + 94 * kMs);
    assert(recovered.event == PreparedPresentationEvent::EXPIRED_TARGET);
    assert(s.GetStats().phaseRefreshes == 1 && s.GetStats().missingTargets == 0);
    assert(s.PrepareFrame(151663, kStartNs + 95 * kMs));
    assert(s.PlanDecodedFrame(151663, kStartNs + 99 * kMs).action == PreparedPresentationAction::SCHEDULE);
}

void TestPersistentExpiryAddsBoundedTemporaryReserve(int pipelineMs) {
    TwoStepPresentationScheduler s;
    s.Configure(120);
    assert(s.PrepareFrame(0, kStartNs));
    for (int i = 0; i < 300; ++i) {
        const int64_t pts = i * 8333;
        const int64_t t = kStartNs + pts * kUsToNs;
        // At 10 or 12 ms the next input is in flight before this output.
        if (i < 40) assert(s.PrepareFrame(pts + 8333, t + 8333 * kUsToNs));
        if (i > 40) assert(s.PrepareFrame(pts, t));
        auto plan = s.PlanDecodedFrame(pts, t + (i < 40 ? pipelineMs : 4) * kMs);
        assert(plan.targetLeadNs <= s.GetInitialLeadNs() + 8 * kMs);
        // Two half-millisecond steps can rescue a 10 ms pipeline before
        // the sustained correction. Frame 8 still carries the old mapping.
        if (i < 9 && (pipelineMs == 12 || i < 2 || i == 8)) {
            assert(plan.event == PreparedPresentationEvent::EXPIRED_TARGET);
        } else {
            assert(plan.action == PreparedPresentationAction::SCHEDULE);
        }
        if (i == 299) assert(plan.targetTimeNs == t + s.GetInitialLeadNs());
    }
    assert(s.GetStats().leadIncreases == 1 && s.GetStats().leadDecreases > 0);
    s.Reset();
    // Pathological delays must not create an ever-growing reserve.
    for (int i = 0; i < 64; ++i) {
        int64_t pts = i * 50000;
        int64_t t = kStartNs + pts * kUsToNs;
        assert(s.PrepareFrame(pts, t));
        auto p = s.PlanDecodedFrame(pts, t + 40 * kMs);
        assert(p.targetLeadNs == s.GetInitialLeadNs() - 40 * kMs + (i >= 8 ? 8 * kMs : 0));
    }
    s.Reset();
    assert(s.PrepareFrame(0, kStartNs));
    assert(s.PlanDecodedFrame(0, kStartNs + kMs).targetLeadNs == s.GetInitialLeadNs() - kMs);
}

void TestShortMissTrimAndRecovery() {
    TwoStepPresentationScheduler s;
    s.Configure(120);
    const int64_t base = s.GetInitialLeadNs();
    for (int i = 0; i < 48; ++i) {
        const int64_t pts = i * 16667;
        const int64_t t = kStartNs + pts * kUsToNs;
        assert(s.PrepareFrame(pts, t));
        const int64_t pipeline = i < 6 ? 11 * kMs : 7 * kMs;
        auto p = s.PlanDecodedFrame(pts, t + pipeline);
        assert(p.targetLeadNs <= base - pipeline + 1500 * kUsToNs);
        if (i == 0) assert(p.targetLeadNs == base - pipeline);
        if (i == 5) assert(p.targetLeadNs == base - pipeline + 1500 * kUsToNs);
        if (i == 47) assert(p.targetTimeNs == t + base);
    }
    assert(s.GetStats().leadIncreases == 0);
    s.Reset();
    for (int i = 0; i < 80; ++i) {
        const int64_t pts = i * 16667;
        const int64_t t = kStartNs + pts * kUsToNs;
        assert(s.PrepareFrame(pts, t));
        auto p = s.PlanDecodedFrame(pts, t + (i < 79 ? 1 : 9) * kMs);
        assert(p.action == PreparedPresentationAction::SCHEDULE);
        assert(p.targetTimeNs <= t + base);
        if (i == 78) assert(p.targetTimeNs < t + base);
        if (i == 79) assert(p.targetTimeNs == t + base);
    }
}

void TestReconfigureClearsFeedbackAndCapsReserve() {
    TwoStepPresentationScheduler s;
    for (const int fps : {60, 90, 120, 144, 240}) {
        s.Configure(fps);
        const int64_t interval = std::llround(1e9 / fps);
        const int64_t limit = std::min(8 * kMs, interval);
        const int64_t base = s.GetInitialLeadNs();
        for (int i = 0; i < 16; ++i) {
            const int64_t pts = i * 50000;
            const int64_t t = kStartNs + pts * kUsToNs;
            assert(s.PrepareFrame(pts, t));
            const auto plan = s.PlanDecodedFrame(pts, t + 40 * kMs);
            assert(plan.targetLeadNs == base - 40 * kMs + (i < 8 ? 0 : limit));
        }
        assert(s.GetStats().leadIncreases == 1);
    }
}

void TestTransientExcursionsDoNotRetune() {
    TwoStepPresentationScheduler s;
    s.Configure(120);
    for (int i = 0; i < 64; ++i) {
        int64_t pts = i * 16667;
        int64_t t = kStartNs + pts * kUsToNs;
        assert(s.PrepareFrame(pts, t));
        s.PlanDecodedFrame(pts, t + (i % 8 == 7 ? 4 : 13) * kMs);
    }
    assert(s.GetStats().leadIncreases == 0);
    assert(s.GetStats().phaseRefreshes == 0);
}
} // namespace

int main() {
    TestFutureFeedbackKeepsInflightTargetsAndWatermark();
    TestPersistentExpiryAddsBoundedTemporaryReserve(10);
    TestPersistentExpiryAddsBoundedTemporaryReserve(12);
    TestShortMissTrimAndRecovery();
    TestReconfigureClearsFeedbackAndCapsReserve();
    TestTransientExcursionsDoNotRetune();
    TestSignedLeadBuckets();
    TestDecodeTimeConsumesPreparedLead();
    TestExpiredPreparedTargetRendersImmediately();
    TestMissingTargetDoesNotPoisonNewTimeline();
    TestStaleHandleCannotDiscardTargetAfterReset();
    TestHandleDiscardsExactDuplicateTarget();
    TestFarFutureTargetRendersImmediately();
    TestTargetsFollowPtsAcrossOutputLookup();
    TestSyncDrainKeepsOnlyLatestPreparedTarget();
    TestSynthetic120FpsAverageWaitIsLower();
    TestPreparedTargetStorageIsBounded();
    TestNtscCadencePreservesPreparedTargets();
    TestDiscontinuityClearsOldTargets();
    TestRebufferClearsOldTargets();
    TestDuplicatePtsLeavesNoZombieTarget();
    TestDuplicateOutputIsDroppedOnce();
    TestDiagnosticsCountWithoutChangingTimelineReset();
    std::cout << "two-step presentation scheduler tests passed\n";
    return 0;
}
