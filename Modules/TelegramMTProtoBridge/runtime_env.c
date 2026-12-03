#if !defined(_WIN32)
#include <stdlib.h>

// Must run before Go's runtime.schedinit reads GODEBUG so asynchronous preemption (SIGURG)
// never interrupts DolphiniOS / MeloVertex JIT signal handlers on iPhone.
__attribute__((constructor(101)))
static void kp_tg_preinit_runtime_env(void) {
    setenv("GODEBUG", "asyncpreemptoff=1", 0);
}
#endif
