package main

/*
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"
)

//export kp_tg_go_init
func kp_tg_go_init(
	apiID C.int32_t,
	apiHash *C.char,
	loadFn unsafe.Pointer,
	storeFn unsafe.Pointer,
	freeFn unsafe.Pointer,
	cbCtx unsafe.Pointer,
) C.int32_t {
	if apiHash == nil {
		return -1
	}
	storage := NewKeychainSessionStorage("user_session", loadFn, storeFn, freeFn, cbCtx)
	if err := globalManager.initConfig(int(apiID), C.GoString(apiHash), storage); err != nil {
		return -2
	}
	return 0
}

//export kp_tg_go_free_string
func kp_tg_go_free_string(str *C.char) {
	if str != nil {
		C.free(unsafe.Pointer(str))
	}
}

//export kp_tg_go_auth_status_json
func kp_tg_go_auth_status_json() *C.char {
	return C.CString(globalManager.authStatusJSON())
}

//export kp_tg_go_auth_start_phone
func kp_tg_go_auth_start_phone(phone *C.char) *C.char {
	if phone == nil {
		return C.CString(`{"status":"error","error":"phone requerido"}`)
	}
	return C.CString(globalManager.startPhoneAuthJSON(C.GoString(phone)))
}

//export kp_tg_go_auth_submit_code
func kp_tg_go_auth_submit_code(phone, code, phoneCodeHash *C.char) *C.char {
	if phone == nil || code == nil || phoneCodeHash == nil {
		return C.CString(`{"status":"error","error":"parámetros incompletos"}`)
	}
	return C.CString(globalManager.submitCodeJSON(C.GoString(phone), C.GoString(code), C.GoString(phoneCodeHash)))
}

//export kp_tg_go_auth_submit_password
func kp_tg_go_auth_submit_password(password *C.char) *C.char {
	if password == nil {
		return C.CString(`{"status":"error","error":"contraseña 2FA vacía"}`)
	}
	return C.CString(globalManager.submitPasswordJSON(C.GoString(password)))
}

//export kp_tg_go_auth_poll_qr
func kp_tg_go_auth_poll_qr() *C.char {
	return C.CString(globalManager.pollQRAuthJSON())
}

//export kp_tg_go_auth_logout
func kp_tg_go_auth_logout() C.int32_t {
	if err := globalManager.logout(); err != nil {
		return -1
	}
	return 0
}

//export kp_tg_go_get_channels_json
func kp_tg_go_get_channels_json() *C.char {
	return C.CString(globalManager.getChannelsJSON())
}

//export kp_tg_go_scan_channel_json
func kp_tg_go_scan_channel_json(channelID C.int64_t, maxMessages C.int32_t) *C.char {
	return C.CString(globalManager.scanChannelJSON(int64(channelID), int32(maxMessages)))
}

//export kp_tg_go_register_virtual_file
func kp_tg_go_register_virtual_file(virtualID *C.char, channelID C.int64_t, partsJSON *C.char) C.int32_t {
	if virtualID == nil || partsJSON == nil {
		return -1
	}
	if err := globalManager.registerVirtualFile(C.GoString(virtualID), int64(channelID), C.GoString(partsJSON)); err != nil {
		return -2
	}
	return 0
}

//export kp_tg_go_configure_bots
func kp_tg_go_configure_bots(tokensJSON *C.char) C.int32_t {
	if tokensJSON == nil {
		globalManager.configureBots(nil)
		return 0
	}
	var tokens []string
	if err := json.Unmarshal([]byte(C.GoString(tokensJSON)), &tokens); err != nil {
		return -1
	}
	globalManager.configureBots(tokens)
	return 0
}

//export kp_tg_go_verify_bots_json
func kp_tg_go_verify_bots_json(channelID C.int64_t, tokensJSON *C.char) *C.char {
	var tokens []string
	if tokensJSON != nil {
		if err := json.Unmarshal([]byte(C.GoString(tokensJSON)), &tokens); err != nil {
			return C.CString(`{"total":0,"valid":0,"bots":[],"error":"JSON de tokens inválido"}`)
		}
	}
	return C.CString(globalManager.verifyBotsJSON(int64(channelID), tokens))
}

//export kp_tg_go_read_range
func kp_tg_go_read_range(
	virtualID *C.char,
	offset C.int64_t,
	length C.int64_t,
	outBuf *C.uint8_t,
	outBytesRead *C.int64_t,
	outErr *C.char,
	errCap C.int32_t,
) C.int32_t {
	if outBytesRead != nil {
		*outBytesRead = 0
	}
	if virtualID == nil || outBuf == nil || length < 0 {
		return 400
	}

	slice := unsafe.Slice((*byte)(unsafe.Pointer(outBuf)), int(length))
	n, statusCode, errMsg := globalManager.readRange(C.GoString(virtualID), int64(offset), int64(length), slice)
	if outBytesRead != nil {
		*outBytesRead = C.int64_t(n)
	}
	if errMsg != "" && outErr != nil && errCap > 1 {
		b := []byte(errMsg)
		maxCopy := int(errCap) - 1
		if len(b) > maxCopy {
			b = b[:maxCopy]
		}
		errSlice := unsafe.Slice((*byte)(unsafe.Pointer(outErr)), int(errCap))
		copy(errSlice, b)
		errSlice[len(b)] = 0
	}
	return C.int32_t(statusCode)
}

//export kp_tg_go_get_telemetry_json
func kp_tg_go_get_telemetry_json() *C.char {
	return C.CString(globalManager.getTelemetryJSON())
}

//export kp_tg_go_cancel_all
func kp_tg_go_cancel_all() {
	globalManager.cancelAll()
}

//export kp_tg_go_suspend_idle
func kp_tg_go_suspend_idle() {
	globalManager.suspendIdle()
}

func main() {}
