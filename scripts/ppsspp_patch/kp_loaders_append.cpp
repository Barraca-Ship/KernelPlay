
// ---- KernelPlay CloudStream injection (appended by scripts/build_ppsspp_ios.sh) ----
namespace kp_ppsspp {
static CSStreamVTable g_kpStreamVTable{};
static std::mutex g_kpStreamMutex;
CSStreamVTable *ActiveStreamVTable() { return &g_kpStreamVTable; }
std::mutex &ActiveStreamMutex() { return g_kpStreamMutex; }
}  // namespace kp_ppsspp

// Called by KernelCoreLibretro (via dlsym) before retro_load_game. Passing
// nullptr clears the stream. Copies the struct; the host keeps the context alive
// until retro_unload_game returns.
extern "C" __attribute__((visibility("default"))) void kp_ppsspp_set_stream_vtable(const CSStreamVTable *vtable) {
	std::lock_guard<std::mutex> guard(kp_ppsspp::g_kpStreamMutex);
	if (vtable) {
		kp_ppsspp::g_kpStreamVTable = *vtable;
	} else {
		kp_ppsspp::g_kpStreamVTable = CSStreamVTable{};
	}
}
