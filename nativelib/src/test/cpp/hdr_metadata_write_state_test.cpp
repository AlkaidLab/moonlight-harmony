// SPDX-License-Identifier: GPL-3.0-or-later
#include "hdr_metadata_write_state.h"
#include <cassert>

int main() {
    HdrMetadataWriteState state;
    // Revision zero is a real initial fallback, not a successful write.
    assert(state.ShouldWrite(0));
    state.RecordResult(0, false);
    assert(state.ShouldWrite(0));
    state.RecordResult(0, true);
    assert(!state.ShouldWrite(0));

    for (unsigned i = 0; i < HdrMetadataWriteState::MaxAttempts; ++i) {
        assert(state.ShouldWrite(1));
        state.RecordResult(1, false);
    }
    assert(!state.ShouldWrite(1));
    assert(state.ShouldWrite(2));
    state.RecordResult(2, false);
    assert(state.ShouldWrite(2));
    assert(state.ShouldWrite(3));
    // A later control update cannot be acknowledged by an older write.
    state.RecordResult(2, true);
    assert(state.ShouldWrite(3));
    state.RecordResult(3, true);
    assert(!state.ShouldWrite(3));

    state = {};
    assert(state.ShouldWrite(3));
}
