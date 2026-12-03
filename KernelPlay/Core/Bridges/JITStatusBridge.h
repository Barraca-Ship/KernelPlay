#ifndef JITStatusBridge_h
#define JITStatusBridge_h

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Returns the raw CS_OPS_STATUS flags from the Darwin kernel for the current PID.
uint32_t kp_get_csops_flags(void);

/// Returns true when the CS_DEBUGGED (0x10000000) flag is active, meaning JIT pages can be mapped/executed.
bool kp_is_jit_enabled(void);

/// Returns current process physical memory footprint (Jetsam accounting) in bytes via task_vm_info.
uint64_t kp_get_process_memory_footprint(void);

#ifdef __cplusplus
}
#endif

#endif /* JITStatusBridge_h */
