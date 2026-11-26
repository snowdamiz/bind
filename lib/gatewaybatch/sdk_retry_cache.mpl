struct Confirmation do
  key :: String
  confirmed_at :: Int
end

pub struct SdkRetryCache do
  entries :: Map<String, Int>
  order :: Queue<Confirmation>
end

# Ten minutes at 2,000 confirmations per second, with room for bursts.
fn capacity() -> Int = 1_250_000

fn lifetime_ns() -> Int = 600_000_000_000

pub fn empty_retry_cache() -> SdkRetryCache do
  SdkRetryCache { entries: Map.new(), order: Queue.new() }
end

pub fn recently_confirmed(cache :: SdkRetryCache, key :: String, now :: Int) -> Bool do
  Map.has_key(cache.entries, key) && now - Map.get(cache.entries, key) < lifetime_ns()
end

pub fn remember_confirmation(cache :: SdkRetryCache, key :: String, now :: Int) -> SdkRetryCache do
  let cache = if Queue.size(cache.order) == capacity() do
    let (oldest, rest) = Queue.pop(cache.order)
    # The same batch can have a newer confirmation after its original entry expired.
    let entries = if Map.get(cache.entries, oldest.key) == oldest.confirmed_at do
      Map.delete(cache.entries, oldest.key)
    else
      cache.entries
    end
    SdkRetryCache { entries: entries, order: rest }
  else
    cache
  end
  SdkRetryCache {
    entries: Map.put(cache.entries, key, now),
    order: Queue.push(cache.order, Confirmation { key: key, confirmed_at: now })
  }
end
