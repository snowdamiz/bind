use super::{
    bind_mesh_codec_zstd_decode, bind_mesh_codec_zstd_encode, decode, encode, MeshBytes,
    MeshResult, MAX_DECODED_BYTES,
};
use core::{ffi::c_void, ptr, slice};

// The Rust tests provide the two Mesh runtime copy operations.
#[no_mangle]
unsafe extern "C" fn mesh_bytes_copy_from(data: *const u8, len: u64) -> *mut MeshBytes {
    unsafe { mesh_string_new(data, len) }.cast()
}

#[no_mangle]
unsafe extern "C" fn mesh_string_new(data: *const u8, len: u64) -> *mut c_void {
    let value = unsafe { slice::from_raw_parts(data, len as usize) }.to_vec();
    Box::into_raw(Box::new(value)).cast()
}

fn into_result(result: MeshResult) -> Result<Vec<u8>, String> {
    let bytes = *unsafe { Box::from_raw(result.value.cast::<Vec<u8>>()) };
    match result.tag {
        0 => Ok(bytes),
        1 => Err(String::from_utf8(bytes).unwrap()),
        tag => panic!("unexpected Mesh Result tag {tag}"),
    }
}

#[test]
fn round_trips_binary_and_empty_input() {
    for input in [&[][..], &[0, 1, 255, 128, 0]] {
        let encoded = into_result(encode(input)).unwrap();
        assert!(encoded.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]));
        assert_eq!(
            into_result(decode(&encoded, input.len() as i64)).unwrap(),
            input
        );
    }
}

#[test]
fn accepts_an_external_frame_and_enforces_the_combined_limit() {
    let frame = b"\x28\xb5\x2f\xfd\x04\x58\x29\x00\x00hello\xa3\x6d\x9f\x88";
    let frames = frame.repeat(2);
    assert_eq!(into_result(decode(&frames, 10)).unwrap(), b"hellohello");
    assert_eq!(
        into_result(decode(&frames, 9)).unwrap_err(),
        "ZSTD_OUTPUT_TOO_LARGE"
    );
    assert_eq!(
        into_result(decode(&frame[..frame.len() - 1], 5)).unwrap_err(),
        "ZSTD_DECODE_FAILED"
    );
}

#[test]
fn rejects_input_and_limits_above_the_maximum() {
    let input = vec![0; MAX_DECODED_BYTES + 1];
    assert_eq!(
        into_result(encode(&input)).unwrap_err(),
        "ZSTD_INPUT_TOO_LARGE"
    );
    assert_eq!(
        into_result(decode(&[], input.len() as i64)).unwrap_err(),
        "ZSTD_INVALID_LIMIT"
    );
}

#[test]
fn rejects_null_bytes_at_both_entry_points() {
    let encoded = unsafe { bind_mesh_codec_zstd_encode(ptr::null()) };
    let decoded = unsafe { bind_mesh_codec_zstd_decode(ptr::null(), 0) };
    assert_eq!(into_result(encoded).unwrap_err(), "ZSTD_INVALID_INPUT");
    assert_eq!(into_result(decoded).unwrap_err(), "ZSTD_INVALID_INPUT");
}
