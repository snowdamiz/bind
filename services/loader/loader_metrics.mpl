struct LoaderMetrics do
  lag_seconds :: String
  log_rows_per_second :: String
  event_rows_per_second :: String
  oldest_unclaimed_segment_age_seconds :: String
end deriving(Row)

fn read_metrics(database_url :: String, shard :: Int) -> LoaderMetrics!String do
  let conn = Pg.connect(database_url)?
  let result = Pg.query(conn, "SELECT * FROM public.loader_metrics($1::integer)", ["#{shard}"])
  Pg.close(conn)
  case result? do
    [row] -> LoaderMetrics.from_row(row)
    _ -> Err("expected one loader metrics row")
  end
end

pub fn render_metrics(database_url :: String, shard :: Int) -> Response do
  case read_metrics(database_url, shard) do
    Ok(metrics) ->
      let body = "# TYPE bind_loader_lag_seconds gauge\n"
        <> "bind_loader_lag_seconds{shard=\"#{shard}\"} #{metrics.lag_seconds}\n"
        <> "# TYPE bind_loader_completed_rows_per_second gauge\n"
        <> "bind_loader_completed_rows_per_second{shard=\"#{shard}\",table=\"logs\"} #{metrics.log_rows_per_second}\n"
        <> "bind_loader_completed_rows_per_second{shard=\"#{shard}\",table=\"events\"} #{metrics.event_rows_per_second}\n"
        <> "# TYPE bind_loader_oldest_unclaimed_segment_age_seconds gauge\n"
        <> "bind_loader_oldest_unclaimed_segment_age_seconds{shard=\"#{shard}\"} #{metrics.oldest_unclaimed_segment_age_seconds}\n"
      HTTP.response_with_headers(200,
        body,
        %{"Content-Type" => "text/plain; version=0.0.4; charset=utf-8"})
    Err(_) -> HTTP.response(503, "loader metrics unavailable")
  end
end
