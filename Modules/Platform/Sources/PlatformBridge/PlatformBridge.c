#include "PlatformBridge.h"
#include <libproc.h>
#include <mach/mach.h>
#include <sys/resource.h>
#include <unistd.h>

bool highwater_self_cost(highwater_cost *cost) {
    struct rusage_info_v2 usage = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0)
        return false;
    cost->footprint = usage.ri_phys_footprint;
    cost->written = usage.ri_diskio_byteswritten;
    cost->wakeups = usage.ri_pkg_idle_wkups;
    return true;
}

bool highwater_host_ticks(highwater_ticks *ticks) {
    host_cpu_load_info_data_t load = {0};
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&load, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS || count != HOST_CPU_LOAD_INFO_COUNT) return false;
    *ticks = (highwater_ticks){load.cpu_ticks[CPU_STATE_USER], load.cpu_ticks[CPU_STATE_SYSTEM],
                               load.cpu_ticks[CPU_STATE_NICE], load.cpu_ticks[CPU_STATE_IDLE]};
    return true;
}

bool highwater_memory_used(int64_t *bytes) {
    vm_statistics64_data_t vm = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS || count < HOST_VM_INFO64_REV1_COUNT) return false;
    // Approximate non-reclaimable physical memory. Exclude file cache and purgeable pages.
    int64_t pages = (int64_t)vm.active_count + vm.inactive_count + vm.speculative_count
        + vm.wire_count + vm.compressor_page_count - vm.external_page_count - vm.purgeable_count;
    if (pages <= 0) return false;
    *bytes = pages * vm_page_size;
    return true;
}
