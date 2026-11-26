from LoadMeta import SegmentClaim
from ObjectStore import ObjectStore, get_object_if_present
from Segment import stream_prefix
from SigV4 import uri_encode
from StreamFence import slot_key

pub struct SourceSlot do
  key :: String
  prefix :: String
  wire_sha256 :: String
  write_id :: String
  response :: HttpResponse
end

pub fn store_identity(store :: ObjectStore) -> String do
  "#{store.origin}#{store.bucket_path} #{store.scope.region}"
end

pub fn read_source(store :: ObjectStore,
  secret :: borrow SecretBytes,
  claim :: SegmentClaim) -> SourceSlot!String do
  if claim.shard_id > 2147483647
    || claim.segment_no < 1
    || String.length(claim.gateway_id) > 128
    || String.length(claim.boot_id) > 128
    || uri_encode(claim.gateway_id, false) != claim.gateway_id
    || uri_encode(claim.boot_id, false) != claim.boot_id do
    return Err("invalid claimed stream identity")
  end
  let prefix = stream_prefix(claim.shard_id, claim.gateway_id, claim.boot_id)?
  let key = slot_key(prefix, claim.segment_no)?
  # The segment codec bounds input to 16 MiB before compression. Allow zstd overhead.
  case get_object_if_present(store, secret, key, 16777216 + 131072)? do
    None -> Err("claimed data slot is missing")
    Some(response) ->
      if !Map.has_key(response.headers, "x-amz-meta-bind-slot")
        || !Map.has_key(response.headers, "x-amz-meta-bind-sha256")
        || !Map.has_key(response.headers, "x-amz-meta-write-id") do
        return Err("claimed slot is missing its data identity")
      end
      let digest = Crypto.sha256_hex(response.body_bytes)
      let write_id = Map.get(response.headers, "x-amz-meta-write-id")
      if Map.get(response.headers, "x-amz-meta-bind-slot") != "data"
        || Map.get(response.headers, "x-amz-meta-bind-sha256") != digest
        || Bytes.length(response.body_bytes) == 0
        || write_id == ""
        || String.length(write_id) > 128
        || uri_encode(write_id, false) != write_id do
        return Err("claimed slot has an unverified data identity")
      end
      Ok(SourceSlot {
        key: key,
        prefix: prefix,
        wire_sha256: digest,
        write_id: write_id,
        response: response
      })
  end
end
