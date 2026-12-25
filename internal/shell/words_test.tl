--- Holds what a shell takes for a key: it stays out of what an agent hears.

local Test = require("cosmic.test")
local Words = require("internal.shell.words")

Test.policy{}

local function test_a_key_is_seen()
  for _, line in ipairs({
      "my key is sk-or-v1-0123456789abcdef", "use token abc123def456", "my api key AbCd1234567", "the pass is hunter22",
      "https://me:word@example.com is slow", "why is AKIAABCDEFGHIJKL refused", "-----BEGIN PRIVATE KEY-----", ("x"):rep(300),
  }) do
    assert(Words.secret(line), line)
  end
end

local function test_a_sentence_is_none()
  for _, line in ipairs({
      "what is basic math", "make a key for the map", "sort by key then 2024", "what is the password policy", "open stars.csv by key",
      "why does internal/shell/a_very_long_name_of_a_file_2.tl fail", "my account settings are a mess", "is the token in auth.tl",
  }) do
    assert(not Words.secret(line), line)
  end
end

local function test_of_a_line_that_ran_a_doubt_is_enough()
  for _, line in ipairs({
      "export PASSWORD=x", "curl -u me:word http://a", "tool --api-key abc", "curl -H 'Authorization: Bearer abc'", "sshpass -p x ssh a",
      "TOKEN='a b' run", "login --token=x", "mysql -u root -pHunter2 db",
      "redis-cli -a s3cretpw ping", "export DB_PW=swordfish", "docker login -p x", "gh auth login --with-token abc",
  }) do
    assert(Words.secret(line, true), line)
  end
  for _, line in ipairs({ "ls -la", "cat strs.csv", "make test", "make -j4 all", "ls -al", "mkdir -p x/y", "git commit -am fix", "./configure --prefix=/usr", "docker run ubuntu", "git push origin main", "cat keys.txt" }) do
    assert(not Words.secret(line, true), line)
  end
end
