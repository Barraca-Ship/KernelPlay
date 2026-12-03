#include "include/kernel_telegram_bridge.h"

extern int32_t kp_tg_go_init(
    int32_t api_id,
    char* api_hash,
    void* load_fn,
    void* store_fn,
    void* free_fn,
    void* cb_ctx
);
extern void kp_tg_go_free_string(char* str);
extern char* kp_tg_go_auth_status_json(void);
extern char* kp_tg_go_auth_start_phone(char* phone);
extern char* kp_tg_go_auth_submit_code(char* phone, char* code, char* phone_code_hash);
extern char* kp_tg_go_auth_submit_password(char* password);
extern char* kp_tg_go_auth_poll_qr(void);
extern int32_t kp_tg_go_auth_logout(void);
extern char* kp_tg_go_get_channels_json(void);
extern char* kp_tg_go_scan_channel_json(int64_t channel_id, int32_t max_messages);
extern int32_t kp_tg_go_register_virtual_file(char* virtual_id, int64_t channel_id, char* parts_json);
extern int32_t kp_tg_go_configure_bots(char* tokens_json);
extern char* kp_tg_go_verify_bots_json(int64_t channel_id, char* tokens_json);
extern int32_t kp_tg_go_read_range(
    char* virtual_id,
    int64_t offset,
    int64_t length,
    uint8_t* out_buf,
    int64_t* out_bytes_read,
    char* out_err,
    int32_t err_cap
);
extern char* kp_tg_go_get_telemetry_json(void);
extern void kp_tg_go_cancel_all(void);
extern void kp_tg_go_suspend_idle(void);

int32_t kp_tg_init(
    int32_t api_id,
    const char* api_hash,
    kp_tg_session_load_cb load_cb,
    kp_tg_session_store_cb store_cb,
    kp_tg_free_buf_cb free_cb,
    void* cb_ctx
) {
    return kp_tg_go_init(api_id, (char*)api_hash, (void*)load_cb, (void*)store_cb, (void*)free_cb, cb_ctx);
}

void kp_tg_free_string(char* str) {
    kp_tg_go_free_string(str);
}

char* kp_tg_auth_status_json(void) {
    return kp_tg_go_auth_status_json();
}

char* kp_tg_auth_start_phone(const char* phone) {
    return kp_tg_go_auth_start_phone((char*)phone);
}

char* kp_tg_auth_submit_code(const char* phone, const char* code, const char* phone_code_hash) {
    return kp_tg_go_auth_submit_code((char*)phone, (char*)code, (char*)phone_code_hash);
}

char* kp_tg_auth_submit_password(const char* password) {
    return kp_tg_go_auth_submit_password((char*)password);
}

char* kp_tg_auth_poll_qr(void) {
    return kp_tg_go_auth_poll_qr();
}

int32_t kp_tg_auth_logout(void) {
    return kp_tg_go_auth_logout();
}

char* kp_tg_get_channels_json(void) {
    return kp_tg_go_get_channels_json();
}

char* kp_tg_scan_channel_json(int64_t channel_id, int32_t max_messages) {
    return kp_tg_go_scan_channel_json(channel_id, max_messages);
}

int32_t kp_tg_register_virtual_file(const char* virtual_id, int64_t channel_id, const char* parts_json) {
    return kp_tg_go_register_virtual_file((char*)virtual_id, channel_id, (char*)parts_json);
}

int32_t kp_tg_configure_bots(const char* tokens_json) {
    return kp_tg_go_configure_bots((char*)tokens_json);
}

char* kp_tg_verify_bots_json(int64_t channel_id, const char* tokens_json) {
    return kp_tg_go_verify_bots_json(channel_id, (char*)tokens_json);
}

int32_t kp_tg_read_range(
    const char* virtual_id,
    int64_t offset,
    int64_t length,
    uint8_t* out_buf,
    int64_t* out_bytes_read,
    char* out_err,
    int32_t err_cap
) {
    return kp_tg_go_read_range((char*)virtual_id, offset, length, out_buf, out_bytes_read, out_err, err_cap);
}

char* kp_tg_get_telemetry_json(void) {
    return kp_tg_go_get_telemetry_json();
}

void kp_tg_cancel_all(void) {
    kp_tg_go_cancel_all();
}

void kp_tg_suspend_idle(void) {
    kp_tg_go_suspend_idle();
}
