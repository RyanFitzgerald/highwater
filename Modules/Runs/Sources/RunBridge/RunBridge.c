#include "RunBridge.h"
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/proc.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int bsd(pid_t pid, struct proc_bsdinfo *info) {
    errno = 0;
    int size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info));
    if (size <= 0 && errno == ESRCH) return 0;
    if (size != sizeof(*info) || info->pbi_pid != (uint32_t)pid ||
        !info->pbi_start_tvsec || info->pbi_start_tvusec >= 1000000) return -1;
    if (info->pbi_status == SZOMB) return 0;
    uid_t uid = getuid();
    if (!uid || uid != geteuid() || uid != info->pbi_uid || uid != info->pbi_ruid ||
        uid != info->pbi_svuid || (info->pbi_flags & (PROC_FLAG_SYSTEM | PROC_FLAG_PSUGID | PROC_FLAG_INEXIT))) return -1;
    return 1;
}

int hw_run_inspect(pid_t pid, bool directory, HWRunIdentity *out) {
    if (pid <= 1 || pid == getpid()) return -1;
    struct proc_bsdinfo first, last;
    int result = bsd(pid, &first);
    if (result != 1) return result;
    struct rusage_info_v0 before, after;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&before)) return -1;
    if (directory) {
        struct proc_vnodepathinfo paths;
        if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, sizeof(paths)) != sizeof(paths)) return -1;
        if (paths.pvi_cdir.vip_path[0] != '/' ||
            strnlen(paths.pvi_cdir.vip_path, MAXPATHLEN) >= MAXPATHLEN) return -1;
        strlcpy(out->cwd, paths.pvi_cdir.vip_path, sizeof(out->cwd));
    }
    int len = proc_pidpath(pid, out->image, sizeof(out->image));
    if (len <= 0 || len >= sizeof(out->image) || out->image[0] != '/') return -1;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&after) ||
        memcmp(before.ri_uuid, after.ri_uuid, sizeof(after.ri_uuid)) ||
        bsd(pid, &last) != 1 || first.pbi_start_tvsec != last.pbi_start_tvsec ||
        first.pbi_start_tvusec != last.pbi_start_tvusec || first.pbi_ppid != last.pbi_ppid) return -1;
    out->seconds = last.pbi_start_tvsec;
    out->micros = last.pbi_start_tvusec;
    out->parent = last.pbi_ppid;
    memcpy(out->uuid, after.ri_uuid, sizeof(out->uuid));
    return 1;
}

// The production directory is a direct child of /private/tmp. No user-controlled
// component precedes it. Reject a link, loose permissions, or another owner.
static bool endpoint(const char *dir, struct sockaddr_un *addr, bool create) {
    memset(addr, 0, sizeof(*addr));
    addr->sun_len = sizeof(*addr);
    addr->sun_family = AF_UNIX;
    int n = snprintf(addr->sun_path, sizeof(addr->sun_path), "%s/run.sock", dir);
    if (n < 0 || n >= sizeof(addr->sun_path)) return false;
    if (create && mkdir(dir, 0700) && errno != EEXIST) return false;
    struct stat st;
    return !lstat(dir, &st) && S_ISDIR(st.st_mode) && st.st_uid == getuid() &&
        (st.st_mode & 0777) == 0700 && getuid() == geteuid();
}

static bool safe_socket(const char *path) {
    struct stat st;
    return !lstat(path, &st) && S_ISSOCK(st.st_mode) && st.st_uid == getuid() &&
        (st.st_mode & 0777) == 0600;
}

static int configure(int fd) {
    int yes = 1;
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes))) {
        close(fd);
        return -1;
    }
    return fd;
}

int hw_run_listen(const char *directory, int *lock) {
    struct sockaddr_un addr;
    if (!endpoint(directory, &addr, true)) return -1;
    int dir = open(directory, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return -1;
    int guard = openat(dir, "service.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    close(dir);
    if (guard < 0) return -1;
    struct stat st;
    if (fstat(guard, &st) || !S_ISREG(st.st_mode) || st.st_uid != getuid() ||
        st.st_nlink != 1 || (st.st_mode & 0777) != 0600 || flock(guard, LOCK_EX | LOCK_NB)) goto fail;
    if (!lstat(addr.sun_path, &st)) {
        if (!safe_socket(addr.sun_path) || unlink(addr.sun_path)) goto fail;
    } else if (errno != ENOENT) goto fail;
    int fd = configure(socket(AF_UNIX, SOCK_STREAM, 0));
    if (fd < 0) goto fail;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr))) { close(fd); goto fail; }
    if (chmod(addr.sun_path, 0600) || !safe_socket(addr.sun_path) || listen(fd, 16)) {
        close(fd);
        unlink(addr.sun_path);
        goto fail;
    }
    *lock = guard;
    return fd;
fail:
    close(guard);
    return -1;
}

void hw_run_cleanup(const char *directory, int lock) {
    struct sockaddr_un addr;
    if (endpoint(directory, &addr, false) && safe_socket(addr.sun_path)) unlink(addr.sun_path);
    close(lock);
}

static bool ready(int fd, short events, uint64_t deadline) {
    struct pollfd p = {fd, events, 0};
    for (;;) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now >= deadline) return false;
        int result = poll(&p, 1, (int)((deadline - now) / 1000000));
        if (result < 0 && errno == EINTR) continue;
        return result > 0 && (p.revents & events);
    }
}

pid_t hw_run_peer(int fd) {
    uid_t uid;
    gid_t gid;
    pid_t pid;
    socklen_t len = sizeof(pid);
    if (getpeereid(fd, &uid, &gid) || uid != getuid() || uid != geteuid() ||
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) || len != sizeof(pid) || pid <= 1) return -1;
    return pid;
}

int hw_run_connect(const char *directory, uint64_t deadline) {
    struct sockaddr_un addr;
    if (!endpoint(directory, &addr, false) || !safe_socket(addr.sun_path)) return -1;
    int fd = configure(socket(AF_UNIX, SOCK_STREAM, 0));
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr))) {
        int error;
        socklen_t len = sizeof(error);
        if (errno != EINPROGRESS || !ready(fd, POLLOUT, deadline) ||
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) || error) goto fail;
    }
    if (hw_run_peer(fd) > 1) return fd;
fail:
    close(fd);
    return -1;
}

int hw_run_accept(int listener) {
    return configure(accept(listener, NULL, NULL));
}

// The length prefix and body share one absolute deadline, even with short I/O.
static bool transfer(int fd, void *buf, size_t size, bool sending, uint64_t deadline) {
    size_t offset = 0;
    while (offset < size) {
        if (!ready(fd, sending ? POLLOUT : POLLIN, deadline)) return false;
        char *p = (char *)buf + offset;
        ssize_t n = sending ? write(fd, p, size - offset) : read(fd, p, size - offset);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n <= 0) return false;
        offset += n;
    }
    return true;
}

int hw_run_read(int fd, void *bytes, size_t capacity, uint64_t deadline) {
    uint32_t len;
    if (!transfer(fd, &len, sizeof(len), false, deadline)) return -1;
    len = ntohl(len);
    if (!len || len > capacity || len > 16384) return -1;
    return transfer(fd, bytes, len, false, deadline) ? (int)len : -1;
}

bool hw_run_write(int fd, const void *bytes, size_t count, uint64_t deadline) {
    if (!count || count > 16384) return false;
    uint32_t len = htonl((uint32_t)count);
    return transfer(fd, &len, sizeof(len), true, deadline) &&
        transfer(fd, (void *)bytes, count, true, deadline);
}
