use super::{decode, encode, MeshResult, MAX_DECODED_BYTES};
use crate::MeshBytes;
use core::{ffi::c_void, slice};

// Independent fixtures generated with Python's gzip.compress(data, mtime=0).
const HELLO: &[u8] =
    b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
const ZEROES: &[u8] =
    b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\x01\x0d\x00\x00\x00\xc2\xa0\xf7\x4f\x6d\x0f\x07\x14\x00\x00\x00\xf0\x6e\x11\x00\x1c\xc7\x00\x10\x00\x00";

// Provide the runtime's copy operations for Cargo's standalone test harness.
#[no_mangle]
unsafe extern "C" fn mesh_bytes_copy_from(data: *const u8, len: u64) -> *mut MeshBytes {
    unsafe { mesh_string_new(data, len) }.cast()
}

#[no_mangle]
unsafe extern "C" fn mesh_string_new(data: *const u8, len: u64) -> *mut c_void {
    let value = unsafe { slice::from_raw_parts(data, len as usize) }.to_vec();
    Box::into_raw(Box::new(value)).cast()
}

fn result(result: MeshResult) -> Result<Vec<u8>, String> {
    let value = *unsafe { Box::from_raw(result.value.cast::<Vec<u8>>()) };
    match result.tag {
        0 => Ok(value),
        1 => Err(String::from_utf8(value).unwrap()),
        tag => panic!("unexpected Mesh Result tag {tag}"),
    }
}

#[test]
fn round_trips_binary_and_empty_input() {
    for input in [&[][..], &[0, 1, 255, 128, 0]] {
        let encoded = result(encode(input)).unwrap();
        assert!(encoded.starts_with(&[0x1f, 0x8b, 0x08]));
        assert_eq!(result(decode(&encoded, input.len() as i64)).unwrap(), input);
    }
}

#[test]
fn accepts_external_fixture_and_enforces_exact_limit() {
    assert_eq!(result(decode(HELLO, 5)).unwrap(), b"hello");
    assert_eq!(result(decode(ZEROES, 4096)).unwrap(), vec![0; 4096]);
    assert_eq!(
        result(decode(ZEROES, 4095)).unwrap_err(),
        "GZIP_OUTPUT_TOO_LARGE"
    );
    assert_eq!(
        result(decode(HELLO, 0)).unwrap_err(),
        "GZIP_OUTPUT_TOO_LARGE"
    );
}

#[test]
fn enforces_aggregate_limit_for_concatenated_members() {
    let empty = result(encode(&[])).unwrap();
    assert!(result(decode(&empty.repeat(2), 0)).unwrap().is_empty());
    assert_eq!(
        result(decode(&[empty.as_slice(), HELLO].concat(), 0)).unwrap_err(),
        "GZIP_OUTPUT_TOO_LARGE"
    );
    let members = [HELLO, empty.as_slice(), HELLO, empty.as_slice()].concat();
    assert_eq!(result(decode(&members, 10)).unwrap(), b"hellohello");
    assert_eq!(
        result(decode(&members, 9)).unwrap_err(),
        "GZIP_OUTPUT_TOO_LARGE"
    );
}

#[test]
fn enforces_the_maximum_supported_limit() {
    let limit = MAX_DECODED_BYTES as i64;
    let encoded = ZEROES.repeat(MAX_DECODED_BYTES / 4096);
    assert_eq!(
        result(decode(&encoded, limit)).unwrap(),
        vec![0; MAX_DECODED_BYTES]
    );
    let members = [encoded.as_slice(), HELLO].concat();
    assert_eq!(
        result(decode(&members, limit)).unwrap_err(),
        "GZIP_OUTPUT_TOO_LARGE"
    );
    assert_eq!(
        result(decode(HELLO, limit + 1)).unwrap_err(),
        "GZIP_INVALID_LIMIT"
    );
    assert_eq!(
        result(encode(&vec![0; MAX_DECODED_BYTES + 1])).unwrap_err(),
        "GZIP_INPUT_TOO_LARGE"
    );
}

#[test]
fn rejects_invalid_or_incomplete_streams() {
    for len in 0..HELLO.len() {
        assert_eq!(result(decode(&HELLO[..len], 5)).unwrap_err(), DECODE_ERROR);
    }

    let mut bad_crc = HELLO.to_vec();
    bad_crc[HELLO.len() - 8] ^= 1;
    let mut bad_size = HELLO.to_vec();
    bad_size[HELLO.len() - 4] ^= 1;
    // The same payload in a zlib wrapper and in a raw DEFLATE stream.
    let zlib = b"\x78\x9c\xcb\x48\xcd\xc9\xc9\x07\x00\x06\x2c\x02\x15";
    for invalid in [
        bad_crc,
        bad_size,
        zlib.to_vec(),
        zlib[2..zlib.len() - 4].to_vec(),
        [HELLO, &HELLO[..15]].concat(),
        [HELLO, &[0]].concat(),
        b"garbage".to_vec(),
    ] {
        assert_eq!(result(decode(&invalid, 20)).unwrap_err(), DECODE_ERROR);
    }
    assert_eq!(result(decode(HELLO, -1)).unwrap_err(), "GZIP_INVALID_LIMIT");
}

const DECODE_ERROR: &str = "GZIP_DECODE_FAILED";
