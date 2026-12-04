pub fn state_lifetime_seconds() -> Int do
  600
end

pub fn primary_email_allowed(verified :: Bool, first_primary :: Bool, length :: Int, mailbox :: Bool) -> Bool do
  verified && first_primary && length <= 254 && mailbox
end

pub fn subject_allowed(subject :: Int) -> Bool do
  subject > 0
end

pub fn identity_consistent(subject_owner_matches :: Bool) -> Bool do
  subject_owner_matches
end

pub fn single_identity_write(affected :: Int) -> Bool do
  affected == 1
end

pub fn return_input_allowed(length :: Int, leading_slash :: Bool, clean :: Bool) -> Bool do
  length <= 2048 && leading_slash && clean
end

pub fn return_decoded_allowed(single_slash :: Bool, clean :: Bool) -> Bool do
  single_slash && clean
end
