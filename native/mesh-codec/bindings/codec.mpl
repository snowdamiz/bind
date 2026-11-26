@native("bind_mesh_codec_zstd_encode")
pub fn zstd_encode(input :: Bytes) -> Bytes!String

@native("bind_mesh_codec_zstd_decode")
pub fn zstd_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String
