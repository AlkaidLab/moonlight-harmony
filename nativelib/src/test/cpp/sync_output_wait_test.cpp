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
    assert(QueryTimeoutUs(false, 100, 100) == 1000);
    assert(QueryTimeoutUs(false, 100, 131) == 1000);
    assert(QueryTimeoutUs(false, 100, 132) == 0);
    assert(QueryTimeoutUs(true, 100, 101) == 0);

    assert(RetryDelayUs(0, 15, false) == 2000);
    assert(RetryDelayUs(0, 15, true) == 1000);
    assert(RetryDelayUs(1000, 150, false) == 850);
    assert(RetryDelayUs(1000, 150, true) == 0);
    assert(RetryDelayUs(1000, 1000, false) == 0);
    assert(RetryDelayUs(1000, 1200, false) == 0);
}
