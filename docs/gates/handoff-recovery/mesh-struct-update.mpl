struct Input do
  revision :: Option<Int>
end

fn main() do
  let input = Input { revision: None }
  let updated = %{input | revision: String.to_int("1")}
  case updated.revision do
    Some(revision) -> println("#{revision}")
    None -> println("none")
  end
end
