// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstdint>

// Owned by the decoder. The control thread only publishes metadata snapshots.
class HdrMetadataWriteState {
public:
    static constexpr unsigned MaxAttempts = 3;

    bool ShouldWrite(std::uint64_t revision) const {
        return revision != revision_ || (!applied_ && failures_ < MaxAttempts);
    }

    void RecordResult(std::uint64_t revision, bool success) {
        if (revision != revision_) {
            revision_ = revision;
            failures_ = 0;
        }
        applied_ = success;
        if (!success) {
            ++failures_;
        }
    }

private:
    std::uint64_t revision_ = 0;
    unsigned failures_ = 0;
    bool applied_ = false;
};
