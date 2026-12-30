#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    int32_t pid, parent;
    uint32_t real_uid, effective_uid, terminal;
    uint64_t seconds, microseconds;
    char name[64];
} HWProcess;

typedef struct {
    uint64_t footprint, disk_bytes_written;
    double user_seconds, system_seconds;
    char uuid[37];
} HWUsage;

typedef struct {
    uint32_t device;
    uint64_t inode;
    int64_t bytes;
    uint16_t port;
} HWResource;

int hw_pids(int32_t *pids, int capacity, bool own_uid);
// 1 = eligible, 0 = excluded, -1 = unreadable.
int hw_process(int32_t pid, HWProcess *result);
bool hw_usage(int32_t pid, HWUsage *result);
bool hw_directory(int32_t pid, char *path, int capacity);
int hw_resources(int32_t pid, HWResource *resources, int capacity, bool *complete, bool sockets_only);
bool hw_swap(int64_t *used, int64_t *total);
// Reads terminal metadata only. No file or terminal contents are opened.
int hw_terminal_devices(int32_t pid, uint32_t *devices, int capacity);
bool hw_orca_host(int32_t pid);
