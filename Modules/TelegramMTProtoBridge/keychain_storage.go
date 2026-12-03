package main

/*
#include <stdint.h>
#include <stdlib.h>

typedef int32_t (*kp_load_fn)(void* ctx, const char* key, uint8_t** out_data, size_t* out_len);
typedef int32_t (*kp_store_fn)(void* ctx, const char* key, const uint8_t* data, size_t len);
typedef void (*kp_free_fn)(void* ptr);

static inline int32_t kp_invoke_load(void* fn_ptr, void* ctx, const char* key, uint8_t** out_data, size_t* out_len) {
    if (!fn_ptr) return -1;
    kp_load_fn fn = (kp_load_fn)fn_ptr;
    return fn(ctx, key, out_data, out_len);
}

static inline int32_t kp_invoke_store(void* fn_ptr, void* ctx, const char* key, const uint8_t* data, size_t len) {
    if (!fn_ptr) return -1;
    kp_store_fn fn = (kp_store_fn)fn_ptr;
    return fn(ctx, key, data, len);
}

static inline void kp_invoke_free(void* fn_ptr, void* ptr) {
    if (fn_ptr && ptr) {
        kp_free_fn fn = (kp_free_fn)fn_ptr;
        fn(ptr);
    }
}
*/
import "C"

import (
	"context"
	"fmt"
	"sync"
	"unsafe"

	"github.com/gotd/td/session"
)

// KeychainSessionStorage delegates gotd session serialization exclusively to iOS Keychain callbacks.
type KeychainSessionStorage struct {
	mu      sync.Mutex
	key     string
	loadFn  unsafe.Pointer
	storeFn unsafe.Pointer
	freeFn  unsafe.Pointer
	cbCtx   unsafe.Pointer
}

func NewKeychainSessionStorage(key string, loadFn, storeFn, freeFn, cbCtx unsafe.Pointer) *KeychainSessionStorage {
	return &KeychainSessionStorage{
		key:     key,
		loadFn:  loadFn,
		storeFn: storeFn,
		freeFn:  freeFn,
		cbCtx:   cbCtx,
	}
}

func (k *KeychainSessionStorage) LoadSession(_ context.Context) ([]byte, error) {
	k.mu.Lock()
	defer k.mu.Unlock()

	if k.loadFn == nil {
		return nil, session.ErrNotFound
	}
	cKey := C.CString(k.key)
	defer C.free(unsafe.Pointer(cKey))

	var outPtr *C.uint8_t
	var outLen C.size_t
	rc := C.kp_invoke_load(k.loadFn, k.cbCtx, cKey, &outPtr, &outLen)
	if rc == 1 {
		return nil, session.ErrNotFound
	}
	if rc != 0 {
		return nil, fmt.Errorf("keychain load failed (code %d)", int(rc))
	}
	if outPtr == nil || outLen == 0 {
		return nil, session.ErrNotFound
	}
	defer C.kp_invoke_free(k.freeFn, unsafe.Pointer(outPtr))

	buf := C.GoBytes(unsafe.Pointer(outPtr), C.int(outLen))
	return buf, nil
}

func (k *KeychainSessionStorage) StoreSession(_ context.Context, data []byte) error {
	k.mu.Lock()
	defer k.mu.Unlock()

	if k.storeFn == nil {
		return fmt.Errorf("keychain store callback unavailable")
	}
	cKey := C.CString(k.key)
	defer C.free(unsafe.Pointer(cKey))

	var dataPtr *C.uint8_t
	var dataLen C.size_t
	if len(data) > 0 {
		pinned := C.CBytes(data)
		defer C.free(pinned)
		dataPtr = (*C.uint8_t)(pinned)
		dataLen = C.size_t(len(data))
	}

	rc := C.kp_invoke_store(k.storeFn, k.cbCtx, cKey, dataPtr, dataLen)
	if rc != 0 {
		return fmt.Errorf("keychain store failed (code %d)", int(rc))
	}
	return nil
}

func (k *KeychainSessionStorage) Clear() error {
	return k.StoreSession(context.Background(), nil)
}
