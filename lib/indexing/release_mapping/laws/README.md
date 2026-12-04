# Release mapping requirements

The actual `ReleaseMapping.commit_release_candidate/1` result law was
inventoried successfully by Mesh at `946f6a0c02c6966c40be03ca0f84cb4d2443444b`.
Verification reported V0003: automatic result laws require Int or Bool
parameters and result; the actual signature is `(String) -> Bool`.

The unchanged executable requirement resides in
[the pending root](../laws-pending/commit_release.law). The compiled
regression [remains in the normal test root](../tests/commit_release.test.mpl).
M17 String result-law admission is required before moving this requirement
into the active root. No proof is claimed.
