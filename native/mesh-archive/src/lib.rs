mod extract;
mod tar_stream;

use core::ffi::c_void;
use core::slice;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use extract::{Archive, Error, MAX_CHUNK_BYTES};

const MAX_HANDLES: usize = 32;
const MAX_PARENT_BYTES: usize = 4096;

type Handle = Arc<Mutex<Option<Result<Archive, Error>>>>;

#[derive(Default)]
struct Registry {
    last_id: i64,
    active: HashMap<i64, Handle>,
}

static HANDLES: Mutex<Option<Registry>> = Mutex::new(None);

// Mesh ABI 1 stores a u64 length followed immediately by the Bytes payload.
#[repr(C)]
pub struct MeshBytes {
    len: u64,
}

#[repr(C)]
pub struct MeshResult {
    tag: u8,
    value: *mut c_void,
}

unsafe extern "C" {
    fn mesh_string_new(data: *const u8, len: u64) -> *mut c_void;
}

unsafe fn with_bytes<T>(
    input: *const MeshBytes,
    limit: usize,
    read: impl FnOnce(&[u8]) -> Result<T, Error>,
) -> Result<T, Error> {
    if input.is_null() {
        return Err("ARCHIVE_INVALID_INPUT");
    }
    let len = unsafe { (*input).len };
    if len > limit as u64 {
        return Err("ARCHIVE_INPUT_TOO_LARGE");
    }
    read(unsafe { slice::from_raw_parts(input.add(1).cast(), len as usize) })
}

fn mesh_result(result: Result<String, Error>) -> MeshResult {
    let (tag, value) = match &result {
        Ok(path) => (0, path.as_str()),
        Err(error) => (1, *error),
    };
    MeshResult {
        tag,
        value: unsafe { mesh_string_new(value.as_ptr(), value.len() as u64) },
    }
}

/// # Safety
/// `parent` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_archive_open(parent: *const MeshBytes) -> i64 {
    let mut registry = HANDLES.lock().expect("archive registry poisoned");
    let registry = registry.get_or_insert_with(Registry::default);
    if registry.active.len() == MAX_HANDLES || registry.last_id == i64::MAX {
        return 0;
    }
    let archive = unsafe { with_bytes(parent, MAX_PARENT_BYTES, Archive::open) };
    registry.last_id += 1;
    registry
        .active
        .insert(registry.last_id, Arc::new(Mutex::new(Some(archive))));
    registry.last_id
}

/// # Safety
/// `chunk` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_archive_push(handle: i64, chunk: *const MeshBytes) -> bool {
    let entry = HANDLES
        .lock()
        .expect("archive registry poisoned")
        .as_ref()
        .and_then(|registry| registry.active.get(&handle).cloned());
    let Some(entry) = entry else {
        return false;
    };

    let mut state = entry.lock().expect("archive handle poisoned");
    let Some(Ok(archive)) = state.as_mut() else {
        return false;
    };
    let result = unsafe { with_bytes(chunk, MAX_CHUNK_BYTES, |bytes| archive.push(bytes)) };
    if let Err(error) = result {
        // Drop the partially written checkout now. Close still reports this error.
        *state = Some(Err(error));
        return false;
    }
    true
}

#[no_mangle]
pub extern "C" fn bind_mesh_archive_close(handle: i64, completed: bool) -> MeshResult {
    let entry = HANDLES
        .lock()
        .expect("archive registry poisoned")
        .as_mut()
        .and_then(|registry| registry.active.remove(&handle));
    let result = match entry {
        Some(entry) => entry
            .lock()
            .expect("archive handle poisoned")
            .take()
            .expect("removed archive handle")
            .and_then(|archive| archive.close(completed)),
        None if handle == 0 => Err("ARCHIVE_HANDLE_LIMIT"),
        None => Err("ARCHIVE_INVALID_HANDLE"),
    };
    mesh_result(result)
}
