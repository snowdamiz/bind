from SigV4 import QueryParameter, SignedRequest, SigningScope, sign_request, uri_encode
from Listing import ListPage, parse_list_page

pub struct ObjectStore do
  origin :: String
  scope :: SigningScope
  bucket_path :: String
  client :: Int
end

pub fn open_store(host :: String,
  bucket :: String,
  region :: String,
  access_key :: String,
  use_tls :: Bool) -> Result<ObjectStore, String> do
  let host_characters = String.replace(host, ":", "")
  if host_characters == ""
    || String.to_lower(host) != host
    || uri_encode(host_characters, false) != host_characters do
    return Err("invalid object store host")
  end
  if !use_tls && !String.starts_with(host, "127.0.0.1:") do
    return Err("plaintext object store requires a loopback endpoint")
  end
  if bucket == "" || bucket == "." || bucket == ".." || uri_encode(bucket, false) != bucket do
    return Err("invalid object store bucket")
  end
  if region == ""
    || access_key == ""
    || uri_encode(region, false) != region
    || uri_encode(access_key, false) != access_key do
    return Err("invalid object store signing configuration")
  end
  let scheme = if use_tls do
    "https"
  else
    "http"
  end
  let scope = SigningScope { host: host, region: region, access_key: access_key }
  Ok(ObjectStore {
    origin: "#{scheme}://#{host}",
    scope: scope,
    bucket_path: "/#{bucket}",
    client: Http.client()
  })
end

pub fn close_store(store :: ObjectStore) do
  Http.client_close(store.client)
end

fn object_path(store :: ObjectStore, key :: String) -> Result<String, String> do
  if key == "" || Bytes.length(Bytes.from_utf8(key)) > 1024 do
    return Err("invalid object key length")
  end
  let parts = String.split(key, "/")
  # Mesh Http parses the URL and normalizes dot segments before sending.
  if List.contains(parts, ".") || List.contains(parts, "..") do
    return Err("object key contains a dot segment")
  end
  Ok("#{store.bucket_path}/#{key}")
end

fn amz_timestamp() -> String do
  let iso = DateTime.to_iso8601(DateTime.utc_now())
  let seconds = String.slice(iso, 0, 19)
  "#{String.replace(String.replace(seconds, "-", ""), ":", "")}Z"
end

fn request_headers(request :: Int,
  host :: String,
  signed :: SignedRequest,
  response_limit :: Int) -> Int do
  request
    |> Http.header("host", host)
    |> Http.header("x-amz-date", signed.timestamp)
    |> Http.header("x-amz-content-sha256", signed.payload_hash)
    |> Http.header("authorization", signed.authorization)
    |> Http.max_redirects(0)
    |> Http.timeout(30000)
    |> Http.max_response_bytes(response_limit)
end

fn send_request(store :: ObjectStore,
  request :: Int,
  operation :: String) -> Result<HttpResponse, String> do
  case Http.send_with(store.client, request) do
    Ok(response) ->
      if response.status == 200 do
        Ok(response)
      else
        Err("#{operation}: HTTP #{response.status}")
      end
    Err(_) -> Err("#{operation}: HTTP transport failed")
  end
end

pub fn put_object(store :: ObjectStore,
  signing_key :: borrow SecretBytes,
  key :: String,
  body :: Bytes) -> Result<(), String> do
  let path = object_path(store, key)?
  let signed = sign_request(store.scope, signing_key, "PUT", path, [], body, amz_timestamp())?
  let request = Http.build(:put, "#{store.origin}#{signed.target}")
    |> request_headers(store.scope.host, signed, 65536)
    |> Http.body_bytes(body)
  let _ = send_request(store, request, "PUT")?
  Ok(())
end

pub fn get_object(store :: ObjectStore,
  signing_key :: borrow SecretBytes,
  key :: String,
  response_limit :: Int) -> Result<Bytes, String> do
  let path = object_path(store, key)?
  let signed = sign_request(store.scope,
    signing_key,
    "GET",
    path,
    [],
    Bytes.empty(),
    amz_timestamp())?
  let request = Http.build(:get, "#{store.origin}#{signed.target}")
    |> request_headers(store.scope.host, signed, response_limit)
  let response = send_request(store, request, "GET")?
  Ok(response.body_bytes)
end

pub fn list_objects(store :: ObjectStore,
  signing_key :: borrow SecretBytes,
  prefix :: String,
  start_after :: Option<String>,
  max_keys :: Int) -> Result<ListPage, String> do
  if max_keys < 1 || max_keys > 1000 do
    return Err("ListObjectsV2 max_keys must be between 1 and 1000")
  end
  let parameters = [
    QueryParameter { name: "prefix", value: prefix },
    QueryParameter { name: "max-keys", value: "#{max_keys}" },
    QueryParameter { name: "list-type", value: "2" },
    QueryParameter { name: "encoding-type", value: "url" }
  ]
  let parameters = case start_after do
    Some(key) -> List.append(parameters, QueryParameter { name: "start-after", value: key })
    None -> parameters
  end
  let signed = sign_request(store.scope,
    signing_key,
    "GET",
    store.bucket_path,
    parameters,
    Bytes.empty(),
    amz_timestamp())?
  let request = Http.build(:get, "#{store.origin}#{signed.target}")
    |> request_headers(store.scope.host, signed, 8388608)
  let response = send_request(store, request, "LIST")?
  parse_list_page(response.body)
end
