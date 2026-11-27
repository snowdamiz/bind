@native("bind_checkout_lease")
pub fn lease(root :: Bytes, repository :: Bytes, sha :: Bytes) -> Int

@native("bind_checkout_release")
pub fn release(lease_fd :: Int) -> Int

@native("bind_checkout_sweep")
pub fn sweep(root :: Bytes, cutoff_ms :: Int) -> Int

@native("bind_checkout_evict")
pub fn evict(root :: Bytes, repository :: Bytes) -> Int

@native("bind_checkout_admit_tarball")
pub fn admit_tarball(root :: Bytes, repository :: Bytes, sha :: Bytes, attempt :: Bytes, directory :: Bytes) -> Int
