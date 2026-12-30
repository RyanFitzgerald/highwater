#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint64_t footprint, written, wakeups;
} highwater_cost;
typedef struct {
    uint32_t user, system, nice, idle;
} highwater_ticks;
bool highwater_self_cost(highwater_cost *cost);
bool highwater_host_ticks(highwater_ticks *ticks);
bool highwater_memory_used(int64_t *bytes);
