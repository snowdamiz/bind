use super::*;
use std::fs::File;
use std::io::{self, Read, Write};
use tar::{Builder, EntryType, Header};
use tempfile::TempDir;
use zlib_rs::{Deflate, DeflateFlush};

struct Gzip<W> {
    output: W,
    encoder: Deflate,
}

impl<W: Write> Gzip<W> {
    fn new(output: W, level: i32) -> Self {
        Self {
            output,
            encoder: Deflate::new(level, true, 31),
        }
    }

    fn encode(&mut self, input: &[u8], flush: DeflateFlush) -> io::Result<(Status, usize)> {
        let mut output = [0; 32 * 1024];
        let before_in = self.encoder.total_in();
        let before_out = self.encoder.total_out();
        let status = self.encoder.compress(input, &mut output, flush).unwrap();
        let produced = (self.encoder.total_out() - before_out) as usize;
        self.output.write_all(&output[..produced])?;
        Ok((status, (self.encoder.total_in() - before_in) as usize))
    }

    fn finish(mut self) -> W {
        while self.encode(&[], DeflateFlush::Finish).unwrap().0 != Status::StreamEnd {}
        self.output
    }
}

impl<W: Write> Write for Gzip<W> {
    fn write(&mut self, input: &[u8]) -> io::Result<usize> {
        self.encode(input, DeflateFlush::NoFlush)
            .map(|(_, consumed)| consumed)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.output.flush()
    }
}

fn append<W: Write>(builder: &mut Builder<W>, path: &str, data: &[u8]) {
    let mut header = Header::new_ustar();
    header.set_mode(0o777);
    header.set_size(data.len() as u64);
    builder.append_data(&mut header, path, data).unwrap();
}

fn raw<W: Write>(builder: &mut Builder<W>, path: &[u8], kind: u8, size: u64, body: impl Read) {
    let mut header = Header::new_gnu();
    header.as_mut_bytes()[..path.len()].copy_from_slice(path);
    header.set_entry_type(EntryType::new(kind));
    header.set_size(size);
    header.set_cksum();
    builder.append(&header, body).unwrap();
}

fn open(parent: &TempDir) -> Archive {
    Archive::open(parent.path().as_os_str().as_encoded_bytes()).unwrap()
}

fn decode(bytes: &[u8], parent: &TempDir, chunk: usize) -> Result<String, Error> {
    let mut archive = open(parent);
    for data in bytes.chunks(chunk) {
        archive.push(data)?;
    }
    archive.close(true)
}

fn gzip(input: &[u8]) -> Vec<u8> {
    let mut gzip = Gzip::new(Vec::new(), 0);
    gzip.write_all(input).unwrap();
    gzip.finish()
}

#[test]
fn keeps_repository_files_and_skips_unsafe_or_unsupported_entries() {
    let parent = tempfile::tempdir().unwrap();
    let mut tar = Builder::new(Gzip::new(Vec::new(), 0));
    for name in [
        "src/a.ts",
        "src/b.tsx",
        "src/c.mts",
        "src/d.cts",
        "src/e.js",
        "src/f.jsx",
        "src/g.mjs",
        "src/h.cjs",
        "src/i.swift",
        "package.json",
        "tsconfig.json",
        "src/tsconfig.json",
        "pnpm-workspace.yaml",
        "Package.swift",
        "bind.yaml",
        "README.md",
    ] {
        append(&mut tar, &format!("checkout/{name}"), name.as_bytes());
    }
    raw(&mut tar, b"checkout/src/empty.ts", b'0', 0, io::empty());
    for path in [
        b"../escape.ts".as_slice(),
        b"/absolute.ts",
        b"checkout/src/../../escape.ts",
        b"C:/absolute.ts",
        b"checkout/bad\\escape.ts",
        b"checkout/asset.png",
        b"checkout/other.json",
        b"checkout/node_modules/dependency/tsconfig.json",
        b"checkout/vendor/no.ts",
        b"checkout/Pods/no.swift",
        b"checkout/dist/no.js",
        b"checkout/node_modules/no.js",
        b"checkout/build/no.ts",
        b"checkout/.build/no.ts",
        b"checkout/Carthage/no.swift",
        b"checkout/DerivedData/no.swift",
    ] {
        raw(&mut tar, path, b'0', 1, &b"x"[..]);
    }
    for (kind, name) in [
        (b'1', b"checkout/hard.ts"),
        (b'2', b"checkout/link.ts"),
        (b'3', b"checkout/char.ts"),
        (b'4', b"checkout/blok.ts"),
        (b'5', b"checkout/dirs.ts"),
        (b'6', b"checkout/fifo.ts"),
        (b'7', b"checkout/cont.ts"),
        (b'S', b"checkout/spar.ts"),
    ] {
        raw(&mut tar, name, kind, 0, io::empty());
    }
    let oversized = 17 * 1024 * 1024;
    raw(
        &mut tar,
        b"checkout/too-big.ts",
        b'0',
        oversized,
        io::repeat(b'X').take(oversized),
    );
    append(&mut tar, "checkout/boundary.ts", &vec![b'b'; 1 << 20]);
    let bytes = tar.into_inner().unwrap().finish();

    let root = decode(&bytes, &parent, 8192).unwrap();
    let checkout = Path::new(&root).join("checkout");
    assert_eq!(
        fs::metadata(&root).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(&checkout).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(checkout.join("src/a.ts"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    assert_eq!(
        fs::read(checkout.join("src/i.swift")).unwrap(),
        b"src/i.swift"
    );
    assert_eq!(fs::read(checkout.join("src/empty.ts")).unwrap(), b"");
    assert_eq!(
        fs::read(checkout.join("boundary.ts")).unwrap(),
        vec![b'b'; 1 << 20]
    );
    assert_eq!(
        fs::read(checkout.join("tsconfig.json")).unwrap(),
        b"tsconfig.json"
    );
    assert_eq!(
        fs::read(checkout.join("src/tsconfig.json")).unwrap(),
        b"src/tsconfig.json"
    );
    assert_eq!(fs::read_dir(&checkout).unwrap().count(), 8);
    assert_eq!(fs::read_dir(checkout.join("src")).unwrap().count(), 11);
    assert_eq!(fs::read_dir(&parent).unwrap().count(), 1);
}

#[test]
fn handles_git_pax_and_gnu_names_at_every_byte_boundary() {
    let parent = tempfile::tempdir().unwrap();
    let mut tar = Builder::new(Vec::new());
    raw(&mut tar, b"global", b'g', 13, &b"13 comment=a\n"[..]);
    let long_path = format!("prefix/{}/pax\nname.ts", "a".repeat(110));
    tar.append_pax_extensions([("path", long_path.as_bytes()), ("size", &b"1"[..])])
        .unwrap();
    raw(&mut tar, b"ignored", b'0', 1, &b"p"[..]);
    let gnu_path = format!("prefix/{}/gnu.swift", "b".repeat(110));
    let gnu_name = format!("{gnu_path}\0");
    raw(
        &mut tar,
        b"././@LongLink",
        b'L',
        gnu_name.len() as u64,
        gnu_name.as_bytes(),
    );
    raw(&mut tar, b"ignored", b'0', 1, &b"g"[..]);
    tar.append_pax_extensions([("path", &b"prefix/../../escape.ts"[..])])
        .unwrap();
    append(&mut tar, "prefix/fallback.ts", b"d");
    tar.append_pax_extensions([("GNU.sparse.major", &b"1"[..])])
        .unwrap();
    append(&mut tar, "prefix/sparse.ts", b"s");
    let bytes = gzip(&tar.into_inner().unwrap());
    let root = decode(&bytes, &parent, 1).unwrap();
    assert_eq!(fs::read(Path::new(&root).join(long_path)).unwrap(), b"p");
    assert_eq!(fs::read(Path::new(&root).join(gnu_path)).unwrap(), b"g");
    assert_eq!(
        fs::read_dir(Path::new(&root).join("prefix"))
            .unwrap()
            .count(),
        2
    );
    assert_eq!(fs::read_dir(&parent).unwrap().count(), 1);
}

#[test]
fn invalid_streams_and_duplicate_paths_remove_partial_checkout() {
    let parent = tempfile::tempdir().unwrap();
    let mut tar = Builder::new(Vec::new());
    append(&mut tar, "src/a.ts", b"a");
    let tar = tar.into_inner().unwrap();
    let mut bad_header = tar.clone();
    bad_header[0] ^= 1;
    let mut bad_trailer = gzip(&tar);
    let crc = bad_trailer.len() - 8;
    bad_trailer[crc] ^= 1;
    let mut trailing = gzip(&tar);
    trailing.push(1);
    let full = gzip(&tar);
    for (bytes, expected) in [
        (gzip(&bad_header), "ARCHIVE_TAR_INVALID"),
        (gzip(&tar[..512 * 3]), "ARCHIVE_TAR_INVALID"),
        (gzip(&tar[..512 * 4 - 1]), "ARCHIVE_TAR_INVALID"),
        (Vec::new(), "ARCHIVE_GZIP_INCOMPLETE"),
        (bad_trailer, "ARCHIVE_GZIP_INVALID"),
        (trailing, "ARCHIVE_GZIP_INVALID"),
        (full[..full.len() - 1].to_vec(), "ARCHIVE_GZIP_INCOMPLETE"),
    ] {
        assert_eq!(decode(&bytes, &parent, 211), Err(expected));
    }
    let mut tar = Builder::new(Vec::new());
    append(&mut tar, "src/a.ts", b"a");
    raw(&mut tar, b"src/./a.ts", b'0', 1, &b"b"[..]);
    assert_eq!(
        decode(&gzip(&tar.into_inner().unwrap()), &parent, 8192),
        Err("ARCHIVE_WRITE_FAILED")
    );

    let mut aborted = open(&parent);
    aborted.push(&full).unwrap();
    assert_eq!(aborted.close(false), Err("ARCHIVE_STREAM_ABORTED"));
    assert_eq!(fs::read_dir(&parent).unwrap().count(), 0);
}

#[test]
fn bounds_pax_metadata_and_gzip_expansion() {
    let parent = tempfile::tempdir().unwrap();
    let mut tar = Builder::new(Vec::new());
    raw(
        &mut tar,
        b"pax",
        b'x',
        16 * 1024 + 1,
        io::repeat(b'X').take(16 * 1024 + 1),
    );
    assert_eq!(
        decode(&gzip(&tar.into_inner().unwrap()), &parent, 8192),
        Err("ARCHIVE_METADATA_LIMIT")
    );

    let mut tar = Builder::new(Gzip::new(Vec::new(), 6));
    let size = 32 * 1024 * 1024;
    raw(
        &mut tar,
        b"too-big.ts",
        b'0',
        size,
        io::repeat(b'X').take(size),
    );
    assert_eq!(
        decode(&tar.into_inner().unwrap().finish(), &parent, 8192),
        Err("ARCHIVE_EXPANSION_LIMIT")
    );
    assert_eq!(fs::read_dir(&parent).unwrap().count(), 0);
}

#[test]
#[ignore = "writes a generated 500 MB tarball and checkout"]
fn large_checkout() {
    let parent = tempfile::tempdir().unwrap();
    let fixture = parent.path().join("local.tar.gz");
    let mut tar = Builder::new(Gzip::new(File::create(&fixture).unwrap(), 0));
    let mut data = vec![0; 1_000_000];
    for i in 0_u32..500 {
        data[..4].copy_from_slice(&i.to_le_bytes());
        append(&mut tar, &format!("repo/src/{i}.ts"), &data);
    }
    let wire_bytes = tar.into_inner().unwrap().finish().metadata().unwrap().len();
    assert!(wire_bytes >= 500_000_000);
    let mut file = File::open(fixture).unwrap();
    let mut input = [0; 8192];
    let mut archive = open(&parent);
    loop {
        let count = file.read(&mut input).unwrap();
        if count == 0 {
            break;
        }
        archive.push(&input[..count]).unwrap();
    }
    let root = archive.close(true).unwrap();
    let source = Path::new(&root).join("repo/src");
    assert_eq!(fs::read_dir(&source).unwrap().count(), 500);
    let mut restored = vec![0; data.len()];
    for i in 0_u32..500 {
        data[..4].copy_from_slice(&i.to_le_bytes());
        let mut file = File::open(source.join(format!("{i}.ts"))).unwrap();
        assert_eq!(file.metadata().unwrap().len(), data.len() as u64);
        file.read_exact(&mut restored).unwrap();
        assert_eq!(restored, data);
    }
    println!(
        "{wire_bytes} gzip bytes read in 8 KiB chunks, 500000000 bytes verified across 500 files"
    );
    #[cfg(target_os = "linux")]
    {
        let status = fs::read_to_string("/proc/self/status").unwrap();
        println!(
            "{}",
            status
                .lines()
                .find(|line| line.starts_with("VmHWM:"))
                .unwrap()
        );
    }
}
