use core::{ffi::c_void, mem, slice};

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use pkcs1::RsaPublicKey;
use ring::{
    rand::SystemRandom,
    signature::{RsaKeyPair, RsaPublicKeyComponents, RSA_PKCS1_2048_8192_SHA256, RSA_PKCS1_SHA256},
};
use serde::Deserialize;
use serde_json::Value;
use spki::{
    der::{asn1::AnyRef, Decode},
    ObjectIdentifier, SubjectPublicKeyInfoRef,
};
use zeroize::Zeroizing;

#[cfg(not(panic = "unwind"))]
compile_error!("mesh-rs256 must use the same unwind panic strategy as the Mesh runtimes");

const RSA_ENCRYPTION: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.2.840.113549.1.1.1");
const JWT_HEADER: &[u8] = br#"{"alg":"RS256","typ":"JWT"}"#;
const MAX_PEM_BYTES: usize = 8 * 1024;
const MAX_CLAIMS_BYTES: usize = 16 * 1024;
const MAX_TOKEN_BYTES: usize = 32 * 1024;

const INVALID_KEY: &str = "RS256_INVALID_KEY";
const INVALID_CLAIMS: &str = "RS256_INVALID_CLAIMS";
const INVALID_TOKEN: &str = "RS256_INVALID_TOKEN";
const INVALID_SIGNATURE: &str = "RS256_INVALID_SIGNATURE";
const SIGN_FAILED: &str = "RS256_SIGN_FAILED";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct JwtHeader {
    alg: String,
    typ: Option<String>,
}

fn decode_pem(pem: &[u8]) -> Result<(&str, Vec<u8>), &'static str> {
    if pem.len() > MAX_PEM_BYTES {
        return Err(INVALID_KEY);
    }
    pem_rfc7468::decode_vec(pem.trim_ascii()).map_err(|_| INVALID_KEY)
}

fn check_modulus(modulus: &[u8]) -> Result<(), &'static str> {
    // ring rounds its 2048-bit minimum up to a byte boundary.
    match modulus.len() {
        256 if modulus[0] & 0x80 != 0 => Ok(()),
        257..=512 => Ok(()),
        _ => Err(INVALID_KEY),
    }
}

fn check_claims(claims: &[u8]) -> Result<(), &'static str> {
    if claims.len() > MAX_CLAIMS_BYTES
        || !matches!(serde_json::from_slice(claims), Ok(Value::Object(_)))
    {
        return Err(INVALID_CLAIMS);
    }
    Ok(())
}

fn sign(private_key_pem: &[u8], claims: &[u8]) -> Result<Vec<u8>, &'static str> {
    check_claims(claims)?;
    let (label, der) = decode_pem(private_key_pem)?;
    let der = Zeroizing::new(der);
    let key = match label {
        "RSA PRIVATE KEY" => RsaKeyPair::from_der(&der),
        "PRIVATE KEY" => RsaKeyPair::from_pkcs8(&der),
        _ => return Err(INVALID_KEY),
    }
    .map_err(|_| INVALID_KEY)?;
    public_key("RSA PUBLIC KEY", key.public().as_ref())?;

    let header = URL_SAFE_NO_PAD.encode(JWT_HEADER);
    let payload = URL_SAFE_NO_PAD.encode(claims);
    let mut token = format!("{header}.{payload}");
    let mut signature = vec![0; key.public().modulus_len()];
    key.sign(
        &RSA_PKCS1_SHA256,
        &SystemRandom::new(),
        token.as_bytes(),
        &mut signature,
    )
    .map_err(|_| SIGN_FAILED)?;
    token.push('.');
    URL_SAFE_NO_PAD.encode_string(signature, &mut token);
    Ok(token.into_bytes())
}

fn public_key<'a>(
    label: &str,
    der: &'a [u8],
) -> Result<RsaPublicKeyComponents<&'a [u8]>, &'static str> {
    let pkcs1 = match label {
        "RSA PUBLIC KEY" => der,
        "PUBLIC KEY" => {
            let spki = SubjectPublicKeyInfoRef::from_der(der).map_err(|_| INVALID_KEY)?;
            if spki.algorithm.oid != RSA_ENCRYPTION
                || !matches!(spki.algorithm.parameters, None | Some(AnyRef::NULL))
            {
                return Err(INVALID_KEY);
            }
            spki.subject_public_key.as_bytes().ok_or(INVALID_KEY)?
        }
        _ => return Err(INVALID_KEY),
    };
    let key = RsaPublicKey::from_der(pkcs1).map_err(|_| INVALID_KEY)?;
    let n = key.modulus.as_bytes();
    check_modulus(n)?;
    Ok(RsaPublicKeyComponents {
        n,
        e: key.public_exponent.as_bytes(),
    })
}

fn verify(public_key_pem: &[u8], token: &[u8]) -> Result<Vec<u8>, &'static str> {
    if token.len() > MAX_TOKEN_BYTES {
        return Err(INVALID_TOKEN);
    }
    let token = core::str::from_utf8(token).map_err(|_| INVALID_TOKEN)?;
    let (input, signature) = token.rsplit_once('.').ok_or(INVALID_TOKEN)?;
    let (header, payload) = input.split_once('.').ok_or(INVALID_TOKEN)?;
    let header = URL_SAFE_NO_PAD.decode(header).map_err(|_| INVALID_TOKEN)?;
    let header: JwtHeader = serde_json::from_slice(&header).map_err(|_| INVALID_TOKEN)?;
    if header.alg != "RS256"
        || header
            .typ
            .is_some_and(|typ| !typ.eq_ignore_ascii_case("JWT"))
    {
        return Err(INVALID_TOKEN);
    }
    let claims = URL_SAFE_NO_PAD.decode(payload).map_err(|_| INVALID_TOKEN)?;
    let signature = URL_SAFE_NO_PAD
        .decode(signature)
        .map_err(|_| INVALID_TOKEN)?;

    let (label, der) = decode_pem(public_key_pem)?;
    public_key(label, &der)?
        .verify(&RSA_PKCS1_2048_8192_SHA256, input.as_bytes(), &signature)
        .map_err(|_| INVALID_SIGNATURE)?;
    check_claims(&claims)?;
    Ok(claims)
}

// Mesh ABI 1 stores the length immediately before the Bytes payload.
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
}

unsafe fn payload<'a>(
    input: *const MeshBytes,
    invalid: &'static str,
) -> Result<&'a [u8], &'static str> {
    if input.is_null() {
        return Err(invalid);
    }
    let len = unsafe { (*input).len };
    if len > (isize::MAX as usize - mem::size_of::<MeshBytes>()) as u64 {
        return Err(invalid);
    }
    // The caller lends the entire allocation for this call.
    Ok(unsafe { slice::from_raw_parts(input.add(1).cast(), len as usize) })
}

unsafe fn call(
    key: *const MeshBytes,
    input: *const MeshBytes,
    invalid: &'static str,
    operation: impl FnOnce(&[u8], &[u8]) -> Result<Vec<u8>, &'static str>,
) -> MeshResult {
    let result = (|| unsafe { operation(payload(key, INVALID_KEY)?, payload(input, invalid)?) })();
    match result {
        Ok(bytes) => MeshResult {
            tag: 0,
            value: unsafe { mesh_bytes_copy_from(bytes.as_ptr(), bytes.len() as u64) }.cast(),
        },
        Err(error) => MeshResult {
            tag: 1,
            value: unsafe { mesh_string_new(error.as_ptr(), error.len() as u64) },
        },
    }
}

/// # Safety
/// Both inputs must be null or live Mesh ABI 1 Bytes allocations for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_rs256_sign_jwt(
    private_key_pem: *const MeshBytes,
    claims_json: *const MeshBytes,
) -> MeshResult {
    unsafe { call(private_key_pem, claims_json, INVALID_CLAIMS, sign) }
}

/// # Safety
/// Both inputs must be null or live Mesh ABI 1 Bytes allocations for this call.
#[no_mangle]
pub unsafe extern "C" fn bind_mesh_rs256_verify_jwt(
    public_key_pem: *const MeshBytes,
    token: *const MeshBytes,
) -> MeshResult {
    unsafe { call(public_key_pem, token, INVALID_TOKEN, verify) }
}

#[cfg(test)]
mod tests;
