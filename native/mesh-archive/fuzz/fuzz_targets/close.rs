mod common;

use std::os::unix::ffi::OsStrExt;

use mesh_archive::{bind_mesh_archive_close, bind_mesh_archive_open, bind_mesh_archive_push};

fn main() {
    loop {
        honggfuzz::fuzz!(|input: &[u8]| {
            let Some((&control, sample)) = input.split_first() else {
                return;
            };
            let parent = tempfile::tempdir().unwrap();
            let bytes = common::mesh_bytes(parent.path().as_os_str().as_bytes());
            let id = unsafe { bind_mesh_archive_open(common::mesh_pointer(&bytes)) };
            if control & 1 != 0 {
                let chunk = common::mesh_bytes(sample);
                unsafe { bind_mesh_archive_push(id, common::mesh_pointer(&chunk)) };
            }
            if let Some(key) = sample.get(..8) {
                bind_mesh_archive_close(
                    i64::from_le_bytes(key.try_into().unwrap()),
                    control & 2 != 0,
                );
            }
            bind_mesh_archive_close(id, control & 2 != 0);
            bind_mesh_archive_close(id, control & 4 != 0);
        });
    }
}
