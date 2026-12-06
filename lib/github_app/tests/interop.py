"""Run only positive compact JWT interoperability with a disposable local key."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import jwt
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa


def main():
    package = Path(__file__).resolve().parents[1]
    meshc = Path(sys.argv[1]).resolve(strict=True)
    now = int(time.time())
    claims = {"iss": "synthetic-bind-fixture", "iat": now - 60, "exp": now + 540}
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    private = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    public = key.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
    )
    with tempfile.TemporaryDirectory(prefix="bind-jwt-fixture-") as tmp:
        root = Path(tmp)
        (root / "public.pem").write_bytes(public)
        # PyJWT chooses the protected-header and payload serialization itself.
        (root / "reference.jwt").write_text(
            jwt.encode(claims, key, algorithm="RS256"), encoding="ascii"
        )
        env = dict(
            os.environ,
            BIND_JWT_FIXTURE_PRIVATE_HEX=private.hex(),
            BIND_JWT_FIXTURE_PUBLIC=str(root / "public.pem"),
            BIND_JWT_FIXTURE_REFERENCE=str(root / "reference.jwt"),
            BIND_JWT_FIXTURE_OUTPUT=str(root / "mesh.jwt"),
            BIND_JWT_FIXTURE_IAT=str(claims["iat"]),
            BIND_JWT_FIXTURE_EXP=str(claims["exp"]),
        )
        subprocess.run([str(meshc), "test", str(package)], env=env, check=True)
        print("PyJWT -> Mesh: PASS (typed ordinary claims)")
        decoded = jwt.decode(
            (root / "mesh.jwt").read_text(encoding="ascii"),
            key.public_key(),
            algorithms=["RS256"],
            issuer=claims["iss"],
        )
        if decoded != claims:
            raise AssertionError("ordinary decoded claims differ")
        print("Mesh -> PyJWT: PASS (typed ordinary claims)")


if __name__ == "__main__":
    main()
