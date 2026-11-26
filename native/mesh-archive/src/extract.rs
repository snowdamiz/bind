use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use zlib_rs::{Inflate, InflateFlush, Status};

use crate::tar_stream::{TarStream, BLOCK};

pub(crate) type Error = &'static str;

pub(crate) const MAX_CHUNK_BYTES: usize = 64 * 1024;
pub(crate) const MAX_TAR_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const MAX_GZIP_BYTES: u64 = MAX_TAR_BYTES;
const MAX_EXPANSION: u64 = 200;
const EXPANSION_ALLOWANCE: u64 = 16 * 1024 * 1024;

pub(crate) struct Archive {
    decoder: Inflate,
    tar: TarStream,
    received: u64,
    gzip_complete: bool,
}

impl Archive {
    pub(crate) fn open(parent: &[u8]) -> Result<Self, Error> {
        let parent = std::str::from_utf8(parent).map_err(|_| "ARCHIVE_INVALID_PARENT")?;
        if parent.is_empty() {
            return Err("ARCHIVE_INVALID_PARENT");
        }
        // Resolve the trusted parent before creating the private checkout directory.
        let parent = fs::canonicalize(Path::new(parent)).map_err(|_| "ARCHIVE_INVALID_PARENT")?;
        if parent.to_str().is_none() {
            return Err("ARCHIVE_INVALID_PARENT");
        }
        let root = tempfile::Builder::new()
            .prefix("bind-checkout-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(parent)
            .map_err(|_| "ARCHIVE_CREATE_FAILED")?;
        Ok(Self {
            decoder: Inflate::new(true, 16 + 15),
            tar: TarStream::new(root),
            received: 0,
            gzip_complete: false,
        })
    }

    pub(crate) fn push(&mut self, mut input: &[u8]) -> Result<(), Error> {
        if input.is_empty() {
            return Ok(());
        }
        if self.gzip_complete {
            return Err("ARCHIVE_GZIP_INVALID");
        }

        self.received += input.len() as u64;
        if self.received > MAX_GZIP_BYTES {
            return Err("ARCHIVE_GZIP_LIMIT");
        }
        let mut output = [0; 32 * 1024];
        loop {
            let before_in = self.decoder.total_in();
            let before_out = self.decoder.total_out();
            let status = self
                .decoder
                .decompress(input, &mut output, InflateFlush::NoFlush)
                .map_err(|_| "ARCHIVE_GZIP_INVALID")?;
            let consumed = (self.decoder.total_in() - before_in) as usize;
            let produced = (self.decoder.total_out() - before_out) as usize;
            input = &input[consumed..];

            if self.decoder.total_out() > MAX_TAR_BYTES {
                return Err("ARCHIVE_TAR_LIMIT");
            }
            if self.decoder.total_out()
                > EXPANSION_ALLOWANCE + MAX_EXPANSION * self.decoder.total_in()
            {
                return Err("ARCHIVE_EXPANSION_LIMIT");
            }
            self.tar.push(&output[..produced])?;

            if status == Status::StreamEnd {
                self.gzip_complete = true;
                return if input.is_empty() {
                    Ok(())
                } else {
                    Err("ARCHIVE_GZIP_INVALID")
                };
            }
            if input.is_empty() && produced < output.len() {
                return Ok(());
            }
            if consumed == 0 && produced == 0 {
                return Err("ARCHIVE_GZIP_INVALID");
            }
        }
    }

    pub(crate) fn close(self, completed: bool) -> Result<String, Error> {
        if !completed {
            return Err("ARCHIVE_STREAM_ABORTED");
        }
        if !self.gzip_complete {
            return Err("ARCHIVE_GZIP_INCOMPLETE");
        }
        if !self.decoder.total_out().is_multiple_of(BLOCK as u64) {
            return Err("ARCHIVE_TAR_INVALID");
        }
        self.tar.finish()
    }
}

#[cfg(test)]
mod tests;
