use std::ffi::c_void;
use std::panic::catch_unwind;
use std::time::Instant;

use crate::{scan, Deadline, Language, ScanResult, MAX_SOURCE_BYTES, SCAN_TIMEOUT};

// Both Mesh ABI 1 String and Bytes have this header followed by the payload.
#[repr(C)]
pub struct MeshBuffer {
    len: u64,
}

#[repr(C)]
pub struct MeshResult {
    tag: u8,
    value: *mut c_void,
}

unsafe extern "C" {
    fn mesh_bytes_copy_from(data: *const u8, len: u64) -> *mut c_void;
    fn mesh_string_new(data: *const u8, len: u64) -> *mut c_void;
}

// The native caller lends the entire allocation, including bytes after the header.
unsafe fn buffer_bytes<'a>(
    buffer: *const MeshBuffer,
    limit: usize,
    too_large: &'static str,
) -> ScanResult<&'a [u8]> {
    if buffer.is_null() {
        return Err("INVALID_INPUT");
    }
    let len = unsafe { (*buffer).len };
    if len > limit as u64 {
        return Err(too_large);
    }
    Ok(unsafe { std::slice::from_raw_parts(buffer.add(1).cast(), len as usize) })
}

/// # Safety
/// Each pointer must be null or point to a live, aligned Mesh ABI 1 buffer
/// whose allocation contains its header and the declared payload for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_treesitter_scan_file(
    language: *const MeshBuffer,
    source: *const MeshBuffer,
) -> MeshResult {
    let deadline = Deadline(Instant::now() + SCAN_TIMEOUT);
    let result = catch_unwind(|| -> ScanResult<Vec<u8>> {
        let tag = unsafe { buffer_bytes(language, 5, "UNSUPPORTED_LANGUAGE") }?;
        let language = Language::from_tag(tag)?;
        let source = unsafe { buffer_bytes(source, MAX_SOURCE_BYTES, "SOURCE_TOO_LARGE") }?;
        scan(language, source, deadline)
    })
    .unwrap_or(Err("NATIVE_PANIC"));
    match result {
        Ok(output) => MeshResult {
            tag: 0,
            value: unsafe { mesh_bytes_copy_from(output.as_ptr(), output.len() as u64) },
        },
        Err(error) => MeshResult {
            tag: 1,
            value: unsafe { mesh_string_new(error.as_ptr(), error.len() as u64) },
        },
    }
}
