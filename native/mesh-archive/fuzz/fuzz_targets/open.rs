mod common;

use std::os::unix::ffi::OsStrExt;

use mesh_archive::{bind_mesh_archive_close, bind_mesh_archive_open};

fn main() {
    loop {
        honggfuzz::fuzz!(|input: &[u8]| {
            let parent = tempfile::tempdir().unwrap();
            let base = parent.path().as_os_str().as_bytes();
            let mut path = base.to_vec();
            if !input.is_empty() {
                path.extend_from_slice(b"/fuzz-");
                path.extend(
                    input
                        .iter()
                        .map(|&byte| if byte == b'/' { b'_' } else { byte }),
                );
            }
            let bytes = common::mesh_bytes(&path);
            let id = unsafe { bind_mesh_archive_open(common::mesh_pointer(&bytes)) };
            bind_mesh_archive_close(id, false);
        });
    }
}
