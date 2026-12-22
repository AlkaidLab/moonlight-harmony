#pragma once

#include <cstdint>

namespace SyncOutputWait {
// Limit short polling to recent input. Decoder drops or a flush can leave an
// unmatched timestamp in the ring indefinitely.
constexpr int64_t kRecentInputMs = 32;
constexpr int64_t kQueryUs = 1000;

constexpr int64_t QueryTimeoutUs(bool queued, int64_t newestInputMs, int64_t nowMs) {
    return !queued && newestInputMs > 0 && nowMs >= newestInputMs &&
        nowMs - newestInputMs < kRecentInputMs ? kQueryUs : 0;
}

// Some codecs return TRY_AGAIN_LATER early. Back off only for the remainder
// of the query budget, and retry queued input immediately after a timed query.
constexpr int64_t RetryDelayUs(int64_t timeoutUs, int64_t elapsedUs, bool queued) {
    if (timeoutUs == 0) return queued ? 1000 : 2000;
    return queued || elapsedUs >= timeoutUs ? 0 : timeoutUs - elapsedUs;
}
} // namespace SyncOutputWait
