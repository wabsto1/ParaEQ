#ifndef CATOMICS_H
#define CATOMICS_H

#include <stdint.h>

// The two operations Mailbox.swift needs. Swift's own Synchronization module
// requires macOS 15; ParaEQ supports 14.4.

static inline int32_t catomics_load(const int32_t *_Nonnull p) {
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
}

static inline int32_t catomics_exchange(int32_t *_Nonnull p, int32_t value) {
    return __atomic_exchange_n(p, value, __ATOMIC_ACQ_REL);
}

#endif
