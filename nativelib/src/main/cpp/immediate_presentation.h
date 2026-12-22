#pragma once

#include <atomic>
#include <cstdint>

// Configured once per connection. Counts API submissions, not displayed frames.
class ImmediatePresentation {
public:
    void BeginSession(bool enabled) {
        enabled_ = enabled;
        frames_ = 0;
        calls_ = 0;
        fallbacks_ = 0;
    }

    template<typename Clock, typename Submit>
    bool TryTimestamp(bool available, Clock now, Submit submit) {
        frames_.fetch_add(1, std::memory_order_relaxed);
        if (!enabled_.load(std::memory_order_relaxed)) return false;
        const int64_t timestamp = available ? now() : 0;
        if (timestamp > 0) {
            calls_.fetch_add(1, std::memory_order_relaxed);
            if (submit(timestamp)) return true;
        }
        fallbacks_.fetch_add(1, std::memory_order_relaxed);
        return false;
    }

    uint64_t Frames() const { return frames_.load(std::memory_order_relaxed); }
    uint64_t Calls() const { return calls_.load(std::memory_order_relaxed); }
    uint64_t Fallbacks() const { return fallbacks_.load(std::memory_order_relaxed); }

private:
    std::atomic<bool> enabled_{false};
    std::atomic<uint64_t> frames_{0};
    std::atomic<uint64_t> calls_{0};
    std::atomic<uint64_t> fallbacks_{0};
};
