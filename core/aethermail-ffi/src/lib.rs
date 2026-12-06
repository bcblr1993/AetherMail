mod runtime;

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use aethermail_types::{CoreConfig, ErrorCode, RpcError, RpcRequest, RpcResponse};

use crate::runtime::CoreRuntime;

/// Opaque handle exposed over the C FFI boundary.
pub struct AetherCoreHandle {
    runtime: CoreRuntime,
}

fn to_c_string(s: String) -> *mut c_char {
    // Strip interior NUL bytes so CString conversion never fails or truncates unexpected payloads.
    let sanitized = if s.as_bytes().contains(&0) {
        s.replace('\0', "")
    } else {
        s
    };
    match CString::new(sanitized) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => CString::new("{}")
            .expect("static valid CString")
            .into_raw(),
    }
}

fn extract_panic_message(payload: Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown panic payload".to_string()
    }
}

unsafe fn write_error_out(error_out: *mut *mut c_char, message: String) {
    if !error_out.is_null() {
        unsafe {
            *error_out = to_c_string(message);
        }
    }
}

/// Creates a new AetherMail core runtime instance from a JSON `CoreConfig` string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aether_create(
    config_json: *const c_char,
    error_out: *mut *mut c_char,
) -> *mut AetherCoreHandle {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if !error_out.is_null() {
            unsafe {
                *error_out = ptr::null_mut();
            }
        }
        if config_json.is_null() {
            unsafe {
                write_error_out(error_out, "config_json must not be NULL".to_string());
            }
            return ptr::null_mut();
        }
        let raw = match unsafe { CStr::from_ptr(config_json) }.to_str() {
            Ok(s) => s,
            Err(err) => {
                unsafe {
                    write_error_out(error_out, format!("config_json is not valid UTF-8: {err}"));
                }
                return ptr::null_mut();
            }
        };
        let config: CoreConfig = match serde_json::from_str(raw) {
            Ok(cfg) => cfg,
            Err(err) => {
                unsafe {
                    write_error_out(error_out, format!("invalid CoreConfig JSON: {err}"));
                }
                return ptr::null_mut();
            }
        };
        match CoreRuntime::new(config) {
            Ok(runtime) => Box::into_raw(Box::new(AetherCoreHandle { runtime })),
            Err(err) => {
                unsafe {
                    write_error_out(error_out, err.to_string());
                }
                ptr::null_mut()
            }
        }
    }));

    match result {
        Ok(ptr) => ptr,
        Err(payload) => {
            let msg = extract_panic_message(payload);
            unsafe {
                write_error_out(error_out, format!("panic during aether_create: {msg}"));
            }
            ptr::null_mut()
        }
    }
}

/// Destroys an `AetherCoreHandle` previously created by `aether_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aether_destroy(handle: *mut AetherCoreHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            unsafe {
                let boxed = Box::from_raw(handle);
                boxed.runtime.shutdown_and_drop();
            }
        }
    }));
}

/// Synchronously invokes a JSON `RpcRequest` and returns a JSON `RpcResponse` string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aether_invoke(
    handle: *mut AetherCoreHandle,
    request_json: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            let resp = RpcResponse::err(
                "",
                RpcError {
                    code: ErrorCode::InvalidRequest,
                    message: "handle must not be NULL".to_string(),
                    retryable: false,
                },
            );
            return to_c_string(serde_json::to_string(&resp).unwrap_or_default());
        }
        if request_json.is_null() {
            let resp = RpcResponse::err(
                "",
                RpcError {
                    code: ErrorCode::InvalidRequest,
                    message: "request_json must not be NULL".to_string(),
                    retryable: false,
                },
            );
            return to_c_string(serde_json::to_string(&resp).unwrap_or_default());
        }

        let raw = match unsafe { CStr::from_ptr(request_json) }.to_str() {
            Ok(s) => s,
            Err(err) => {
                let resp = RpcResponse::err(
                    "",
                    RpcError {
                        code: ErrorCode::InvalidRequest,
                        message: format!("request_json is not valid UTF-8: {err}"),
                        retryable: false,
                    },
                );
                return to_c_string(serde_json::to_string(&resp).unwrap_or_default());
            }
        };

        let req: RpcRequest = match serde_json::from_str(raw) {
            Ok(req) => req,
            Err(err) => {
                let req_id = serde_json::from_str::<serde_json::Value>(raw)
                    .ok()
                    .and_then(|v| v.get("id").and_then(|i| i.as_str()).map(str::to_string))
                    .unwrap_or_default();
                let resp = RpcResponse::err(
                    req_id,
                    RpcError {
                        code: ErrorCode::InvalidRequest,
                        message: format!("invalid RpcRequest JSON: {err}"),
                        retryable: false,
                    },
                );
                return to_c_string(serde_json::to_string(&resp).unwrap_or_default());
            }
        };

        let core_ref = unsafe { &*handle };
        let resp = core_ref.runtime.invoke(req);
        to_c_string(serde_json::to_string(&resp).unwrap_or_default())
    }));

    match result {
        Ok(ptr) => ptr,
        Err(payload) => {
            let msg = extract_panic_message(payload);
            let resp = RpcResponse::err(
                "",
                RpcError {
                    code: ErrorCode::InternalError,
                    message: format!("panic during aether_invoke: {msg}"),
                    retryable: false,
                },
            );
            to_c_string(serde_json::to_string(&resp).unwrap_or_default())
        }
    }
}

/// Polls up to `max_events` queued realtime `CoreEvent` items as a JSON array string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aether_poll_events(
    handle: *mut AetherCoreHandle,
    max_events: u32,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return to_c_string("[]".to_string());
        }
        let core_ref = unsafe { &*handle };
        let events = core_ref.runtime.poll_events(max_events);
        to_c_string(serde_json::to_string(&events).unwrap_or_else(|_| "[]".to_string()))
    }));

    result.unwrap_or_else(|_| to_c_string("[]".to_string()))
}

/// Waits up to `timeout_ms` for at least one queued `CoreEvent` and returns up to `max_events` items as JSON.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aether_wait_events(
    handle: *mut AetherCoreHandle,
    max_events: u32,
    timeout_ms: u32,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return to_c_string("[]".to_string());
        }
        let core_ref = unsafe { &*handle };
        let events = core_ref.runtime.wait_events(max_events, timeout_ms);
        to_c_string(serde_json::to_string(&events).unwrap_or_else(|_| "[]".to_string()))
    }));

    result.unwrap_or_else(|_| to_c_string("[]".to_string()))
}

/// Frees a C string allocated by this library.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aether_free_string(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() {
            unsafe {
                drop(CString::from_raw(ptr));
            }
        }
    }));
}
