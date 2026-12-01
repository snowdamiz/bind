import ProductionGate
from HoleClasses import HoleClass

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn check_trie() -> Unit!String do
  let catalog = ProductionGate.compile_catalog([
    "1\torders @word result @int",
    "2\torders @word result @float",
    "3\torders @word result @word",
    "4\torders @word result retry",
    "5\torders @word message @until status @int done"
  ])?
  assert_eq(ProductionGate.render_row(catalog, "orders ord_1 result=+42"), Ok("1\ts:ord_1\ti:42"))
  assert_eq(ProductionGate.render_row(catalog, "orders ord_2 result=-3.5"),
    Ok("2\ts:ord_2\tf:-3.5"))
  assert_eq(ProductionGate.render_row(catalog, "orders ord_3 result=café"),
    Ok("3\ts:ord_3\ts:café"))
  assert_eq(ProductionGate.render_row(catalog, "orders ord_4 result=retry"), Ok("4\ts:ord_4"))
  assert_eq(ProductionGate.render_row(catalog,
      "orders ord_5 message=status delayed by peer status=204 done"),
    Ok("5\ts:ord_5\ts:status delayed by peer\ti:204"))
  assert_eq(ProductionGate.render_row(catalog,
      "orders ord_6\tmessage=routed,  via cache status=200 done"),
    Ok("5\ts:ord_6\ts:routed,  via cache\ti:200"))
  assert_eq(ProductionGate.render_row(catalog, "unexpected event id=123"), Ok("-"))
  assert_eq(ProductionGate.render_row(catalog, "ordersord_1 result=42"), Ok("-"))
  assert_eq(ProductionGate.render_row(catalog, "orders ord_1 result=42 extra"), Ok("-"))
  Ok(())
end

test("production trie binds typed values and preserves literal and wildcard precedence") do
  verify(check_trie())
end

fn check_invalid() -> Unit!String do
  assert(ProductionGate.valid_catalog_id(1, 1))
  assert(!ProductionGate.valid_catalog_id(0, 0))
  assert(!ProductionGate.valid_catalog_id(-1, -1))
  assert(!ProductionGate.valid_catalog_id(2, 1))
  assert(ProductionGate.same_capture_count(0, 0))
  assert(ProductionGate.same_capture_count(2, 2))
  assert(!ProductionGate.same_capture_count(1, 2))
  assert(!ProductionGate.same_capture_count(2, 1))
  assert(!ProductionGate.same_capture_count(-1, -1))
  case ProductionGate.compile_catalog(["2\tresult @int"]) do
    Err(_) -> assert(true)
    Ok(_) -> assert(false)
  end
  assert_eq(ProductionGate.render_field(HoleClass.Integer, "-9223372036854775808"),
    Ok("i:-9223372036854775808"))
  assert_eq(ProductionGate.render_field(HoleClass.Integer, "9223372036854775808"),
    Err("invalid integer capture"))
  assert_eq(ProductionGate.render_field(HoleClass.Integer, "not-int"),
    Err("invalid integer capture"))
  case ProductionGate.render_field(HoleClass.Decimal, "1e999") do
    Err(_) -> assert(true)
    Ok(_) -> assert(false)
  end
  assert_eq(ProductionGate.render_field(HoleClass.Time, "2026-11-26"),
    Err("unsupported benchmark capture class"))
  let catalog = ProductionGate.compile_catalog(["1\tresult @int"])?
  let missing = %{catalog | fields: Map.new()}
  let wrong = %{catalog | fields: Map.put(catalog.fields, 1, [])}
  assert_eq(ProductionGate.render_row(missing, "result 12"),
    Err("matcher returned unknown template 1"))
  assert_eq(ProductionGate.render_row(wrong, "result 12"),
    Err("capture count differs from the selected template"))
  Ok(())
end

test("production adapter fails invalid IDs, typed conversions and missing capture declarations") do
  verify(check_invalid())
end
