#ifndef AETHERMAIL_CORE_H
#define AETHERMAIL_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AetherCoreHandle AetherCoreHandle;

/// Creates a new AetherMail core runtime instance from a JSON `CoreConfig` string.
/// Returns NULL if initialization fails or `config_json` is invalid.
/// If `error_out` is non-NULL, on failure it receives a heap-allocated UTF-8 error string
/// that the caller must free via `aether_free_string()`.
AetherCoreHandle* aether_create(const char* config_json, char** error_out);

/// Destroys an `AetherCoreHandle` previously created by `aether_create()`.
/// Safe to call with NULL.
void aether_destroy(AetherCoreHandle* handle);

/// Synchronously invokes a JSON `RpcRequest` and returns a heap-allocated JSON `RpcResponse` string.
/// Caller must free the returned string via `aether_free_string()`.
char* aether_invoke(AetherCoreHandle* handle, const char* request_json);

/// Polls up to `max_events` queued realtime `CoreEvent` items as a JSON array string.
/// Returns a heap-allocated JSON string (e.g. "[]") that the caller must free via `aether_free_string()`.
char* aether_poll_events(AetherCoreHandle* handle, uint32_t max_events);

/// Waits up to `timeout_ms` for at least one queued `CoreEvent` and returns up to `max_events` items as JSON.
/// Wakes immediately when events arrive or on shutdown. Caller must free via `aether_free_string()`.
char* aether_wait_events(AetherCoreHandle* handle, uint32_t max_events, uint32_t timeout_ms);

/// Frees a C string previously returned by `aether_create` (`error_out`), `aether_invoke`, or `aether_poll_events`.
/// Safe to call with NULL.
void aether_free_string(char* ptr);

#ifdef __cplusplus
}
#endif

#endif /* AETHERMAIL_CORE_H */
