// Keep standalone test checks active in release builds too.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "immediate_presentation.h"

#include <cassert>

int main() {
    ImmediatePresentation policy;
    int reads = 0;
    int calls = 0;
    auto clock = [&]() { ++reads; return 123456789LL; };
    auto submit = [&](int64_t ns) {
        assert(ns == 123456789LL);
        return ++calls == 1;
    };

    // A fresh renderer uses plain submission without reading the clock.
    assert(!policy.TryTimestamp(true, clock, submit));
    assert(policy.Frames() == 1 && policy.Calls() == 0 && policy.Fallbacks() == 0);
    assert(reads == 0 && calls == 0);

    policy.BeginSession(true);
    assert(policy.TryTimestamp(true, clock, submit));
    assert(policy.Frames() == 1 && policy.Calls() == 1 && policy.Fallbacks() == 0);
    assert(!policy.TryTimestamp(true, clock, submit)); // codec error
    assert(!policy.TryTimestamp(false, clock, submit)); // symbol unavailable
    assert(!policy.TryTimestamp(true, [] { return 0; }, submit));
    assert(!policy.TryTimestamp(true, [] { return -1; }, submit));
    assert(reads == 2 && calls == 2);
    assert(policy.Frames() == 5 && policy.Calls() == 2 && policy.Fallbacks() == 4);

    policy.BeginSession(false);
    assert(!policy.TryTimestamp(true, clock, submit));
    assert(policy.Frames() == 1 && policy.Calls() == 0 && policy.Fallbacks() == 0);
    assert(reads == 2 && calls == 2);
}
