#include "two_step_presentation_scheduler.h"

#include <algorithm>
#include <cmath>

namespace {
constexpr int64_t kNanosecondsPerSecond = 1000000000LL;
constexpr int64_t kNanosecondsPerMillisecond = 1000000LL;
constexpr double kDefaultFps = 60.0;
constexpr int64_t kMaxFutureIntervals = 3;
constexpr unsigned kFaultRun = 8;
constexpr unsigned kSpareRun = 32;
constexpr int64_t kLeadMarginNs = kNanosecondsPerMillisecond;
constexpr int64_t kMaxReserveNs = 8 * kNanosecondsPerMillisecond;

// Every event below makes PtsPresentationScheduler re-anchor the timeline, so
// targets prepared against the previous anchor no longer describe a valid
// presentation instant even though their PTS still matches.
bool IsReanchorEvent(PresentationEvent event) {
    switch (event) {
        case PresentationEvent::DISCONTINUITY:
        case PresentationEvent::REBUFFER:
        case PresentationEvent::DUPLICATE_PTS:
            return true;
        default:
            return false;
    }
}
} // namespace

void TwoStepPresentationScheduler::Configure(double fps) {
    const double safeFps = fps > 0.0 ? fps : kDefaultFps;
    const int64_t frameIntervalNs = std::max<int64_t>(
        static_cast<int64_t>(std::llround(
            static_cast<double>(kNanosecondsPerSecond) / safeFps)),
        kNanosecondsPerMillisecond);
    scheduler_.Configure(safeFps);
    submitLeadNs_ = scheduler_.GetSubmitLeadNs();
    maxFutureLeadNs_ = frameIntervalNs * kMaxFutureIntervals;
    reserveLimitNs_ = std::min(frameIntervalNs, kMaxReserveNs);
    Reset();
    ResetStats();
}

void TwoStepPresentationScheduler::Reset() {
    scheduler_.Reset();
    ResetFeedback();
    ClearTargets();
    lastSubmittedPtsUs_ = 0;
    hasSubmittedPts_ = false;
}

void TwoStepPresentationScheduler::ClearTargets() {
    targets_.fill({});
    targetWriteIndex_ = 0;
    pendingTargetCount_ = 0;
}

PresentationTargetHandle TwoStepPresentationScheduler::StoreTarget(
        int64_t ptsUs, int64_t targetTimeNs) {
    const PresentationTargetHandle handle(nextTargetId_++);
    if (nextTargetId_ == 0) {
        nextTargetId_ = 1;
    }

    PreparedTarget& target = targets_[targetWriteIndex_];
    if (!target.valid) {
        pendingTargetCount_++;
    }
    target = {handle.id_, ptsUs, targetTimeNs, true};
    targetWriteIndex_ = (targetWriteIndex_ + 1) % targets_.size();
    stats_.preparedTargets++;
    stats_.pendingHighWater = std::max<uint64_t>(
        stats_.pendingHighWater, pendingTargetCount_);
    return handle;
}

bool TwoStepPresentationScheduler::TakeTarget(
        int64_t ptsUs, PreparedTarget& result) {
    for (size_t offset = 0; offset < targets_.size(); ++offset) {
        const size_t index =
            (targetWriteIndex_ + targets_.size() - 1 - offset) % targets_.size();
        PreparedTarget& target = targets_[index];
        if (target.valid && target.ptsUs == ptsUs) {
            target.valid = false;
            pendingTargetCount_--;
            result = target;
            return true;
        }
    }
    return false;
}

PresentationTargetHandle TwoStepPresentationScheduler::PrepareFrame(
        int64_t ptsUs, int64_t preparedAtNs) {
    const PresentationPlan plan = scheduler_.PlanFrame(ptsUs, preparedAtNs, refreshAnchor_);
    if (plan.action != PresentationAction::SCHEDULE) {
        return {};
    }

    // A re-anchored timeline invalidates every in-flight target: their PTS
    // still matches, but the instant they encode belongs to the old anchor.
    // Dropping them costs an immediate render for the frames already inside
    // the decoder, which is the same degradation the re-anchor itself implies.
    if (IsReanchorEvent(plan.event)) {
        ClearTargets();
        hasSubmittedPts_ = false;
        ResetFeedback();
    } else if (refreshAnchor_) {
        // Keep existing target handles, in-flight timestamps and the PTS
        // output watermark. Only new inputs use the refreshed mapping.
        ResetFeedback();
        ++stats_.phaseRefreshes;
    }
    return StoreTarget(ptsUs, plan.targetTimeNs + reserveNs_);
}

void TwoStepPresentationScheduler::DiscardFrame(
        PresentationTargetHandle handle) {
    if (!handle) {
        return;
    }

    for (PreparedTarget& target : targets_) {
        if (target.valid && target.id == handle.id_) {
            target.valid = false;
            pendingTargetCount_--;
            return;
        }
    }
}

void TwoStepPresentationScheduler::DiscardFrame(int64_t ptsUs) {
    PreparedTarget ignored;
    TakeTarget(ptsUs, ignored);
}

void TwoStepPresentationScheduler::ResetFeedback() {
    phaseTrimNs_ = 0;
    feedbackStartId_ = nextTargetId_;
    reserveNs_ = 0;
    futureRun_ = expiredRun_ = spareRun_ = 0;
    bestLateLeadNs_ = 0;
    refreshAnchor_ = false;
}

void TwoStepPresentationScheduler::ChangeReserve(int64_t deltaNs) {
    const int64_t next = std::clamp<int64_t>(reserveNs_ + deltaNs, 0, reserveLimitNs_);
    if (next == reserveNs_) return;
    if (next > reserveNs_) {
        ++stats_.leadIncreases;
    } else {
        ++stats_.leadDecreases;
    }
    reserveNs_ = next;
    phaseTrimNs_ = 0;
    feedbackStartId_ = nextTargetId_;
}

int64_t TwoStepPresentationScheduler::AdjustOutputLead(int64_t rawLeadNs) {
    // The slow controller still sees the unmodified timeline. This small
    // output correction handles isolated misses between long fault runs.
    constexpr int64_t kRaiseNs = kLeadMarginNs / 2;
    constexpr int64_t kReleaseNs = kLeadMarginNs / 8;
    const int64_t safeLeadNs = submitLeadNs_ + 2 * kLeadMarginNs;
    if (rawLeadNs > maxFutureLeadNs_) {
        phaseTrimNs_ = 0;
        return rawLeadNs;
    }

    // Never trim a viable target into a miss. Also keep any positive
    // correction inside the original future and total reserve limits.
    phaseTrimNs_ = std::clamp(phaseTrimNs_,
        std::min<int64_t>(0, safeLeadNs - rawLeadNs),
        std::min(maxFutureLeadNs_ - rawLeadNs, reserveLimitNs_ - reserveNs_));
    const int64_t leadNs = rawLeadNs + phaseTrimNs_;
    if (leadNs < submitLeadNs_ && leadNs >= -3 * kLeadMarginNs) {
        phaseTrimNs_ = std::min(phaseTrimNs_ + kRaiseNs, 3 * kRaiseNs);
    } else if (leadNs > submitLeadNs_ + 7 * kLeadMarginNs) {
        phaseTrimNs_ = std::max(phaseTrimNs_ - kReleaseNs, -6 * kLeadMarginNs);
    } else if (phaseTrimNs_ > 0 && rawLeadNs >= submitLeadNs_) {
        phaseTrimNs_ = std::max<int64_t>(0, phaseTrimNs_ - kReleaseNs);
    }
    return leadNs;
}

void TwoStepPresentationScheduler::ObserveLead(int64_t leadNs) {
    if (leadNs > maxFutureLeadNs_) {
        expiredRun_ = spareRun_ = 0;
        if (++futureRun_ == kFaultRun) refreshAnchor_ = true;
        return;
    }
    futureRun_ = 0;
    if (leadNs < submitLeadNs_) {
        spareRun_ = 0;
        // The least late output in a sustained run bounds the correction.
        // A single slow IDR must not set the delay for every subsequent frame.
        bestLateLeadNs_ = expiredRun_ == 0 ? leadNs : std::max(bestLateLeadNs_, leadNs);
        if (++expiredRun_ == kFaultRun) {
            ChangeReserve(submitLeadNs_ + kLeadMarginNs - bestLateLeadNs_);
            expiredRun_ = 0;
        }
        return;
    }
    expiredRun_ = 0;
    // Give back reserve gradually, only with consistent headroom.
    if (reserveNs_ > 0 && leadNs >= submitLeadNs_ + 2 * kLeadMarginNs) {
        if (++spareRun_ == kSpareRun) {
            ChangeReserve(-kLeadMarginNs);
            spareRun_ = 0;
        }
    } else {
        spareRun_ = 0;
    }
}

void TwoStepPresentationScheduler::NoteSubmittedPts(int64_t ptsUs) {
    lastSubmittedPtsUs_ = ptsUs;
    hasSubmittedPts_ = true;
}

void TwoStepPresentationScheduler::RecordTargetLead(int64_t targetLeadNs) {
    if (targetLeadNs < kNanosecondsPerMillisecond) {
        // Keep the historical aggregate for comparisons with earlier reports.
        stats_.leadUnder1Ms++;
        if (targetLeadNs < -2 * kNanosecondsPerMillisecond) {
            stats_.leadLateOver2Ms++;
        } else if (targetLeadNs < 0) {
            stats_.leadLateUpTo2Ms++;
        } else if (targetLeadNs < kNanosecondsPerMillisecond / 2) {
            stats_.leadUnder500Us++;
        } else {
            stats_.lead500UsTo1Ms++;
        }
    } else if (targetLeadNs < 2 * kNanosecondsPerMillisecond) {
        stats_.lead1To2Ms++;
    } else if (targetLeadNs < 4 * kNanosecondsPerMillisecond) {
        stats_.lead2To4Ms++;
    } else if (targetLeadNs < 8 * kNanosecondsPerMillisecond) {
        stats_.lead4To8Ms++;
    } else {
        stats_.leadAtLeast8Ms++;
    }
}

void TwoStepPresentationScheduler::NoteRenderAtTimeFallback() {
    stats_.renderAtTimeFallbacks++;
}

void TwoStepPresentationScheduler::ResetStats() {
    stats_ = {};
}

PreparedPresentationPlan TwoStepPresentationScheduler::PlanDecodedFrame(
        int64_t ptsUs, int64_t decodedAtNs) {
    PreparedPresentationPlan plan;
    if (hasSubmittedPts_ && ptsUs <= lastSubmittedPtsUs_) {
        plan.action = PreparedPresentationAction::DROP;
        plan.event = PreparedPresentationEvent::NON_MONOTONIC_PTS;
        stats_.nonMonotonicDrops++;
        DiscardFrame(ptsUs);
        return plan;
    }

    PreparedTarget target;
    if (!TakeTarget(ptsUs, target)) {
        futureRun_ = expiredRun_ = spareRun_ = 0;
        phaseTrimNs_ = 0;
        plan.event = PreparedPresentationEvent::MISSING_TARGET;
        stats_.missingTargets++;
        return plan;
    }

    const int64_t rawLeadNs = target.targetTimeNs - decodedAtNs;
    int64_t targetLeadNs = rawLeadNs;
    if (target.id >= feedbackStartId_ && !refreshAnchor_) {
        targetLeadNs = AdjustOutputLead(rawLeadNs);
        ObserveLead(rawLeadNs);
    }
    const int64_t targetTimeNs = decodedAtNs + targetLeadNs;
    plan.targetLeadNs = targetLeadNs;
    RecordTargetLead(targetLeadNs);
    if (targetLeadNs < submitLeadNs_) {
        plan.event = PreparedPresentationEvent::EXPIRED_TARGET;
        stats_.expiredTargets++;
        NoteSubmittedPts(ptsUs);
        return plan;
    }
    if (targetLeadNs > maxFutureLeadNs_) {
        plan.event = PreparedPresentationEvent::FUTURE_TARGET;
        stats_.futureTargets++;
        NoteSubmittedPts(ptsUs);
        return plan;
    }

    plan.action = PreparedPresentationAction::SCHEDULE;
    plan.targetTimeNs = targetTimeNs;
    stats_.scheduledFrames++;
    NoteSubmittedPts(ptsUs);
    return plan;
}
