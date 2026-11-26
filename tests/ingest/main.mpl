from Bindings.Codec import gzip_decode
from Fixture import serve_fixture

fn main() do
  serve_fixture(gzip_decode)
end
