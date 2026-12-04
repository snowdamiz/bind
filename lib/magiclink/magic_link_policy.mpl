pub fn link_lifetime_minutes() -> Int do
  15
end

pub fn request_window_seconds() -> Int do
  3600
end

pub fn address_request_limit() -> Int do
  5
end

pub fn client_request_limit() -> Int do
  20
end

pub fn mailbox_allowed(length :: Int, single_mailbox :: Bool) -> Bool do
  length > 0 && length <= 254 && single_mailbox
end

pub fn delivery_accepted(status :: Int, provider_code :: Int) -> Bool do
  status == 200 && provider_code == 0
end
