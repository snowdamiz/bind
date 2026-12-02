from Matcher import Capture, Step, add_template, empty_trie, match_body
from Record import CallSite
from RecordJson import JsonValue
from RouteKeys import object_shape_signature

pub type SitePattern do
  TextSkeleton(List<Step>)
  ObjectSkeleton(String)
end

pub struct SiteCandidate do
  site_id :: String
  template_id :: Int
  line :: Int
  end_line :: Int
  column :: Int
  symbol :: String
  pattern :: SitePattern
end

pub struct CallsitePaths do
  suffixes :: Map<String, List<SiteCandidate>>
  max_components :: Int
end

pub struct ServiceCallsites do
  release_commits :: Map<String, String>
  default_commit :: Option<String>
  paths_by_commit :: Map<String, CallsitePaths>
end

pub type CallsiteDecision do
  NoCallsite
  RestrictedMiss
  SiteMatch(Int, Option<String>, List<Capture>)
end

pub fn index_paths(suffixes :: Map<String, List<SiteCandidate>>) -> CallsitePaths do
  let max_components = List.reduce(Map.keys(suffixes),
    0,
    fn(maximum, suffix) do
      let count = List.length(String.split(suffix, "/"))
      if count > maximum do
        count
      else
        maximum
      end
    end)
  CallsitePaths { suffixes: suffixes, max_components: max_components }
end

fn candidates_at_suffix(paths :: Map<String, List<SiteCandidate>>,
  components :: List<String>) -> List<SiteCandidate> do
  if List.length(components) == 0 do
    return []
  end
  let suffix = String.join(components, "/")
  if Map.has_key(paths, suffix) do
    return Map.get(paths, suffix)
  end
  candidates_at_suffix(paths, List.tail(components))
end

fn located_candidates(index :: ServiceCallsites,
  release :: String,
  site :: CallSite) -> List<SiteCandidate> do
  let commit = if Map.has_key(index.release_commits, release) do
    Some(Map.get(index.release_commits, release))
  else
    index.default_commit
  end
  case commit do
    Some(sha) when Map.has_key(index.paths_by_commit, sha) ->
      let file = String.replace(site.file, "\\", "/")
      let paths = Map.get(index.paths_by_commit, sha)
      let tail = List.take(List.reverse(String.split(file, "/")), paths.max_components)
      candidates_at_suffix(paths.suffixes, List.reverse(tail))
    _ -> []
  end
end

fn matches_column(candidate :: SiteCandidate, site :: CallSite) -> Bool do
  case site.column do
    Some(column) when candidate.line == site.line -> candidate.column == column
    _ -> true
  end
end

fn from_symbol(candidates :: List<SiteCandidate>, site :: CallSite) -> List<SiteCandidate> do
  case site.function do
    Some(symbol) when symbol != "" -> List.filter(candidates, fn item -> item.symbol == symbol end)
    _ -> []
  end
end

fn unique_site(candidates :: List<SiteCandidate>, template_id :: Int) -> Option<String> do
  let matching = List.filter(candidates, fn candidate -> candidate.template_id == template_id end)
  case Set.to_list(Set.from_list(List.map(matching, fn candidate -> candidate.site_id end))) do
    [id] -> Some(id)
    _ -> None
  end
end

fn match_text(text :: String, candidates :: List<SiteCandidate>) -> CallsiteDecision!String do
  let text_candidates = List.filter(candidates,
    fn candidate -> case candidate.pattern do
      TextSkeleton(_) -> true
      _ -> false
    end end)
  let trie = List.reduce(text_candidates,
    Ok(empty_trie()),
    fn current, candidate -> case candidate.pattern do
      TextSkeleton(steps) -> add_template(current?, candidate.template_id, steps)
      _ -> current
    end end)?
  case match_body(trie, text)? do
    Some(hit) -> Ok(SiteMatch(hit.template_id,
      unique_site(text_candidates, hit.template_id),
      hit.captures))
    None -> Ok(RestrictedMiss)
  end
end

fn match_object(members :: List<(String, JsonValue)>,
  candidates :: List<SiteCandidate>) -> CallsiteDecision do
  let signature = object_shape_signature(members)
  let matching = List.filter(candidates,
    fn candidate -> case candidate.pattern do
      ObjectSkeleton(expected) -> expected == signature
      _ -> false
    end end)
  if List.length(matching) == 0 do
    return RestrictedMiss
  end
  let id = List.reduce(matching,
    List.head(matching).template_id,
    fn selected, item -> if item.template_id < selected do
      item.template_id
    else
      selected
    end end)
  SiteMatch(id, unique_site(matching, id), [])
end

## The bundle producer supplies commit-local, unique path suffixes and Swift
## module aliases. A wrapper alias may point at its callers' candidates.
pub fn resolve_callsite(index :: ServiceCallsites,
  release :: String,
  site :: CallSite,
  body :: Option<JsonValue>) -> CallsiteDecision!String do
  if site.line < 1 || site.file == "" do
    return Ok(NoCallsite)
  end
  let paths = located_candidates(index, release, site)
  let spans = List.filter(paths,
    fn item -> item.line <= site.line && site.line <= item.end_line end)
  let candidates = if List.length(spans) > 0 do
    List.filter(spans, fn item -> matches_column(item, site) end)
  else
    from_symbol(paths, site)
  end
  if List.length(candidates) == 0 do
    if List.length(spans) > 0 do
      return Ok(RestrictedMiss)
    end
    return Ok(NoCallsite)
  end
  case body do
    Some(JsonString(text)) -> match_text(text, candidates)
    Some(JsonObject(members)) -> Ok(match_object(members, candidates))
    _ -> Ok(RestrictedMiss)
  end
end
