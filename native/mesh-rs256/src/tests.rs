use super::*;
use std::{
    env,
    io::Write,
    process::{Command, Stdio},
};

#[test]
fn native_sign_and_verify_preserve_claims_bytes() {
    let openssl = env::var_os("OPENSSL").unwrap_or_else(|| "openssl".into());
    let private = Command::new(&openssl)
        .args([
            "genpkey",
            "-algorithm",
            "RSA",
            "-pkeyopt",
            "rsa_keygen_bits:2048",
        ])
        .stderr(Stdio::null())
        .output()
        .expect("generate a disposable RSA key with OpenSSL");
    assert!(private.status.success(), "RSA key generation failed");
    let private = Zeroizing::new(private.stdout);

    let mut export = Command::new(&openssl)
        .args(["pkey", "-pubout"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("export the disposable RSA public key");
    export.stdin.take().unwrap().write_all(&private).unwrap();
    let public = export.wait_with_output().unwrap();
    assert!(public.status.success(), "RSA public key export failed");

    let claims = br#"{ "iss": "test-app", "iat": 1, "exp": 2 }"#;
    let token = sign(&private, claims).unwrap();
    assert_eq!(verify(&public.stdout, &token).unwrap(), claims);
    assert_eq!(verify(b"", &token), Err(INVALID_KEY));
}

#[test]
fn signing_rejects_non_object_claims_and_invalid_pem() {
    assert_eq!(sign(b"", b"[]"), Err(INVALID_CLAIMS));
    assert_eq!(sign(b"", b"{"), Err(INVALID_CLAIMS));
    assert_eq!(sign(b"not PEM", b"{}"), Err(INVALID_KEY));
}

#[test]
fn size_limits_reject_oversized_inputs() {
    assert_eq!(
        sign(b"", &vec![b' '; MAX_CLAIMS_BYTES + 1]),
        Err(INVALID_CLAIMS),
    );
    assert_eq!(
        sign(&vec![b' '; MAX_PEM_BYTES + 1], b"{}"),
        Err(INVALID_KEY),
    );
    assert_eq!(
        verify(b"", &vec![b'.'; MAX_TOKEN_BYTES + 1]),
        Err(INVALID_TOKEN),
    );
}
