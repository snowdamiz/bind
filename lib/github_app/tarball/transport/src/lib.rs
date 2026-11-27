use std::ffi::c_void;
use std::io::{self, Read};
use std::time::Duration;
use std::{ptr, slice, str};

use http_body_util::{BodyExt, Empty};
use hyper::{Request, StatusCode, body::Bytes, header::HeaderMap};
use hyper_rustls::HttpsConnectorBuilder;
use hyper_util::{
    client::legacy::{Client, connect::HttpConnector},
    rt::TokioExecutor,
};

const REQUEST_LIMIT: usize = 4608;
const CHUNK_BYTES: usize = 8192;
const MAX_ARCHIVE_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const CODELOAD_ORIGIN: &str = "https://codeload.github.com";
const STREAM_ERROR: Error = "TARBALL_HTTP_STREAM";

type Error = &'static str;

// Mesh ABI 1 stores a u64 byte count immediately before the Bytes payload.
#[repr(C)]
struct MeshBytes {
    len: u64,
}

#[repr(C)]
struct MeshResult {
    tag: u8,
    value: *mut c_void,
}

#[repr(C)]
struct Chunk {
    len: u64,
    data: [u8; CHUNK_BYTES],
}

unsafe extern "C" {
    fn mesh_string_new(data: *const u8, len: u64) -> *mut c_void;
    fn bind_mesh_archive_push(handle: i64, chunk: *const MeshBytes) -> bool;
}

fn mesh_string(value: &str) -> *mut c_void {
    unsafe { mesh_string_new(value.as_ptr(), value.len() as u64) }
}

fn read_request() -> Result<String, Error> {
    let core_limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    if unsafe { libc::setrlimit(libc::RLIMIT_CORE, &core_limit) } != 0 {
        return Err("TARBALL_PROCESS_LIMIT");
    }
    let mut request = Vec::new();
    io::stdin()
        .lock()
        .take((REQUEST_LIMIT + 1) as u64)
        .read_to_end(&mut request)
        .map_err(|_| "TARBALL_INPUT")?;
    if request.len() > REQUEST_LIMIT {
        return Err("TARBALL_INPUT");
    }
    String::from_utf8(request).map_err(|_| "TARBALL_INPUT")
}

#[unsafe(no_mangle)]
extern "C" fn bind_tarball_read_request() -> MeshResult {
    match read_request() {
        Ok(request) => MeshResult {
            tag: 0,
            value: mesh_string(&request),
        },
        Err(code) => MeshResult {
            tag: 1,
            value: mesh_string(code),
        },
    }
}

fn body_length(headers: &HeaderMap) -> Result<Option<u64>, Error> {
    // The HTTP message must end independently of the gzip stream.
    const INVALID: Error = "TARBALL_HTTP_FRAMING";
    let mut lengths = headers.get_all("content-length").iter();
    let mut encodings = headers.get_all("transfer-encoding").iter();
    if headers.contains_key("content-range") || headers.contains_key("content-encoding") {
        return Err(INVALID);
    }
    match (lengths.next(), encodings.next()) {
        (Some(length), None) if lengths.next().is_none() => {
            let length = length
                .to_str()
                .map_err(|_| INVALID)?
                .parse::<u64>()
                .map_err(|_| INVALID)?;
            if length == 0 || length > MAX_ARCHIVE_BYTES {
                return Err(INVALID);
            }
            Ok(Some(length))
        }
        (None, Some(encoding))
            if encoding.as_bytes().eq_ignore_ascii_case(b"chunked")
                && encodings.next().is_none() =>
        {
            Ok(None)
        }
        _ => Err(INVALID),
    }
}

async fn stream(handle: i64, location: &str) -> Result<(), Error> {
    let target = location
        .strip_prefix(CODELOAD_ORIGIN)
        .filter(|target| target.starts_with('/'))
        .ok_or("TARBALL_LOCATION")?;

    #[cfg(feature = "loopback-fixture")]
    let origin = {
        let port = std::env::var("BIND_TARBALL_FIXTURE_PORT")
            .ok()
            .and_then(|port| port.parse::<u16>().ok())
            .filter(|port| *port != 0)
            .ok_or("TARBALL_FIXTURE_PORT")?;
        format!("http://127.0.0.1:{port}")
    };
    #[cfg(not(feature = "loopback-fixture"))]
    let origin = CODELOAD_ORIGIN;

    let mut tcp = HttpConnector::new();
    tcp.enforce_http(false);
    tcp.set_connect_timeout(Some(Duration::from_secs(10)));
    let https = HttpsConnectorBuilder::new().with_webpki_roots();
    #[cfg(feature = "loopback-fixture")]
    let https = https.https_or_http();
    #[cfg(not(feature = "loopback-fixture"))]
    let https = https.https_only();
    let client = Client::builder(TokioExecutor::new())
        .retry_canceled_requests(false)
        .http1_max_buf_size(16 * 1024)
        .build(https.enable_http1().wrap_connector(tcp));
    let request = Request::get(format!("{origin}{target}"))
        .header("User-Agent", "bind-github-tarball/0.1")
        .header("Accept-Encoding", "identity")
        .body(Empty::<Bytes>::new())
        .map_err(|_| "TARBALL_LOCATION")?;
    let response = tokio::time::timeout(Duration::from_secs(15), client.request(request))
        .await
        .map_err(|_| STREAM_ERROR)?
        .map_err(|_| STREAM_ERROR)?;
    if response.status() != StatusCode::OK {
        return Err("TARBALL_HTTP_STATUS");
    }
    let length = body_length(response.headers())?;
    let mut body = response.into_body();
    let mut chunk = Chunk {
        len: 0,
        data: [0; CHUNK_BYTES],
    };
    let mut received = 0;
    while let Some(frame) = body.frame().await {
        let Ok(data) = frame.map_err(|_| STREAM_ERROR)?.into_data() else {
            continue;
        };
        received += data.len() as u64;
        if received > MAX_ARCHIVE_BYTES {
            return Err(STREAM_ERROR);
        }
        for payload in data.chunks(CHUNK_BYTES) {
            chunk.len = payload.len() as u64;
            chunk.data[..payload.len()].copy_from_slice(payload);
            if !unsafe { bind_mesh_archive_push(handle, ptr::from_ref(&chunk).cast()) } {
                return Err("TARBALL_ARCHIVE_PUSH");
            }
        }
    }
    if length.is_some_and(|expected| received != expected) {
        return Err(STREAM_ERROR);
    }
    Ok(())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn bind_tarball_stream_archive(
    handle: i64,
    location: *const MeshBytes,
) -> *mut c_void {
    if location.is_null() {
        return mesh_string("TARBALL_LOCATION");
    }
    let len = unsafe { (*location).len };
    if len > 4096 {
        return mesh_string("TARBALL_LOCATION");
    }
    let bytes = unsafe { slice::from_raw_parts(location.add(1).cast(), len as usize) };
    let result = str::from_utf8(bytes)
        .map_err(|_| "TARBALL_LOCATION")
        .and_then(|location| {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| STREAM_ERROR)?;
            let result = runtime.block_on(async {
                tokio::time::timeout(Duration::from_secs(120), stream(handle, location))
                    .await
                    .map_err(|_| STREAM_ERROR)?
            });
            runtime.shutdown_background();
            result
        });
    mesh_string(result.err().unwrap_or(""))
}
