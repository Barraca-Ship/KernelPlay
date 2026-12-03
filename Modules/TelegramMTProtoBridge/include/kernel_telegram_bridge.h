#ifndef KERNEL_TELEGRAM_BRIDGE_H
#define KERNEL_TELEGRAM_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Keychain storage callbacks provided by Swift so MTProto session keys are never written to plain files.
/// Return 0 on success, 1 when key does not exist yet, <0 on Keychain failure.
typedef int32_t (*kp_tg_session_load_cb)(
    void* ctx,
    const char* key,
    uint8_t** out_data,
    size_t* out_len
);

/// Persist opaque MTProto session bytes into iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
/// Passing len == 0 / data == NULL deletes the entry. Return 0 on success, <0 on error.
typedef int32_t (*kp_tg_session_store_cb)(
    void* ctx,
    const char* key,
    const uint8_t* data,
    size_t len
);

/// Frees heap buffer allocated by `kp_tg_session_load_cb`.
typedef void (*kp_tg_free_buf_cb)(void* ptr);

/// Initializes runtime limits (24 MiB Go heap, GOMAXPROCS(2), asyncpreemptoff=1) and API credentials.
/// Returns 0 on success, <0 on invalid input.
int32_t kp_tg_init(
    int32_t api_id,
    const char* api_hash,
    kp_tg_session_load_cb load_cb,
    kp_tg_session_store_cb store_cb,
    kp_tg_free_buf_cb free_cb,
    void* cb_ctx
);

/// Releases any JSON string returned by kp_tg_* functions.
void kp_tg_free_string(char* str);

/// Returns JSON: { "authorized": bool, "username": string, "displayName": string, "userId": int64, "error": string }
char* kp_tg_auth_status_json(void);

/// Sends SMS / Telegram confirmation code to `phone` (E.164 format).
/// Returns JSON: { "status": "code_required"|"authorized"|"error", "phoneCodeHash": string, "username": string, "error": string }
char* kp_tg_auth_start_phone(const char* phone);

/// Submits confirmation `code` for `phone` + `phone_code_hash`.
/// Returns JSON: { "status": "authorized"|"2fa_required"|"error", "username": string, "error": string }
char* kp_tg_auth_submit_code(const char* phone, const char* code, const char* phone_code_hash);

/// Submits Telegram 2FA cloud password.
/// Returns JSON: { "status": "authorized"|"error", "username": string, "error": string }
char* kp_tg_auth_submit_password(const char* password);

/// Starts or refreshes a QR login token (`tg://login?token=...`).
/// Returns JSON: { "status": "qr_token"|"authorized"|"2fa_required"|"error", "qrUrl": string, "expires": int64, "username": string, "error": string }
char* kp_tg_auth_poll_qr(void);

/// Clears the user MTProto session from Keychain and disconnects the user client.
int32_t kp_tg_auth_logout(void);

/// Lists channels and supergroups visible to the authenticated user via `messages.getDialogs`.
/// Returns JSON: { "channels": [{"id": "-100...", "rawId": int64, "title": string, "username": string}], "error": string }
char* kp_tg_get_channels_json(void);

/// Scans channel/supergroup history in paginated batches, groups `.001/.002` multipart ROMs and detects console tags/extensions.
/// Returns JSON: { "entries": [...], "ignoredFiles": [...], "totalMessages": int, "error": string }
char* kp_tg_scan_channel_json(int64_t channel_id, int32_t max_messages);

/// Registers a virtual (possibly multipart) Telegram file before `kp_tg_read_range` calls.
/// `parts_json` format: [{"msgId":123,"offsetStart":0,"size":1048576}]
int32_t kp_tg_register_virtual_file(const char* virtual_id, int64_t channel_id, const char* parts_json);

/// Configures bot tokens lazily (JSON array of strings) without blocking on network checks.
int32_t kp_tg_configure_bots(const char* tokens_json);

/// Verifies each bot token against Telegram and confirms channel access.
/// Returns JSON: { "total": int, "valid": int, "bots": [{"index":int,"username":string,"valid":bool,"error":string}], "error": string }
char* kp_tg_verify_bots_json(int64_t channel_id, const char* tokens_json);

/// Reads an arbitrary byte range `[offset, offset + length)` from a registered virtual file.
/// Splits across multipart parts and aligns underlying `upload.getFile` requests to 512 KB (multiple of 4096 B).
/// Returns HTTP-like status: 206 on success, 401 unauthorized, 416 range error, 429/503 transient failure or cancellation.
int32_t kp_tg_read_range(
    const char* virtual_id,
    int64_t offset,
    int64_t length,
    uint8_t* out_buf,
    int64_t* out_bytes_read,
    char* out_err,
    int32_t err_cap
);

/// Returns JSON: { "poolSize": int, "activeWorkers": int, "floodWaitActive": bool, "floodWaitRemainingSec": int, "statusText": string }
char* kp_tg_get_telemetry_json(void);

/// Cancels any active range download requests cleanly.
void kp_tg_cancel_all(void);

/// Closes idle user/bot MTProto connections to save battery and memory when neither scanning nor playing.
void kp_tg_suspend_idle(void);

#ifdef __cplusplus
}
#endif

#endif // KERNEL_TELEGRAM_BRIDGE_H
