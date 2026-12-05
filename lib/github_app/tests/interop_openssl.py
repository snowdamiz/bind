"""Supply the ordinary native test's disposable fixture using system OpenSSL."""
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def openssl(*args, data=None):
    return subprocess.run(
        ["openssl", *map(str, args)], input=data, capture_output=True, check=True
    ).stdout


def segment(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def unsegment(data):
    return base64.urlsafe_b64decode(data + b"=" * (-len(data) % 4))


def json_segment(value):
    return segment(json.dumps(value, separators=(",", ":")).encode("utf-8"))


def main():
    meshc = Path(sys.argv[1]).resolve(strict=True)
    test = Path(sys.argv[2]).resolve(strict=True)
    now = int(time.time())
    header = {"alg": "RS256", "typ": "JWT"}
    claims = {"iss": "synthetic-bind-fixture", "iat": now - 60, "exp": now + 540}
    with tempfile.TemporaryDirectory(prefix="bind-jwt-fixture-") as tmp:
        root = Path(tmp)
        private = root / "private.pem"
        public = root / "public.pem"
        openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", private)
        openssl("pkey", "-in", private, "-pubout", "-out", public)
        signing_input = json_segment(header) + b"." + json_segment(claims)
        signature = openssl("dgst", "-sha256", "-sign", private, data=signing_input)
        (root / "reference.jwt").write_bytes(signing_input + b"." + segment(signature))
        env = dict(
            os.environ,
            BIND_JWT_FIXTURE_PRIVATE_HEX=private.read_bytes().hex(),
            BIND_JWT_FIXTURE_PUBLIC=str(public),
            BIND_JWT_FIXTURE_REFERENCE=str(root / "reference.jwt"),
            BIND_JWT_FIXTURE_OUTPUT=str(root / "mesh.jwt"),
            BIND_JWT_FIXTURE_IAT=str(claims["iat"]),
            BIND_JWT_FIXTURE_EXP=str(claims["exp"]),
        )
        subprocess.run([str(meshc), "test", str(test)], env=env, check=True)
        print("OpenSSL -> Mesh: PASS (typed ordinary claims)")

        protected, payload, signed = (root / "mesh.jwt").read_bytes().split(b".")
        signature_file = root / "signature.bin"
        signature_file.write_bytes(unsegment(signed))
        openssl("dgst", "-sha256", "-verify", public, "-signature", signature_file,
                data=protected + b"." + payload)
        decoded_header = json.loads(unsegment(protected))
        decoded_claims = json.loads(unsegment(payload))
        if (decoded_header != header or decoded_claims != claims or
                not claims["iat"] <= int(time.time()) < claims["exp"]):
            raise AssertionError("ordinary decoded header or claims differ")
        print("Mesh -> OpenSSL: PASS (typed ordinary claims)")


if __name__ == "__main__":
    main()
