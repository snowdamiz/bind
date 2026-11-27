use std::ffi::OsStr;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use tar::Header;
use tempfile::TempDir;

use crate::extract::{Error, MAX_TAR_BYTES};

pub(crate) const BLOCK: usize = 512;
const MAX_FILE_BYTES: u64 = 1024 * 1024;
const MAX_WRITTEN: u64 = 2 * 1024 * 1024 * 1024;
const MAX_FILES: u32 = 50_000;
const MAX_DIRECTORIES: u32 = 100_000;
const MAX_PATH_BYTES: usize = 4096;
const MAX_COMPONENTS: usize = 64;
const MAX_METADATA_BYTES: u64 = 16 * 1024;
const INVALID: Error = "ARCHIVE_TAR_INVALID";
const WRITE_FAILED: Error = "ARCHIVE_WRITE_FAILED";

#[derive(Default)]
struct Metadata {
    pending: bool,
    path: Option<Vec<u8>>,
    size: Option<u64>,
    sparse: bool,
}

enum Target {
    Skip,
    File(File),
    Metadata { kind: u8, data: Vec<u8> },
}

struct Body {
    target: Target,
    remaining: u64,
    padding: usize,
}

impl Body {
    fn new(target: Target, size: u64) -> Self {
        Self {
            target,
            remaining: size,
            padding: (BLOCK - size as usize % BLOCK) % BLOCK,
        }
    }

    fn push(&mut self, input: &mut &[u8]) -> Result<bool, Error> {
        let count = self.remaining.min(input.len() as u64) as usize;
        let (data, rest) = input.split_at(count);
        match &mut self.target {
            Target::Skip => {}
            Target::File(file) => file.write_all(data).map_err(|_| WRITE_FAILED)?,
            Target::Metadata { data: metadata, .. } => metadata.extend_from_slice(data),
        }
        self.remaining -= count as u64;
        let pad = self.padding.min(rest.len());
        self.padding -= pad;
        *input = &rest[pad..];
        Ok(self.remaining == 0 && self.padding == 0)
    }
}

enum Phase {
    Header,
    SparseHeaders(Body),
    Body(Body),
    End,
}

pub(crate) struct TarStream {
    phase: Phase,
    block: [u8; BLOCK],
    filled: usize,
    zero_blocks: u8,
    metadata: Metadata,
    files: u32,
    directories: u32,
    written: u64,
    root: TempDir,
}

impl TarStream {
    pub(crate) fn new(root: TempDir) -> Self {
        Self {
            phase: Phase::Header,
            block: [0; BLOCK],
            filled: 0,
            zero_blocks: 0,
            metadata: Metadata::default(),
            files: 0,
            directories: 0,
            written: 0,
            root,
        }
    }

    pub(crate) fn push(&mut self, mut input: &[u8]) -> Result<(), Error> {
        while !input.is_empty() {
            match &mut self.phase {
                Phase::Body(body) => {
                    if body.push(&mut input)? {
                        self.complete_body()?;
                    }
                }
                Phase::End => {
                    return if input.iter().all(|&byte| byte == 0) {
                        Ok(())
                    } else {
                        Err(INVALID)
                    };
                }
                Phase::Header | Phase::SparseHeaders(_) => {
                    let count = input.len().min(BLOCK - self.filled);
                    self.block[self.filled..self.filled + count].copy_from_slice(&input[..count]);
                    self.filled += count;
                    input = &input[count..];
                    if self.filled == BLOCK {
                        self.filled = 0;
                        self.complete_block()?;
                    }
                }
            }
        }
        Ok(())
    }

    fn complete_block(&mut self) -> Result<(), Error> {
        if matches!(self.phase, Phase::SparseHeaders(_)) {
            // Old GNU sparse entries can put extra sparse-map blocks before their data.
            // Their "isextended" flag follows the 21 24-byte map entries.
            if self.block[504] == 0 {
                if let Phase::SparseHeaders(body) =
                    std::mem::replace(&mut self.phase, Phase::Header)
                {
                    self.start_body(body)?;
                }
            }
            return Ok(());
        }

        if self.block.iter().all(|&byte| byte == 0) {
            if self.metadata.pending {
                return Err(INVALID);
            }
            self.zero_blocks += 1;
            if self.zero_blocks == 2 {
                self.phase = Phase::End;
            }
            return Ok(());
        }
        if self.zero_blocks != 0 {
            return Err(INVALID);
        }

        let header = Header::from_byte_slice(&self.block);
        let checksum = self.block[..148]
            .iter()
            .chain(&self.block[156..])
            .map(|&byte| u32::from(byte))
            .sum::<u32>()
            + 8 * 32;
        if header.cksum().map_err(|_| INVALID)? != checksum {
            return Err(INVALID);
        }

        let kind = header.entry_type().as_byte();
        let header_size = header.entry_size().map_err(|_| INVALID)?;
        if matches!(kind, b'g' | b'x' | b'L' | b'K') {
            if header_size > MAX_METADATA_BYTES {
                return Err("ARCHIVE_METADATA_LIMIT");
            }
            return self.start_body(Body::new(
                Target::Metadata {
                    kind,
                    data: Vec::with_capacity(header_size as usize),
                },
                header_size,
            ));
        }

        let metadata = std::mem::take(&mut self.metadata);
        let size = metadata.size.unwrap_or(header_size);
        if size > MAX_TAR_BYTES {
            return Err("ARCHIVE_TAR_LIMIT");
        }
        if kind == b'S' && header.as_gnu().is_some_and(|gnu| gnu.is_extended()) {
            self.phase = Phase::SparseHeaders(Body::new(Target::Skip, size));
            return Ok(());
        }
        let mut target = Target::Skip;
        if header.entry_type().is_file() && !metadata.sparse && size <= MAX_FILE_BYTES {
            let path = header.path_bytes();
            let path = metadata.path.as_deref().unwrap_or(&path);
            if let Some(path) = kept_path(path) {
                target = Target::File(self.create_file(&path, size)?);
            }
        }
        self.start_body(Body::new(target, size))
    }

    fn start_body(&mut self, body: Body) -> Result<(), Error> {
        let empty = body.remaining == 0;
        self.phase = Phase::Body(body);
        if empty {
            self.complete_body()?;
        }
        Ok(())
    }

    fn complete_body(&mut self) -> Result<(), Error> {
        if let Phase::Body(Body {
            target: Target::Metadata { kind, data },
            ..
        }) = std::mem::replace(&mut self.phase, Phase::Header)
        {
            match kind {
                b'g' => apply_pax(&data, None)?,
                b'x' => {
                    self.metadata.pending = true;
                    apply_pax(&data, Some(&mut self.metadata))?;
                }
                b'L' => {
                    self.metadata.pending = true;
                    let path = data.strip_suffix(&[0]).unwrap_or(&data);
                    set_once(&mut self.metadata.path, path.to_vec())?;
                }
                b'K' => self.metadata.pending = true,
                _ => unreachable!("metadata header kind"),
            }
        }
        Ok(())
    }

    fn create_file(&mut self, path: &Path, size: u64) -> Result<File, Error> {
        if self.files == MAX_FILES || self.written + size > MAX_WRITTEN {
            return Err("ARCHIVE_CHECKOUT_LIMIT");
        }
        let mut destination = self.root.path().to_path_buf();
        let mut components = path.iter().peekable();
        while let Some(component) = components.next() {
            destination.push(component);
            if components.peek().is_none() {
                break;
            }
            if self.directories == MAX_DIRECTORIES {
                if !fs::symlink_metadata(&destination).is_ok_and(|entry| entry.is_dir()) {
                    return Err("ARCHIVE_CHECKOUT_LIMIT");
                }
                continue;
            }
            match DirBuilder::new().mode(0o700).create(&destination) {
                Ok(()) => self.directories += 1,
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(_) => return Err(WRITE_FAILED),
            }
        }

        // The directory belongs to this attempt. Only directories and exclusive regular
        // files are created inside it, and no tar permissions or link targets are applied.
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(destination)
            .map_err(|_| WRITE_FAILED)?;
        self.files += 1;
        self.written += size;
        Ok(file)
    }

    pub(crate) fn finish(self) -> Result<String, Error> {
        if !matches!(self.phase, Phase::End) {
            return Err(INVALID);
        }
        let path = self
            .root
            .path()
            .to_str()
            .ok_or("ARCHIVE_INVALID_PARENT")?
            .to_owned();
        let _ = self.root.keep();
        Ok(path)
    }
}

fn set_once<T>(slot: &mut Option<T>, value: T) -> Result<(), Error> {
    if slot.is_some() {
        return Err(INVALID);
    }
    *slot = Some(value);
    Ok(())
}

fn apply_pax(mut data: &[u8], mut local: Option<&mut Metadata>) -> Result<(), Error> {
    while !data.is_empty() {
        let separator = data.iter().position(|&byte| byte == b' ').ok_or(INVALID)?;
        let length = decimal(&data[..separator]).ok_or(INVALID)?;
        let length = usize::try_from(length).map_err(|_| INVALID)?;
        let (record, rest) = data.split_at_checked(length).ok_or(INVALID)?;
        let pair = record
            .get(separator + 1..)
            .and_then(|pair| pair.strip_suffix(b"\n"))
            .ok_or(INVALID)?;
        let equals = pair.iter().position(|&byte| byte == b'=').ok_or(INVALID)?;
        let (key, value) = (&pair[..equals], &pair[equals + 1..]);
        if key.is_empty() {
            return Err(INVALID);
        }
        let sparse = key.starts_with(b"GNU.sparse.")
            || key == b"SCHILY.realsize"
            || key == b"SCHILY.filetype" && value == b"sparse";
        match local.as_deref_mut() {
            Some(metadata) => match key {
                b"path" => set_once(&mut metadata.path, value.to_vec())?,
                b"size" => set_once(&mut metadata.size, decimal(value).ok_or(INVALID)?)?,
                _ => metadata.sparse |= sparse,
            },
            None if key == b"path" || key == b"size" || sparse => return Err(INVALID),
            None => {}
        }
        data = rest;
    }
    Ok(())
}

fn decimal(bytes: &[u8]) -> Option<u64> {
    if bytes.is_empty() || !bytes.iter().all(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(bytes).ok()?.parse().ok()
}

fn kept_path(path: &[u8]) -> Option<PathBuf> {
    if path.is_empty()
        || path.len() > MAX_PATH_BYTES
        || path.starts_with(b"/")
        || path.ends_with(b"/")
        || path.contains(&0)
        || path.contains(&b'\\')
    {
        return None;
    }
    let mut result = PathBuf::new();
    let mut last = &[][..];
    for (index, component) in path
        .split(|&byte| byte == b'/')
        .filter(|&part| !part.is_empty() && part != b".")
        .enumerate()
    {
        if index == MAX_COMPONENTS
            || component == b".."
            || component.len() > 255
            || index == 0 && component.get(1) == Some(&b':')
        {
            return None;
        }
        if index > 0 && skipped_directory(last) {
            return None;
        }
        result.push(OsStr::from_bytes(component));
        last = component;
    }
    let kept_name = matches!(
        last,
        b"package.json"
            | b"tsconfig.json"
            | b"pnpm-workspace.yaml"
            | b"Package.swift"
            | b"bind.yaml"
    ) || last
        .split(|&byte| byte == b'.')
        .next()
        .is_some_and(|stem| stem.eq_ignore_ascii_case(b"README"));
    let kept_extension = matches!(
        result.extension().map(OsStr::as_bytes),
        Some(b"ts" | b"tsx" | b"mts" | b"cts" | b"js" | b"jsx" | b"mjs" | b"cjs" | b"swift")
    );
    (kept_name || kept_extension).then_some(result)
}

fn skipped_directory(name: &[u8]) -> bool {
    [
        b"node_modules".as_slice(),
        b"dist",
        b"build",
        b".build",
        b"Pods",
        b"Carthage",
        b"DerivedData",
        b"vendor",
    ]
    .iter()
    .any(|directory| name.eq_ignore_ascii_case(directory))
}

#[cfg(test)]
mod tests;
