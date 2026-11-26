from LoadMeta import SegmentClaim, StreamKey
from SigV4 import uri_encode
from StreamFence import slot_key

fn valid_component(value :: String) -> Bool do
  value != ""
    && value != "."
    && value != ".."
    && String.length(value) <= 128
    && uri_encode(value, false) == value
end

pub fn stream_key(shard :: Int, gateway_id :: String, boot_id :: String) -> StreamKey!String do
  if shard < 0 || shard > 2147483647 || !valid_component(gateway_id) || !valid_component(boot_id) do
    return Err("invalid stream identity")
  end
  Ok(StreamKey { shard_id: shard, gateway_id: gateway_id, boot_id: boot_id })
end

pub fn discovery_stream_prefix(key :: StreamKey) -> String!String do
  let key = stream_key(key.shard_id, key.gateway_id, key.boot_id)?
  Ok("segments/#{key.shard_id}/#{key.gateway_id}/#{key.boot_id}/")
end

pub fn claim_object_key(claim :: SegmentClaim) -> String!String do
  let key = stream_key(claim.shard_id, claim.gateway_id, claim.boot_id)?
  slot_key(discovery_stream_prefix(key)?, claim.segment_no)
end
