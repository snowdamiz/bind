from ReleaseMapping import commit_release_candidate

test("only a canonical nonzero full SHA is an SDK commit candidate") do
  assert(commit_release_candidate("0123456789abcdef0123456789abcdef01234567"))
  assert(commit_release_candidate("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
  assert_eq(commit_release_candidate("0000000000000000000000000000000000000000"), false)
  assert_eq(commit_release_candidate("0123456"), false)
  assert_eq(commit_release_candidate("v1.2.3"), false)
  assert_eq(commit_release_candidate("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"), false)
end
