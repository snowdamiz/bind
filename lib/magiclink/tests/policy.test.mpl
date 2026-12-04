from MagicLinkPolicy import link_lifetime_minutes, request_window_seconds, address_request_limit, client_request_limit, mailbox_allowed, delivery_accepted

test("ordinary magic link policy") do
  assert_eq(link_lifetime_minutes(), 15)
  assert_eq(request_window_seconds(), 3600)
  assert_eq(address_request_limit(), 5)
  assert_eq(client_request_limit(), 20)
  assert(mailbox_allowed(20, true))
  assert(delivery_accepted(200, 0))
end
