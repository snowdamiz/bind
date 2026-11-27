struct Input do
  revision :: Option<Int>
end

fn main() do
  let input = Input { revision: String.to_int("1") }
  case input.revision do
    Some(revision) -> println("#{revision}")
    None -> println("none")
  end
end
