from GithubRedelivery import RedeliveryOutcome, run_redelivery_page

fn print_optional(value :: Option<Int>) -> String do
  case value do
    Some(number) -> "#{number}"
    None -> "-"
  end
end

fn print_outcome(outcome :: RedeliveryOutcome) -> String do
  case outcome do
    Admitted -> "admitted"
    Deferred -> "deferred"
    Exhausted -> "exhausted"
    Oversized(event, repository) -> "oversized #{event} #{print_optional(repository)}"
    Requested(attempt) -> "requested #{attempt}"
    Unconfirmed(attempt, status) -> "unconfirmed #{attempt} #{print_optional(status)}"
  end
end

fn run() -> Unit!String do
  let private_key = Bytes.from_utf8(File.read(Env.get("BIND_REDELIVERY_KEY", ""))?)
  let cursor_value = Env.get("BIND_REDELIVERY_CURSOR", "")
  let cursor = if cursor_value == "" do
    None
  else
    Some(cursor_value)
  end
  let pool = Pool.open(Env.get("BIND_REDELIVERY_DSN", ""), 1, 1, 1000)?
  let result = run_redelivery_page(pool,
    Env.get("BIND_REDELIVERY_ORIGIN", ""),
    "disposable-app-client",
    private_key,
    cursor)
  Pool.close(pool)
  let page = result?
  let _ = for decision in page.decisions do
    println("#{decision.guid} #{print_outcome(decision.outcome)}")
  end
  case page.next_cursor do
    Some(value) -> println("cursor #{value}")
    None -> ()
  end
  case page.pause do
    Some(pause) ->
      let delay = if pause.retry_after == "" do
        "-"
      else
        pause.retry_after
      end
      let reset = if pause.rate_limit_reset == "" do
        "-"
      else
        pause.rate_limit_reset
      end
      println("pause #{pause.http_status} #{delay} #{reset}")
    None -> ()
  end
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
