## The inspector can show the executed statement with placeholders. Retain the
## visibility predicates while omitting runtime record membership values.
pub fn query_inspection(sql :: String, rows :: Int, cache_hit :: Bool) -> Json do
  let visible = Regex.replace(~r/rec_seq NOT IN \([0-9]+(?:,[0-9]+)*\)/,
    sql,
    "rec_seq NOT IN {excluded_records:Array(UInt64)}")
  let published = Regex.replace(~r/\(template_id, parser_version, gen, rec_seq\) IN \(\([0-9,]+\)(?:,\([0-9,]+\))*\)/,
    visible,
    "(template_id, parser_version, gen, rec_seq) IN {published_members:Array(Tuple(UInt64,UInt32,UInt32,UInt64))}")
  let template = Regex.replace(~r/\(template_id, parser_version, gen, rec_seq\) NOT IN \(\([0-9,]+\)(?:,\([0-9,]+\))*\)/,
    published,
    "(template_id, parser_version, gen, rec_seq) NOT IN {superseded_members:Array(Tuple(UInt64,UInt32,UInt32,UInt64))}")
  json { sql: template, row_count: rows, cache_hit: cache_hit }
end
