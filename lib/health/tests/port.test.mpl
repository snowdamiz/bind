from Port import valid_port

test("HTTP ports include both endpoints and representative defaults") do
  for port in [1, 2, 8081, 8082, 8083, 8084, 18081, 65534, 65535] do
    assert_eq(valid_port(port), true)
  end
end

test("HTTP ports reject zero negatives and values beyond the 16-bit range") do
  let minimum = -9223372036854775807 - 1
  for port in [minimum, -1, 0, 65536, 65537, 9223372036854775807] do
    assert_eq(valid_port(port), false)
  end
end
