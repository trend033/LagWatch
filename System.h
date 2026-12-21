#include <libproc.h>
#include <mach/mach.h>
#include <sys/sysctl.h>

typedef struct {
    int32_t parent;
    uid_t owner;
    uint64_t started, cpu, bytes;
} ProcessReading;

static inline bool readProcess(pid_t pid, ProcessReading *out) {
    struct proc_taskallinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, sizeof(info)) != sizeof(info) &&
        proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info.pbsd, sizeof(info.pbsd)) != sizeof(info.pbsd))
        return false;
    struct proc_bsdinfo b = info.pbsd;
    out->parent = b.pbi_ppid;
    out->owner = b.pbi_uid;
    out->started = b.pbi_start_tvsec * 1000000 + b.pbi_start_tvusec;
    out->cpu = info.ptinfo.pti_total_user + info.ptinfo.pti_total_system;
    struct rusage_info_v2 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0) {
        out->bytes = usage.ri_phys_footprint;
        out->cpu = usage.ri_user_time + usage.ri_system_time;
    } else {
        out->bytes = info.ptinfo.pti_resident_size;
    }
    return true;
}

typedef struct {
    uint32_t user, system, nice, idle;
    int pressure;
    uint64_t swap, used;
} SystemReading;

static inline SystemReading readSystem(void) {
    SystemReading out = {.pressure = -1};
    mach_port_t host = mach_host_self();
    host_cpu_load_info_data_t ticks;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&ticks, &count) == KERN_SUCCESS) {
        out.user = ticks.cpu_ticks[CPU_STATE_USER];
        out.system = ticks.cpu_ticks[CPU_STATE_SYSTEM];
        out.nice = ticks.cpu_ticks[CPU_STATE_NICE];
        out.idle = ticks.cpu_ticks[CPU_STATE_IDLE];
    }
    vm_statistics64_data_t vm;
    count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
        out.used = (vm.internal_page_count + vm.wire_count + vm.compressor_page_count
                    - vm.purgeable_count) * (uint64_t)vm_kernel_page_size;
    }
    mach_port_deallocate(mach_task_self(), host);
    size_t size = sizeof(out.pressure);
    sysctlbyname("kern.memorystatus_vm_pressure_level", &out.pressure, &size, NULL, 0);
    struct xsw_usage swap;
    size = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) == 0) out.swap = swap.xsu_used;
    return out;
}
