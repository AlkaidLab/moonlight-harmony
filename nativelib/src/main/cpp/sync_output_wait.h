#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>

namespace SyncOutputWait {
// Limit short polling to recent input. Decoder drops or a flush can leave an
// unmatched timestamp in the ring indefinitely.
constexpr int64_t kRecentInputMs = 32;
constexpr int64_t kQueryUs = 1000;
// While a fresh input is decoding, let the codec signal readiness instead
// of crossing the codec boundary once per millisecond. Never extend an
// early-returning driver's software retry interval.
constexpr int64_t kDecodeQueryUs = 3000;
// Return to short waits near the usual decode completion time.
constexpr int64_t kFreshInputMs = 5;

constexpr int64_t QueryTimeoutUs(bool queued, int64_t newestInputMs, int64_t nowMs) {
    if (queued || newestInputMs <= 0 || nowMs < newestInputMs) return 0;
    const int64_t ageMs = nowMs - newestInputMs;
    if (ageMs >= kRecentInputMs) return 0;
    return ageMs < kFreshInputMs ? kDecodeQueryUs : kQueryUs;
}

constexpr bool Is120Fps(double fps) {
    return fps >= 119.0 && fps <= 121.0;
}

// At 120 fps, let the codec wake on output instead of making several short
// queries near the first frame boundary. Keep software retries capped at 1 ms
// and never block a query when input is queued.
constexpr int64_t CoalescedQueryUs(bool queued, int64_t newestInputMs, int64_t nowMs) {
    const auto normalUs = QueryTimeoutUs(queued, newestInputMs, nowMs);
    if (normalUs == 0) return 0;
    constexpr int64_t frameMs = 1000 / 120;
    constexpr int64_t maxQueryUs = 5500;
    return nowMs - newestInputMs < frameMs ? maxQueryUs : normalUs;
}

// Some codecs return TRY_AGAIN_LATER early. Back off only for the remainder
// of the query budget, and retry queued input immediately after a timed query.
constexpr int64_t RetryDelayUs(int64_t timeoutUs, int64_t elapsedUs, bool queued) {
    if (timeoutUs == 0) return queued ? 1000 : 2000;
    const int64_t retryUs = timeoutUs < kQueryUs ? timeoutUs : kQueryUs;
    return queued || elapsedUs >= retryUs ? 0 : retryUs - elapsedUs;
}

// Leave room for one normal decode plus IDR turnaround. Bound the time
// spent skipping input even if the decoder reported a very old frame.
constexpr int64_t DrainMs(int64_t lagMs) {
    constexpr int64_t keepMs = 12;
    constexpr int64_t limitMs = 48;
    if (lagMs <= keepMs) return 0;
    return lagMs - keepMs < limitMs ? lagMs - keepMs : limitMs;
}

// After losing a queued reference, preserve the next independent chain.
// The caller owns the queue lock and releases each discarded PTS target.
template<class Queue, class FrameType, class Discard>
uint64_t DiscardDependents(Queue& queue, FrameType keyframe, Discard discard) {
    uint64_t count = 0;
    while (!queue.empty() && queue.front().frameType != keyframe) {
        discard(queue.front());
        queue.pop();
        ++count;
    }
    return count;
}

// One output thread proposes a drain. Keyframes invalidate even a proposal
// whose last slow output is already being presented. Only rare transitions
// take this lock.
class DrainControl {
public:
    uint64_t Generation() const { return generation_.load(std::memory_order_relaxed); }

    void Cancel() {
        std::lock_guard<std::mutex> lock(mutex_);
        ResetLocked();
    }

    bool TryStart(uint64_t generation, int64_t untilMs) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (generation != Generation() || untilMs_.load(std::memory_order_relaxed) != 0) return false;
        skipped_ = false;
        untilMs_.store(untilMs, std::memory_order_release);
        return true;
    }

    int64_t Deadline() const {
        const auto value = untilMs_.load(std::memory_order_acquire);
        return value > 0 ? value : 0;
    }

    bool IdrRequested() const { return untilMs_.load(std::memory_order_acquire) == kIdrRequested; }

    // Only called for a live drain. Serialize the first skipped picture with
    // expiry so a stalled input cannot leave an unreported reference gap.
    bool SkipPredictive(int64_t nowMs, std::atomic<bool>& recovering) {
        std::lock_guard<std::mutex> lock(mutex_);
        const auto deadline = Deadline();
        if (!deadline) return false;
        if (nowMs < deadline && !recovering.load()) {
            skipped_ = true;
            return true;
        }
        // Input won the race. Only a broken chain needs an L3 request.
        if (skipped_) recovering.store(true);
        ResetLocked();
        return false;
    }

    // Output can claim the deadline without another input callback. Publish
    // recovery before dropping the deadline, under the same lock as Cancel.
    // The caller signals the host after releasing the lock.
    bool TryExpire(int64_t nowMs, std::atomic<bool>& recovering, std::atomic<int64_t>& startMs) {
        std::lock_guard<std::mutex> lock(mutex_);
        const auto deadline = Deadline();
        if (!deadline || nowMs < deadline) return false;
        if (!skipped_) {
            ResetLocked();
            return false;
        }
        startMs.store(nowMs);
        recovering.store(true);
        untilMs_.store(kIdrRequested, std::memory_order_release);
        return true;
    }

private:
    void ResetLocked() {
        generation_.fetch_add(1, std::memory_order_relaxed);
        untilMs_.store(0, std::memory_order_release);
    }

    static constexpr int64_t kIdrRequested = -1;
    bool skipped_ = false;
    std::mutex mutex_;
    std::atomic<uint64_t> generation_{0};
    std::atomic<int64_t> untilMs_{0};
};

// A fast decoder can still stay several frames behind the input for seconds.
// Only the synchronous output thread owns this state. Leave short bursts and
// the existing critical-latency recovery path alone.
class BacklogWatch {
public:
    bool ObserveAndStart(int64_t nowMs, int64_t enqueueMs, double fps, bool recovering,
                         uint64_t generation, DrainControl& drain) {
        if (!Is120Fps(fps) || recovering || enqueueMs <= 0 || nowMs < enqueueMs) {
            slow_ = healthy_ = 0;
            return false;
        }
        const int64_t elapsed = nowMs - enqueueMs;
        // Three 120 Hz frame intervals. Require a full second of healthy
        // output before granting another two attempts.
        if (elapsed <= kMaxLagMs) {
            slow_ = 0;
            if (healthy_ < kHealthyFrames) {
                ++healthy_;
                if (healthy_ == kHealthyFrames) attempts_ = 0;
            }
            return false;
        }
        healthy_ = 0;
        if (attempts_ >= kMaxAttempts || (lastMs_ && nowMs - lastMs_ < kCooldownMs)) {
            slow_ = 0;
            return false;
        }
        // Slow frames must belong to one reference chain. Keep the cooldown
        // and attempt budget across keyframes, including recovery IDRs.
        if (generation != slowGeneration_) {
            slowGeneration_ = generation;
            slow_ = 0;
        }
        if (++slow_ < kSlowFrames) return false;
        slow_ = 0;
        // Check the input generation under the publication lock. A stale
        // output must not consume a recovery attempt or start the cooldown.
        if (!drain.TryStart(generation, nowMs + DrainMs(elapsed))) return false;
        lastMs_ = nowMs;
        ++attempts_;
        return true;
    }

private:
    static constexpr int64_t kMaxLagMs = 25;
    static constexpr int64_t kCooldownMs = 10000;
    static constexpr unsigned kSlowFrames = 60; // half a second at 120 fps
    static constexpr unsigned kHealthyFrames = 120;
    static constexpr unsigned kMaxAttempts = 2;

    uint64_t slowGeneration_ = 0;
    unsigned slow_ = 0;
    unsigned healthy_ = 0;
    unsigned attempts_ = 0;
    int64_t lastMs_ = 0;
};
} // namespace SyncOutputWait
