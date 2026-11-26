use core::ffi::c_void;
use core::ptr::null_mut;

use mesh_archive::MeshBytes;

pub fn mesh_bytes(data: &[u8]) -> Vec<u64> {
    let mut allocation = vec![0_u64; 1 + data.len().div_ceil(8)];
    allocation[0] = data.len() as u64;
    // The vector owns one aligned length field followed by enough space for the payload.
    unsafe {
        allocation
            .as_mut_ptr()
            .add(1)
            .cast::<u8>()
            .copy_from_nonoverlapping(data.as_ptr(), data.len());
    }
    allocation
}

pub fn mesh_pointer(words: &[u64]) -> *const MeshBytes {
    words.as_ptr().cast()
}

#[no_mangle]
extern "C" fn mesh_string_new(_: *const u8, _: u64) -> *mut c_void {
    // Mesh's allocation is exercised separately by the integration tests.
    null_mut()
}
