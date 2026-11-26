mod common;

use std::os::unix::ffi::OsStrExt;

use mesh_archive::{bind_mesh_archive_close, bind_mesh_archive_open, bind_mesh_archive_push};
use zlib_rs::{Deflate, DeflateFlush, Status};

fn main() {
    loop {
        honggfuzz::fuzz!(|input: &[u8]| {
            let Some((&control, input)) = input.split_first() else {
                return;
            };
            let input = &input[..input.len().min(64 * 1024)];
            let mut gzip = Vec::new();
            let wire = if control & 1 == 0 {
                input
            } else {
                // Wrap raw tar mutations so the gzip checksum does not mask parser coverage.
                let mut encoder = Deflate::new(0, true, 31);
                gzip.resize(input.len() + 128, 0);
                if encoder.compress(input, &mut gzip, DeflateFlush::Finish) != Ok(Status::StreamEnd)
                {
                    return;
                }
                &gzip[..encoder.total_out() as usize]
            };
            let parent = tempfile::tempdir().unwrap();
            let bytes = common::mesh_bytes(parent.path().as_os_str().as_bytes());
            let id = unsafe { bind_mesh_archive_open(common::mesh_pointer(&bytes)) };
            let chunk_bytes = 1 << (control >> 1).min(13);
            for chunk in wire.chunks(chunk_bytes) {
                let chunk = common::mesh_bytes(chunk);
                if !unsafe { bind_mesh_archive_push(id, common::mesh_pointer(&chunk)) } {
                    break;
                }
            }
            bind_mesh_archive_close(id, true);
        });
    }
}
