use sha1::{Digest, Sha1};
use std::slice;

#[repr(C)]
pub struct MeshBytes {
    len: u64,
}

unsafe extern "C" {
    fn mesh_bytes_copy_from(data: *const u8, len: u64) -> *mut MeshBytes;
}

/// # Safety
/// `bytes` must be a live Mesh ABI 1 Bytes allocation, including its trailing payload.
#[no_mangle]
pub unsafe extern "C" fn bind_git_blob_sha1(bytes: *const MeshBytes) -> *mut MeshBytes {
    let len = unsafe { (*bytes).len } as usize;
    let payload = unsafe { slice::from_raw_parts(bytes.add(1).cast(), len) };
    let mut hasher = Sha1::new();
    hasher.update(format!("blob {len}\0").as_bytes());
    hasher.update(payload);
    let digest = hasher.finalize();
    unsafe { mesh_bytes_copy_from(digest.as_ptr(), digest.len() as u64) }
}
