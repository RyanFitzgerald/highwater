// External, read-only monitor for the app and up to seven resident helpers.
#include <errno.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

enum { MAX_PID_COUNT = 8, MAX_SECONDS = 7200, MAX_FDS = 4096 };
static const double MiB = 1048576.0;
static double seconds_per_tick;

struct counters {
    double cpu, package_wakes, interrupt_wakes, writes;
    int threads, descriptors;
};
struct series {
    int pid;
    struct rusage_info_v2 initial;
    struct counters first, last;
    double footprint[MAX_SECONDS + 1];
};
static struct series sources[MAX_PID_COUNT + 1];

static int number(const char *s, int limit) {
    char *end;
    long n = strtol(s, &end, 10);
    if (*s && !*end && n > 0 && n <= limit) return (int)n;
    fprintf(stderr, "Expected an integer from 1 to %d. Use --full for runs over 60 s.\n", limit);
    exit(2);
}

static int read_identity(int pid, struct proc_bsdinfo *info) {
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info)) == sizeof(*info)
        && info->pbi_uid == getuid() && info->pbi_ruid == getuid();
}

static void sample(struct series *s, int index, int end) {
    struct proc_bsdinfo before, after;
    struct rusage_info_v2 u;
    int pid = s->pid;
    if (!read_identity(pid, &before)
        || proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&u) != 0
        || !read_identity(pid, &after)
        || before.pbi_start_tvsec != after.pbi_start_tvsec
        || before.pbi_start_tvusec != after.pbi_start_tvusec
        || (index && (s->initial.ri_proc_start_abstime != u.ri_proc_start_abstime
            || memcmp(u.ri_uuid, s->initial.ri_uuid, sizeof(u.ri_uuid))))) {
        fprintf(stderr, "PID %d unavailable or changed. Discard the run.\n", pid);
        exit(1);
    }
    if (!index) s->initial = u;
    s->footprint[index] = u.ri_phys_footprint / MiB;
    if (index && index != end) return;
    struct proc_taskinfo tasks;
    struct proc_fdinfo descriptors[MAX_FDS];
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, descriptors, sizeof(descriptors));
    struct counters c = {
        .cpu = ((double)u.ri_user_time + (double)u.ri_system_time) * seconds_per_tick,
        .package_wakes = u.ri_pkg_idle_wkups, .interrupt_wakes = u.ri_interrupt_wkups,
        .writes = u.ri_diskio_byteswritten / MiB,
        .threads = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &tasks, sizeof(tasks)) == sizeof(tasks)
            ? tasks.pti_threadnum : -1,
        .descriptors = bytes > 0 && bytes < (int)sizeof(descriptors)
            ? (int)(bytes / sizeof(descriptors[0])) : -1
    };
    if (!index) s->first = c;
    else s->last = c;
}

static int compare(const void *left, const void *right) {
    double l = *(const double *)left, r = *(const double *)right;
    return (l > r) - (l < r);
}

static double median(const double *values, int count) {
    double copy[MAX_SECONDS + 1];
    memcpy(copy, values, sizeof(double) * count);
    qsort(copy, count, sizeof(double), compare);
    return (copy[count / 2] + copy[(count - 1) / 2]) / 2;
}

static void report(struct series *s, int n, double elapsed) {
    struct counters a = s->first, b = s->last;
    if (b.cpu < a.cpu || b.writes < a.writes || b.package_wakes < a.package_wakes
        || b.interrupt_wakes < a.interrupt_wakes) {
        fprintf(stderr, "Counter reset. Discard the run.\n");
        exit(1);
    }
    printf("%s", s->pid ? "process" : "combined");
    if (s->pid) printf(" pid=%d", s->pid);
    printf(" mean_cpu_pct=%.4f package_idle_wakeups_s=%.4f interrupt_wakeups_s=%.4f writes_MiB=%.4f",
           100 * (b.cpu - a.cpu) / elapsed, (b.package_wakes - a.package_wakes) / elapsed,
           (b.interrupt_wakes - a.interrupt_wakes) / elapsed, b.writes - a.writes);
    if (s->pid) printf(" threads=%d..%d fds=%d..%d", a.threads, b.threads, a.descriptors, b.descriptors);
    double *values = s->footprint;
    if (n == MAX_SECONDS + 1)
        printf(" first_10min_median_MiB=%.3f last_10min_median_MiB=%.3f",
               median(values, 600), median(values + n - 600, 600));
    printf(" median_MiB=%.3f", median(values, n));
    qsort(values, n, sizeof(double), compare);
    printf(" p95_MiB=%.3f peak_MiB=%.3f\n", values[(95 * n + 99) / 100 - 1], values[n - 1]);
}

int main(int argc, char **argv) {
    int full = argc > 1 && strcmp(argv[1], "--full") == 0;
    int count = argc - 2 - full;
    if (count < 1 || count > MAX_PID_COUNT) {
        fprintf(stderr, "usage: measure [--full] SECONDS APP_PID [HELPER_PID ...]\n");
        return 2;
    }
    int duration = number(argv[1 + full], full ? MAX_SECONDS : 60);
    for (int i = 0; i < count; ++i) {
        sources[i].pid = number(argv[i + 2 + full], INT_MAX);
        for (int j = 0; j < i; ++j) {
            if (sources[i].pid == sources[j].pid) {
                fprintf(stderr, "Duplicate PID.\n");
                return 2;
            }
        }
    }
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0) return 1;
    seconds_per_tick = (double)tb.numer / tb.denom / 1e9;
    char model[128] = "unknown", os[64] = "unknown";
    size_t m = sizeof(model), o = sizeof(os), r = sizeof(uint64_t);
    uint64_t memory = 0;
    sysctlbyname("machdep.cpu.brand_string", model, &m, NULL, 0);
    sysctlbyname("kern.osproductversion", os, &o, NULL, 0);
    sysctlbyname("hw.memsize", &memory, &r, NULL, 0);
    printf("chip=%s macOS=%s RAM_GiB=%.1f system_process_count_estimate=%d monitored=%d\n",
           model, os, memory / MiB / 1024, proc_listallpids(NULL, 0), count);
    fflush(stdout);
    double start = mach_continuous_time() * seconds_per_tick;
    struct series *total = &sources[count];
    for (int tick = 0; tick <= duration; ++tick) {
        double delay = start + tick - mach_continuous_time() * seconds_per_tick;
        if (delay > 0) {
            struct timespec wait = { (time_t)delay, (long)(fmod(delay, 1) * 1e9) };
            while (nanosleep(&wait, &wait) && errno == EINTR) {}
        }
        if (mach_continuous_time() * seconds_per_tick - start - tick > 0.5) {
            fprintf(stderr, "Missed sampling deadline. Discard the run.\n");
            return 1;
        }
        for (int i = 0; i < count; ++i) {
            sample(&sources[i], tick, duration);
            total->footprint[tick] += sources[i].footprint[tick];
        }
    }
    double elapsed = mach_continuous_time() * seconds_per_tick - start;
    printf("elapsed_s=%.4f samples=%d\n", elapsed, duration + 1);
    for (int i = 0; i < count; ++i) {
        struct series *s = &sources[i];
        total->last.cpu += s->last.cpu - s->first.cpu;
        total->last.writes += s->last.writes - s->first.writes;
        total->last.package_wakes += s->last.package_wakes - s->first.package_wakes;
        total->last.interrupt_wakes += s->last.interrupt_wakes - s->first.interrupt_wakes;
        report(s, duration + 1, elapsed);
    }
    report(total, duration + 1, elapsed);
    return 0;
}
