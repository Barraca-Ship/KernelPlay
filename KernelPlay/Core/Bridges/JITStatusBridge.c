#include "JITStatusBridge.h"

#include <mach/mach.h>
#include <mach/task_info.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif

#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000u
#endif

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

uint32_t kp_get_csops_flags(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        return flags;
    }
    return 0;
}

bool kp_is_jit_enabled(void) {
    const uint32_t flags = kp_get_csops_flags();
    return (flags & CS_DEBUGGED) != 0;
}

uint64_t kp_get_process_memory_footprint(void) {
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    const kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count);
    if (kr == KERN_SUCCESS) {
        return (uint64_t)vmInfo.phys_footprint;
    }
    return 0;
}
