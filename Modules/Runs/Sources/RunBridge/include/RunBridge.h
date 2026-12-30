#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <sys/types.h>
#include <sys/param.h>
#include <libproc.h>

typedef struct {
    uint64_t seconds, micros;
    pid_t parent;
    char image[PROC_PIDPATHINFO_MAXSIZE];
    char cwd[MAXPATHLEN];
    unsigned char uuid[16];
} HWRunIdentity;

// 1 = verified same-user process, 0 = exited, -1 = no reliable reading.
int hw_run_inspect(pid_t pid, bool directory, HWRunIdentity *out);

int hw_run_listen(const char *directory, int *lock);
void hw_run_cleanup(const char *directory, int lock);
int hw_run_connect(const char *directory, uint64_t deadline);
int hw_run_accept(int listener);
pid_t hw_run_peer(int fd);
int hw_run_read(int fd, void *bytes, size_t capacity, uint64_t deadline);
bool hw_run_write(int fd, const void *bytes, size_t count, uint64_t deadline);
