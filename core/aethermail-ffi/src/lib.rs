use std::collections::VecDeque;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::Mutex;

use aethermail_auto::MailAutoProcessor;
use aethermail_search::MailSearchIndex;
use aethermail_storage::StorageManager;
use aethermail_sync::MailSyncCoordinator;
use aethermail_types::{
    CoreConfig, CoreError, CoreEvent, ErrorCode, PingResult, RpcCommand, RpcError, RpcRequest,
    RpcResponse,
};
use chrono::Utc;

/// Opaque handle exposed over the C FFI boundary.
pub struct AetherCoreHandle {
    config: CoreConfig,
    _storage: StorageManager,
    _search: Option<MailSearchIndex>,
    _auto: MailAutoProcessor,
    _sync: MailSyncCoordinator,
    events: Mutex<VecDeque<CoreEvent>>,
}

impl AetherCoreHandle {
    fn new(config: CoreConfig) -> Result<Self, CoreError> {
        if config.data_dir.trim().is_empty() {
            return Err(CoreError::Validation("data_dir must not be empty".into()));
        }
        let storage = StorageManager::open(&config.data_dir)?;
        let search = if config.enable_search {
            Some(MailSearchIndex::open(
                std::path::Path::new(&config.data_dir).join("search_index"),
            )?)
        } else {
            None
        };

        Ok(Self {
            config,
            _storage: storage,
            _search: search,
            _auto: MailAutoProcessor::new(),
            _sync: MailSyncCoordinator::new(),
            events: Mutex::new(VecDeque::new()),
        })
    }

    fn invoke(&self, request: RpcRequest) -> RpcResponse<serde_json::Value> {
        let id = request.id.clone();
        match request.command {
            RpcCommand::Ping => {
                let payload = PingResult {
                    version: env!("CARGO_PKG_VERSION").to_string(),
                    protocol_version: 1,
                    timestamp: Utc::now(),
                };
                match serde_json::to_value(payload) {
                    Ok(value) => RpcResponse::success(id, value),
                    Err(err) => RpcResponse::from_core_error(
                        id,
                        &CoreError::Internal(format!("serialization failure: {err}")),
                    ),
                }
            }
            other => {
                let err = CoreError::NotImplemented(format!(
                    "rpc command not yet implemented in wave 0 stub ({other:?}; data_dir={})",
                    self.config.data_dir
                ));
                RpcResponse::from_core_error(id, &err)
            }
        }
    }

    fn poll_events(&self, max_events: u32) -> Vec<CoreEvent> {
        let limit = max_events as usize;
        if limit == 0 {
            return Vec::new();
        }
        let Ok(mut guard) = self.events.lock() else {
            return Vec::new();
        };
        let count = guard.len().min(limit);
        guard.drain(..count).collect()
    }
}

fn to_c_string(s: String) -> *mut c_char {
    // Strip interior NUL bytes so CString conversion never panics or drops the message.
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
        match AetherCoreHandle::new(config) {
            Ok(handle) => Box::into_raw(Box::new(handle)),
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
        Err(_) => {
            unsafe {
                write_error_out(error_out, "panic during aether_create".to_string());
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
                drop(Box::from_raw(handle));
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
                let resp = RpcResponse::err(
                    "",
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
        let resp = core_ref.invoke(req);
        to_c_string(serde_json::to_string(&resp).unwrap_or_default())
    }));

    match result {
        Ok(ptr) => ptr,
        Err(_) => {
            let resp = RpcResponse::err(
                "",
                RpcError {
                    code: ErrorCode::InternalError,
                    message: "panic during aether_invoke".to_string(),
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
        let events = core_ref.poll_events(max_events);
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
