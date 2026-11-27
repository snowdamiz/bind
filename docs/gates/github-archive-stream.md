# T3.2.1 GitHub archive streaming gate

`download_archive` builds the archive request from a repository owner, name, and full commit SHA. The caller authorizes the request and attaches its scoped credential. The initial request requires HTTP 302 and an absolute URL under `https://codeload.github.com/`. The second request starts with fresh headers and disables redirects. [Bind §11](../plan/11-github-app.md) · [GitHub archive endpoint](https://docs.github.com/en/rest/repos/contents?apiVersion=2026-03-10#download-a-repository-archive-tar)

The package feeds `Http.stream_bytes` chunks directly to `mesh-archive`. It closes with `true` after an HTTP 200 response reaches its framing boundary. Cancellation, transport failure, and a stopped native callback close with `false`. The caller owns cleanup of a returned checkout.

## Local stream qualification

The stock Mesh pin gives callbacks identical bytes for a complete chunked response and a response that omits the terminal HTTP chunk. The download requires Mesh commit `6108bb030b4f349b31a49e9922ac8cb65922c628` on the local `bind/archive-stream-completion` branch. That commit adds `Http.track_stream` and `Http.await_stream` to expose the outcome of the existing `Http.stream_bytes`. The HTTP stream limit is 64 MiB.

On macOS arm64, the two-origin fixture checked the full commit route and verified that authorization, cookies, and a custom credential header reached only the initial origin. It preserved the signed query and rejected a second redirect and invalid initial locations. It compared extracted bytes with the input and confirmed that extraction started while the response was still open.

The fixture rejected valid gzip on HTTP 206, missing gzip trailers, short HTTP bodies, and complete gzip bodies without the terminal HTTP chunk. It cancelled a held response after the gzip was already extracted and checked that the caller returned and the scratch directory emptied before the server finished. A separate native callback stop returned the stored decoder error. After 34 interrupted downloads in one process, the fixture verified that all 32 native handle slots were available.

To replay with the local compiler and runtime built from that branch, run:

```sh
./native/mesh-archive/build-native.sh
mesh_build="$PWD/.build/mesh-stream-completion/target/debug"
MESHC="$mesh_build/meshc" MESH_RT_LIB_PATH="$mesh_build/libmesh_rt.a" \
	python3 lib/github_app/archive_stream/tests/verify.py
```

The earlier 500 MB gate verified native extraction under a 128 MiB address-space limit. Live GitHub streaming and worker integration remain unqualified. [Native extraction gate](../../native/mesh-archive/README.md) · [Loopback fixture](../../lib/github_app/archive_stream/tests/verify.py)
