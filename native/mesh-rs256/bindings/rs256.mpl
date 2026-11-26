@native("bind_mesh_rs256_sign_jwt")
pub fn sign_jwt(private_key_pem :: Bytes, claims_json :: Bytes) -> Bytes!String

@native("bind_mesh_rs256_verify_jwt")
pub fn verify_jwt(public_key_pem :: Bytes, token :: Bytes) -> Bytes!String
