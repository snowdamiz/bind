from DashboardShape import create_dashboard_shape_check
from RecordJson import JsonValue, parse_json_value

fn read_cases(check :: Fun(List<JsonValue>) -> Result<Unit, String>) do
  case IO.read_line() do
    Ok(line) ->
      if line == "" do
        return ()
      end
      let result = case parse_json_value(line) do
        Ok(JsonArray(items)) -> check(items)
        _ -> Err("expected an array of dashboard items")
      end
      case result do
        Ok(_) -> println("ok")
        Err(reason) -> println("error #{reason}")
      end
      read_cases(check)
    Err(_) -> ()
  end
end

fn main() do
  case create_dashboard_shape_check() do
    Ok(check) -> read_cases(check)
    Err(reason) ->
      io_eprintln(reason)
      Process.exit(1)
  end
end
