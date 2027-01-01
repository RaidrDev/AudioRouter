#ifndef AR_REALTIME_ATOMICS_H
#define AR_REALTIME_ATOMICS_H

#include <stdint.h>

// Lock-free 32-bit cells shared between the UI and the real-time audio thread.
// Swift's `Synchronization` module needs macOS 15, and AudioRouter supports 14.4.

static inline uint32_t ar_atomic_load_u32(const uint32_t *_Nonnull cell) {
    return __atomic_load_n(cell, __ATOMIC_RELAXED);
}

static inline void ar_atomic_store_u32(uint32_t *_Nonnull cell, uint32_t value) {
    __atomic_store_n(cell, value, __ATOMIC_RELAXED);
}

static inline void ar_atomic_add_u32(uint32_t *_Nonnull cell, uint32_t value) {
    __atomic_fetch_add(cell, value, __ATOMIC_RELAXED);
}

// Hands over whatever memory goes with the value: all that one side wrote before its exchange is
// there for the other after its own.
static inline uint32_t ar_atomic_exchange_u32(uint32_t *_Nonnull cell, uint32_t value) {
    return __atomic_exchange_n(cell, value, __ATOMIC_ACQ_REL);
}

#endif
