mod gzip;
mod otlp;

use core::ffi::c_void;
use core::slice;

use zstd_safe::{DCtx, DParameter, FrameHeaderStatus, InBuffer, OutBuffer};

const MAX_WINDOW_LOG: u32 = 24;
const MAX_DECODED_BYTES: usize = 1 << MAX_WINDOW_LOG;
const COMPRESSION_LEVEL: i32 = 3;
const DECODE_FAILED: &str = "ZSTD_DECODE_FAILED";
const ENCODE_FAILED: &str = "ZSTD_ENCODE_FAILED";

// Mesh ABI 1 stores a u64 length followed immediately by the payload.
#[repr(C)]
pub struct MeshBytes {
    len: u64,
}

#[repr(C)]
pub struct MeshResult {
    tag: u8,
    value: *mut c_void,
}

unsafe extern "C" {
    fn mesh_bytes_copy_from(data: *const u8, len: u64) -> *mut MeshBytes;
    fn mesh_string_new(data: *const u8, len: u64) -> *mut c_void;
    fn calloc(count: usize, size: usize) -> *mut c_void;
    fn free(pointer: *mut c_void);
}

fn mesh_error(message: &str) -> MeshResult {
    MeshResult {
        tag: 1,
        value: unsafe { mesh_string_new(message.as_ptr(), message.len() as u64) },
    }
}

fn mesh_output(response: Vec<u8>) -> MeshResult {
    MeshResult {
        tag: 0,
        value: unsafe { mesh_bytes_copy_from(response.as_ptr(), response.len() as u64) }.cast(),
    }
}

unsafe fn run_codec(
    input: *const MeshBytes,
    invalid_input: &str,
    codec: impl FnOnce(&[u8]) -> MeshResult,
) -> MeshResult {
    if input.is_null() {
        return mesh_error(invalid_input);
    }
    let len = unsafe { (*input).len };
    if len > (isize::MAX as usize - core::mem::size_of::<MeshBytes>()) as u64 {
        return mesh_error(invalid_input);
    }
    // The caller lends the entire allocation for this call.
    let bytes = unsafe { slice::from_raw_parts(input.add(1).cast(), len as usize) };
    codec(bytes)
}

fn with_output(
    capacity: usize,
    allocation_error: &str,
    write: impl FnOnce(&mut [u8]) -> Result<usize, &'static str>,
) -> MeshResult {
    let allocation = unsafe { calloc(capacity, 1) };
    if allocation.is_null() {
        return mesh_error(allocation_error);
    }
    let output = unsafe { slice::from_raw_parts_mut(allocation.cast(), capacity) };
    let result = match write(output) {
        Ok(written) => MeshResult {
            tag: 0,
            value: unsafe { mesh_bytes_copy_from(output.as_ptr(), written as u64) }.cast(),
        },
        Err(error) => mesh_error(error),
    };
    unsafe { free(allocation) };
    result
}

fn decode_limit(max_output_bytes: i64) -> Option<usize> {
    usize::try_from(max_output_bytes)
        .ok()
        .filter(|&limit| limit <= MAX_DECODED_BYTES)
}

fn encode(input: &[u8]) -> MeshResult {
    if input.len() > MAX_DECODED_BYTES {
        return mesh_error("ZSTD_INPUT_TOO_LARGE");
    }
    with_output(
        zstd_safe::compress_bound(input.len()),
        ENCODE_FAILED,
        |output| zstd_safe::compress(output, input, COMPRESSION_LEVEL).map_err(|_| ENCODE_FAILED),
    )
}

fn decode(input: &[u8], max_output_bytes: i64) -> MeshResult {
    let Some(limit) = decode_limit(max_output_bytes) else {
        return mesh_error("ZSTD_INVALID_LIMIT");
    };
    if input.is_empty() {
        return mesh_error(DECODE_FAILED);
    }

    // One extra byte distinguishes a stream that fills the limit from one
    // that exceeds it, even when the frame omits the decompressed size.
    with_output(limit + 1, DECODE_FAILED, |output| {
        let mut decoder = DCtx::try_create().ok_or(DECODE_FAILED)?;
        decoder
            .set_parameter(DParameter::WindowLogMax(MAX_WINDOW_LOG))
            .map_err(|_| DECODE_FAILED)?;
        let input_len = input.len();
        let mut input = InBuffer::around(input);
        let mut output = OutBuffer::around(output);
        let mut remaining = 0;
        loop {
            if remaining == 0 {
                // zstd's single-pass path can bypass its streaming window limit.
                let header = zstd_safe::get_frame_header(&input.src[input.pos()..])
                    .map_err(|_| DECODE_FAILED)?;
                let FrameHeaderStatus::Complete(header) = header else {
                    return Err(DECODE_FAILED);
                };
                if header.windowSize > MAX_DECODED_BYTES as u64 {
                    return Err(DECODE_FAILED);
                }
            }
            let before = (input.pos(), output.pos());
            remaining = decoder
                .decompress_stream(&mut output, &mut input)
                .map_err(|_| DECODE_FAILED)?;
            if output.pos() > limit {
                return Err("ZSTD_OUTPUT_TOO_LARGE");
            }
            if remaining == 0 && input.pos() == input_len {
                return Ok(output.pos());
            }
            if before == (input.pos(), output.pos()) {
                return Err(DECODE_FAILED);
            }
        }
    })
}

/// # Safety
/// `input` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_zstd_encode(input: *const MeshBytes) -> MeshResult {
    unsafe { run_codec(input, "ZSTD_INVALID_INPUT", encode) }
}

/// # Safety
/// `input` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_zstd_decode(
    input: *const MeshBytes,
    max_output_bytes: i64,
) -> MeshResult {
    unsafe {
        run_codec(input, "ZSTD_INVALID_INPUT", |input| {
            decode(input, max_output_bytes)
        })
    }
}

/// # Safety
/// `input` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_gzip_encode(input: *const MeshBytes) -> MeshResult {
    unsafe { run_codec(input, "GZIP_INVALID_INPUT", gzip::encode) }
}

/// # Safety
/// `input` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_gzip_decode(
    input: *const MeshBytes,
    max_output_bytes: i64,
) -> MeshResult {
    unsafe {
        run_codec(input, "GZIP_INVALID_INPUT", |input| {
            gzip::decode(input, max_output_bytes)
        })
    }
}

/// # Safety
/// `input` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_otlp_decode_logs(
    input: *const MeshBytes,
    authenticated_project_id: i64,
    received_at_ns: i64,
) -> MeshResult {
    unsafe {
        run_codec(input, "OTLP_INVALID_INPUT", |input| {
            match otlp::decode(input, authenticated_project_id, received_at_ns) {
                Ok(response) => mesh_output(response),
                Err(error) => mesh_error(error),
            }
        })
    }
}

/// # Safety
/// `input` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_otlp_decode_json_logs(
    input: *const MeshBytes,
    authenticated_project_id: i64,
    received_at_ns: i64,
) -> MeshResult {
    unsafe {
        run_codec(
            input,
            "OTLP_INVALID_INPUT",
            |input| match otlp::decode_json(input, authenticated_project_id, received_at_ns) {
                Ok(response) => mesh_output(response),
                Err(error) => mesh_error(error),
            },
        )
    }
}

/// # Safety
/// `message` must be null or a live Mesh ABI 1 Bytes allocation for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_codec_otlp_protobuf_response(
    message: *const MeshBytes,
    status: i64,
    rejected: i64,
) -> MeshResult {
    unsafe {
        run_codec(
            message,
            "OTLP_INVALID_INPUT",
            |input| match core::str::from_utf8(input) {
                Ok(message) => mesh_output(otlp::protobuf_response(status, rejected, message)),
                Err(_) => mesh_error("OTLP_INVALID_INPUT"),
            },
        )
    }
}
