@native("bind_mesh_codec_zstd_encode")
pub fn zstd_encode(input :: Bytes) -> Bytes!String

@native("bind_mesh_codec_zstd_decode")
pub fn zstd_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String

@native("bind_mesh_codec_gzip_encode")
pub fn gzip_encode(input :: Bytes) -> Bytes!String

@native("bind_mesh_codec_gzip_decode")
pub fn gzip_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String

@native("bind_mesh_codec_otlp_decode_logs")
pub fn otlp_decode_logs(input :: Bytes,
  authenticated_project_id :: Int,
  received_at_ns :: Int) -> Bytes!String

@native("bind_mesh_codec_otlp_decode_json_logs")
pub fn otlp_decode_json_logs(input :: Bytes,
  authenticated_project_id :: Int,
  received_at_ns :: Int) -> Bytes!String

@native("bind_mesh_codec_otlp_protobuf_response")
pub fn otlp_protobuf_response(message :: Bytes, status :: Int, rejected :: Int) -> Bytes!String
