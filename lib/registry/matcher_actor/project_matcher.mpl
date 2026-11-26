from Matcher import empty_trie
from PublishedMatcher import PublishedMatcher
from RegistrySnapshot import BundleKey, ProjectSnapshot, current_version, read_at
from Resolve import RouteBundle

## Compile every index using the immutable contents and any authority for this key.
## The returned bundle identifies the project publication. Acquisition sets the unit pin.
pub type CompileBundle = Fun(BundleKey, String) -> RouteBundle!String
pub type CompilePublishedBundle = Fun(BundleKey, String) -> PublishedMatcher!String

type Compiler do
  RoutesCompiler(CompileBundle)
  PublishedCompiler(CompilePublishedBundle)
end

## Routes carry the global pin. The publication retains its original key version.
pub struct PinnedMatcher do
  key :: Option<BundleKey>
  routes :: RouteBundle
  published :: Option<PublishedMatcher>
end

pub struct RefreshFailure do
  as_of_snapshot :: Option<Int>
  reason :: String
end deriving(Eq)

pub struct MatcherStatus do
  ready :: Option<PinnedMatcher>
  failure :: Option<RefreshFailure>
end

struct ProjectView do
  generation :: Int
  status :: MatcherStatus
  stopping :: Bool
end

struct RegistryState do
  next_generation :: Int
  projects :: Map<Int, ProjectView>
end

fn project_view(state :: RegistryState,
  project_id :: Int,
  generation :: Int) -> ProjectView!String do
  if Map.has_key(state.projects, project_id) do
    let view = Map.get(state.projects, project_id)
    if view.generation == generation do
      return Ok(view)
    end
  end
  Err("matcher is not registered")
end

service MatcherViews do
  fn init() -> RegistryState do
    RegistryState { next_generation: 1, projects: Map.new() }
  end

  call Register(project_id :: Int, status :: MatcherStatus) :: Int!String do |state|
    if Map.has_key(state.projects, project_id) do
      (state, Err("matcher already started for project"))
    else
      let generation = state.next_generation
      let view = ProjectView { generation: generation, status: status, stopping: false }
      (%{state |
          next_generation: generation + 1,
          projects: Map.put(state.projects, project_id, view)
        },
        Ok(generation))
    end
  end

  call Inspect(project_id :: Int, generation :: Int) :: MatcherStatus!String do |state|
    case project_view(state, project_id, generation) do
      Ok(view) -> (state, Ok(view.status))
      Err(reason) -> (state, Err(reason))
    end
  end

  call IsStopping(project_id :: Int) :: Bool do |state|
    (state, Map.get(state.projects, project_id).stopping)
  end

  call PublishView(project_id :: Int, status :: MatcherStatus) :: Unit do |state|
    let view = Map.get(state.projects, project_id)
    (%{state | projects: Map.put(state.projects, project_id, %{view | status: status})}, ())
  end

  call RequestStop(project_id :: Int, generation :: Int) :: Unit!String do |state|
    case project_view(state, project_id, generation) do
      Ok(view) when !view.stopping ->
        (%{state | projects: Map.put(state.projects, project_id, %{view | stopping: true})}, Ok(()))
      Ok(_) -> (state, Err("matcher is already stopping"))
      Err(reason) -> (state, Err(reason))
    end
  end

  call Remove(project_id :: Int) :: Unit do |state|
    (%{state | projects: Map.delete(state.projects, project_id)}, ())
  end
end

pub struct MatcherRegistry do
  views :: Pid
end

pub struct ProjectMatcher do
  project_id :: Int
  generation :: Int
  pool :: PoolHandle
  compiler :: Compiler
  views :: Pid
  watcher :: Pid
end

## Start one registry for the shard process. Project workers share only their read views.
pub fn start_registry() -> MatcherRegistry do
  MatcherRegistry { views: MatcherViews.start() }
end

fn empty_routes(project_id :: Int, global_pin :: Int) -> RouteBundle do
  RouteBundle {
    project_id: project_id,
    as_of_snapshot: global_pin,
    edge_by_service: Map.new(),
    sdk_by_hash: Map.new(),
    callsites_by_service: Map.new(),
    object_by_signature: Map.new(),
    prefix: empty_trie()
  }
end

fn cached_key(cached :: Option<PinnedMatcher>) -> Option<BundleKey> do
  case cached do
    Some(bundle) -> bundle.key
    None -> None
  end
end

fn prepare(snapshot :: ProjectSnapshot,
  cached :: Option<PinnedMatcher>,
  compiler :: Compiler) -> PinnedMatcher!String do
  let global_pin = snapshot.as_of_snapshot
  case snapshot.bundle do
    Empty ->
      Ok(PinnedMatcher { key: None, routes: empty_routes(snapshot.project_id, global_pin), published: None })
    Unchanged(key) ->
      case cached do
        Some(bundle) ->
          Ok(%{bundle | key: Some(key), routes: %{bundle.routes | as_of_snapshot: global_pin}})
        None -> Err("registry returned an unchanged bundle without cached routes")
      end
    Published(key, body) ->
      let (routes, published) = case compiler do
        RoutesCompiler(compile) -> (compile(key, body)?, None)
        PublishedCompiler(compile) ->
          let bundle = compile(key, body)?
          (bundle.routes, Some(bundle))
      end
      if routes.project_id != key.project_id || routes.as_of_snapshot != key.version do
        return Err("compiled routes identify a different registry publication")
      end
      Ok(PinnedMatcher {
        key: Some(key), routes: %{routes | as_of_snapshot: global_pin}, published: published
      })
  end
end

fn acquire(pool :: PoolHandle,
  project_id :: Int,
  global_pin :: Int,
  cached :: Option<PinnedMatcher>,
  compiler :: Compiler) -> PinnedMatcher!String do
  case cached do
    Some(bundle) when bundle.routes.as_of_snapshot == global_pin -> Ok(bundle)
    _ ->
      let snapshot = read_at(pool, project_id, global_pin, cached_key(cached))?
      prepare(snapshot, cached, compiler)
  end
end

fn ready_pin(ready :: Option<PinnedMatcher>) -> Option<Int> do
  case ready do
    Some(bundle) -> Some(bundle.routes.as_of_snapshot)
    None -> None
  end
end

fn observe(pool :: PoolHandle,
  project_id :: Int,
  ready :: Option<PinnedMatcher>,
  compiler :: Compiler) -> MatcherStatus do
  case current_version(pool) do
    Err(reason) ->
      MatcherStatus {
        ready: ready,
        failure: Some(RefreshFailure { as_of_snapshot: None, reason: reason })
      }
    Ok(global_pin) ->
      case ready_pin(ready) do
        Some(previous) when global_pin < previous ->
          return MatcherStatus {
            ready: ready,
            failure: Some(RefreshFailure {
              as_of_snapshot: Some(global_pin),
              reason: "registry clock moved backwards"
            })
          }
        _ -> ()
      end
      case acquire(pool, project_id, global_pin, ready, compiler) do
        Ok(bundle) -> MatcherStatus { ready: Some(bundle), failure: None }
        Err(reason) ->
          MatcherStatus {
            ready: ready,
            failure: Some(RefreshFailure { as_of_snapshot: Some(global_pin), reason: reason })
          }
      end
  end
end

fn watch(views :: Pid,
  pool :: PoolHandle,
  project_id :: Int,
  compiler :: Compiler,
  previous :: MatcherStatus) -> Unit do
  if !MatcherViews.is_stopping(views, project_id) do
    let status = observe(pool, project_id, previous.ready, compiler)
    if ready_pin(previous.ready) != ready_pin(status.ready) || previous.failure != status.failure do
      MatcherViews.publish_view(views, project_id, status)
    end
    Timer.sleep(1000)
    watch(views, pool, project_id, compiler, status)
  end
end

fn start_worker(registry :: MatcherRegistry,
  pool :: PoolHandle,
  project_id :: Int,
  compiler :: Compiler) -> ProjectMatcher!String do
  if project_id < 1 || project_id > 4294967295 do
    return Err("invalid matcher project")
  end
  let initial = MatcherStatus { ready: None, failure: None }
  let views = registry.views
  let generation = MatcherViews.register(views, project_id, initial)?
  let watcher = Job.async(fn -> watch(views, pool, project_id, compiler, initial) end)
  Ok(ProjectMatcher {
    project_id: project_id,
    generation: generation,
    pool: pool,
    compiler: compiler,
    views: views,
    watcher: watcher
  })
end

## Start a refresh worker that publishes routing indexes.
pub fn start(registry :: MatcherRegistry,
  pool :: PoolHandle,
  project_id :: Int,
  compiler :: CompileBundle) -> ProjectMatcher!String do
  start_worker(registry, pool, project_id, RoutesCompiler(compiler))
end

## Start a refresh worker that also retains the published parsers for projection.
pub fn start_published(registry :: MatcherRegistry,
  pool :: PoolHandle,
  project_id :: Int,
  compiler :: CompilePublishedBundle) -> ProjectMatcher!String do
  start_worker(registry, pool, project_id, PublishedCompiler(compiler))
end

pub fn read_status(matcher :: ProjectMatcher) -> MatcherStatus!String do
  let view = MatcherViews.inspect(matcher.views, matcher.project_id, matcher.generation)?
  Ok(view)
end

## Use the durable global pin on every project in the unit and retain the result
## for its lifetime. Historical reads do not replace the ready bundle.
pub fn pin(matcher :: ProjectMatcher, global_pin :: Int) -> PinnedMatcher!String do
  let view = read_status(matcher)?
  acquire(matcher.pool, matcher.project_id, global_pin, view.ready, matcher.compiler)
end

pub fn stop(matcher :: ProjectMatcher) -> Unit!String do
  MatcherViews.request_stop(matcher.views, matcher.project_id, matcher.generation)?
  let stopped = Job.await(matcher.watcher)
  MatcherViews.remove(matcher.views, matcher.project_id)
  stopped
end
