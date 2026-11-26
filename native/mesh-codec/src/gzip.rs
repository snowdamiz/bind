use core::mem::size_of;

use libz_rs_sys as zlib;

use super::{decode_limit, mesh_error, with_output, MeshResult, MAX_DECODED_BYTES};

const COMPRESSION_LEVEL: i32 = 3;
const GZIP_WINDOW_BITS: i32 = 16 + 15;
const DEFAULT_MEM_LEVEL: i32 = 8;
const STREAM_SIZE: i32 = size_of::<zlib::z_stream>() as i32;
const ENCODE_FAILED: &str = "GZIP_ENCODE_FAILED";
const DECODE_FAILED: &str = "GZIP_DECODE_FAILED";

pub(super) fn encode(input: &[u8]) -> MeshResult {
    if input.len() > MAX_DECODED_BYTES {
        return mesh_error("GZIP_INPUT_TOO_LARGE");
    }

    let mut stream = zlib::z_stream::default();
    let status = unsafe {
        zlib::deflateInit2_(
            &mut stream,
            COMPRESSION_LEVEL,
            zlib::Z_DEFLATED,
            GZIP_WINDOW_BITS,
            DEFAULT_MEM_LEVEL,
            zlib::Z_DEFAULT_STRATEGY,
            zlib::zlibVersion(),
            STREAM_SIZE,
        )
    };
    if status != zlib::Z_OK {
        return mesh_error(ENCODE_FAILED);
    }

    let capacity = unsafe { zlib::deflateBound_z(&mut stream, input.len()) };
    let result = with_output(capacity, ENCODE_FAILED, |output| {
        stream.next_in = input.as_ptr();
        stream.avail_in = input.len() as u32;
        stream.next_out = output.as_mut_ptr();
        stream.avail_out = output.len() as u32;
        match unsafe { zlib::deflate(&mut stream, zlib::Z_FINISH) } {
            zlib::Z_STREAM_END => Ok(stream.total_out as usize),
            _ => Err(ENCODE_FAILED),
        }
    });
    unsafe { zlib::deflateEnd(&mut stream) };
    result
}

pub(super) fn decode(input: &[u8], max_output_bytes: i64) -> MeshResult {
    let Some(limit) = decode_limit(max_output_bytes) else {
        return mesh_error("GZIP_INVALID_LIMIT");
    };
    if input.is_empty() {
        return mesh_error(DECODE_FAILED);
    }

    // The extra byte detects overflow while allowing the trailer to be read at the limit.
    with_output(limit + 1, DECODE_FAILED, |output| {
        let mut stream = zlib::z_stream::default();
        let status = unsafe {
            zlib::inflateInit2_(
                &mut stream,
                GZIP_WINDOW_BITS,
                zlib::zlibVersion(),
                STREAM_SIZE,
            )
        };
        if status != zlib::Z_OK {
            return Err(DECODE_FAILED);
        }
        let result = decode_members(&mut stream, input, output);
        unsafe { zlib::inflateEnd(&mut stream) };
        result
    })
}

fn decode_members(
    stream: &mut zlib::z_stream,
    mut input: &[u8],
    output: &mut [u8],
) -> Result<usize, &'static str> {
    stream.next_out = output.as_mut_ptr();
    stream.avail_out = output.len() as u32;

    loop {
        let available = input.len().min(u32::MAX as usize) as u32;
        stream.next_in = input.as_ptr();
        stream.avail_in = available;
        let before_out = stream.avail_out;

        let status = unsafe { zlib::inflate(stream, zlib::Z_NO_FLUSH) };
        if stream.avail_out == 0 {
            return Err("GZIP_OUTPUT_TOO_LARGE");
        }

        let consumed = (available - stream.avail_in) as usize;
        input = &input[consumed..];
        match status {
            zlib::Z_STREAM_END if input.is_empty() => {
                return Ok(output.len() - stream.avail_out as usize);
            }
            zlib::Z_STREAM_END => {
                if unsafe { zlib::inflateReset(stream) } != zlib::Z_OK {
                    return Err(DECODE_FAILED);
                }
            }
            zlib::Z_OK if consumed != 0 || stream.avail_out < before_out => {}
            _ => return Err(DECODE_FAILED),
        }
    }
}

#[cfg(test)]
mod tests;
