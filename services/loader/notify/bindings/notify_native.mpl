@native("bind_loader_lease_clock")
pub fn lease_clock() -> Int

@native("bind_loader_notify")
pub fn notify_lease(started_ns :: Int, remaining_ns :: Int, ready_sent :: Int) -> Int
