#include "DarwinBridge.h"
#include <libproc.h>
#include <stdio.h>
#include <mach/mach_time.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <uuid/uuid.h>

int hw_pids(int32_t *pids, int capacity, bool own_uid) {
    const int stride = (int)sizeof(pid_t);
    if (capacity < 0 || capacity > INT_MAX / stride) return -1;
    if (own_uid) {
        int bytes = proc_listpids(PROC_UID_ONLY, getuid(), pids, capacity * stride);
        if (bytes < 0 || bytes % stride != 0) return -1;
        return bytes / stride;
    }
    return proc_listallpids(pids, capacity * stride);
}

int hw_process(int32_t pid, HWProcess *result) {
    if (pid <= 1) return 0;
    struct proc_bsdinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)
        || info.pbi_pid != (uint32_t)pid || info.pbi_ppid > INT32_MAX
        || !info.pbi_start_tvsec || info.pbi_start_tvusec >= 1000000)
        return -1;
    uid_t uid = getuid();
    if (!uid || uid != geteuid() || info.pbi_ruid != uid || info.pbi_uid != uid
        || info.pbi_svuid != uid || (info.pbi_flags & PROC_FLAG_SYSTEM)) return 0;
    if (info.pbi_status == SZOMB || (info.pbi_flags & PROC_FLAG_INEXIT)) return -1;
    result->pid = pid;
    result->terminal = info.e_tdev;
    result->parent = (int32_t)info.pbi_ppid;
    result->real_uid = info.pbi_ruid;
    result->effective_uid = info.pbi_uid;
    result->seconds = info.pbi_start_tvsec;
    result->microseconds = info.pbi_start_tvusec;
    _Static_assert(sizeof(result->name) > sizeof(info.pbi_name), "BSD name must fit");
    _Static_assert(sizeof(info.pbi_comm) <= sizeof(info.pbi_name), "BSD command must fit");
    memset(result->name, 0, sizeof(result->name));
    if (info.pbi_name[0]) memcpy(result->name, info.pbi_name, sizeof(info.pbi_name));
    else memcpy(result->name, info.pbi_comm, sizeof(info.pbi_comm));
    return 1;
}

bool hw_usage(int32_t pid, HWUsage *result) {
    struct rusage_info_v2 usage = {0};
    mach_timebase_info_data_t timebase;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0 ||
        mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.denom) return false;
    double seconds_per_tick = (double)timebase.numer / timebase.denom / 1e9;
    result->user_seconds = (double)usage.ri_user_time * seconds_per_tick;
    result->system_seconds = (double)usage.ri_system_time * seconds_per_tick;
    result->footprint = usage.ri_phys_footprint;
    result->disk_bytes_written = usage.ri_diskio_byteswritten;
    result->uuid[0] = 0;
    if (!uuid_is_null(usage.ri_uuid)) uuid_unparse_lower(usage.ri_uuid, result->uuid);
    return true;
}

bool hw_directory(int32_t pid, char *path, int capacity) {
    struct proc_vnodepathinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) != sizeof(info))
        return false;
    const char *cwd = info.pvi_cdir.vip_path;
    size_t length = strnlen(cwd, sizeof(info.pvi_cdir.vip_path));
    if (cwd[0] != '/' || length >= sizeof(info.pvi_cdir.vip_path) || capacity <= 0 || length >= (size_t)capacity)
        return false;
    memcpy(path, cwd, length + 1);
    return true;
}

int hw_resources(int32_t pid, HWResource *resources, int capacity, bool *complete, bool sockets_only) {
    struct proc_fdinfo fds[1024];
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, sizeof(fds));
    if (bytes <= 0 || bytes % (int)sizeof(fds[0]) != 0 || bytes > (int)sizeof(fds)) return -1;
    *complete = bytes < (int)sizeof(fds);
    int count = 0;
    for (int i = 0; i < bytes / (int)sizeof(fds[0]); ++i) {
        if (count >= capacity) { *complete = false; break; }
        int fd = fds[i].proc_fd;
        if (fds[i].proc_fdtype == PROX_FDTYPE_SOCKET) {
            struct socket_fdinfo socket;
            if (proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &socket, sizeof(socket)) != sizeof(socket)) {
                *complete = false;
                continue;
            }
            const struct socket_info *info = &socket.psi;
            if ((info->soi_family == AF_INET || info->soi_family == AF_INET6)
                && info->soi_kind == SOCKINFO_TCP && info->soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN) {
                uint16_t port = ntohs((uint16_t)info->soi_proto.pri_tcp.tcpsi_ini.insi_lport);
                if (port) resources[count++] = (HWResource){.port = port};
            }
        } else if (!sockets_only && fds[i].proc_fdtype == PROX_FDTYPE_VNODE) {
            struct vnode_fdinfo file;
            if (proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEINFO, &file, sizeof(file)) != sizeof(file)) {
                *complete = false;
                continue;
            }
            const struct vinfo_stat *stat = &file.pvi.vi_stat;
            if (!S_ISREG(stat->vst_mode) || stat->vst_nlink != 0) continue;
            if (stat->vst_blocks < 0 || stat->vst_blocks > INT64_MAX / 512 || !stat->vst_ino) {
                *complete = false;
                continue;
            }
            resources[count++] = (HWResource){.device = stat->vst_dev, .inode = stat->vst_ino,
                                               .bytes = stat->vst_blocks * 512};
        }
    }
    return count;
}

bool hw_swap(int64_t *used, int64_t *total) {
    struct xsw_usage usage;
    size_t size = sizeof(usage);
    if (sysctlbyname("vm.swapusage", &usage, &size, NULL, 0) || size != sizeof(usage)
        || usage.xsu_used > INT64_MAX || usage.xsu_total > INT64_MAX) return false;
    *used = (int64_t)usage.xsu_used;
    *total = (int64_t)usage.xsu_total;
    return true;
}

// Orca can start a detached terminal service. Treat this only as a display hint.
bool hw_orca_host(int32_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    return proc_pidpath(pid, path, sizeof(path)) > 0 &&
        strstr(path, "/Library/Application Support/orca/daemon-host/macos/terminal-host-") != NULL;
}

// A terminal host can hold several descriptors for one PTY master. Resolve
// the matching slave device without assuming a fixed Darwin major number.
int hw_terminal_devices(int32_t pid, uint32_t *devices, int capacity) {
    struct proc_fdinfo fds[1024];
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, sizeof(fds));
    if (bytes <= 0 || bytes > (int)sizeof(fds)) return 0;
    int count = 0;
    for (int i = 0; i < bytes / (int)sizeof(fds[0]) && count < capacity; ++i) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_VNODE) continue;
        struct vnode_fdinfowithpath file;
        if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO, &file, sizeof(file)) != sizeof(file)
            || !S_ISCHR(file.pvip.vip_vi.vi_stat.vst_mode)
            || strncmp(file.pvip.vip_path, "/dev/ptmx", sizeof(file.pvip.vip_path))) continue;
        unsigned int index = minor(file.pvip.vip_vi.vi_stat.vst_rdev);
        char path[40];
        snprintf(path, sizeof(path), "/dev/ttys%03u", index);
        struct stat slave;
        if (lstat(path, &slave) || !S_ISCHR(slave.st_mode) || slave.st_uid != getuid()
            || (unsigned int)minor(slave.st_rdev) != index) continue;
        int j = 0;
        while (j < count && devices[j] != (uint32_t)slave.st_rdev) ++j;
        if (j == count) devices[count++] = (uint32_t)slave.st_rdev;
    }
    return count;
}
