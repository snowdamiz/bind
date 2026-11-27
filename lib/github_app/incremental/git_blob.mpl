from Bindings.GitBlobNative import git_blob_sha1

pub fn valid_git_sha(sha :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha) && sha != "0000000000000000000000000000000000000000"
end

pub fn matches_git_blob(bytes :: Bytes, sha :: String) -> Bool do
  Bytes.to_hex(git_blob_sha1(bytes)) == sha
end
