--- cosmic.github_carrier against a stand-in for GitHub's API over a repository on disk: what a clone brings, what a
--- push makes there, and what each refuses. No network.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Github = require("cosmic.github")
local GithubCarrier = require("cosmic.github_carrier")
local GithubHostFixture = require("internal.build.github_host_fixture")
local type Http = require("cosmic.http")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } } }

local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local URL <const> = "https://github.com/owner/repo.git"
local TIMEOUT <const> = Clock.seconds(30)
local ANN <const>: Git.Person = { name = "Ann Öberg", email = "ann@example.com", time = 1700000000, tz = "+0530" }

--- The scratch repository, held by a stand-in.
local function hosted(tmp: string, private: boolean): GithubHostFixture.Host
  assert(Fs.mkdirs(tmp))
  local root = GitFixture.scratch(tmp, "host")
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/refs/heads/main", THIRD .. "\n"))
  return GithubHostFixture.host(root, "owner/repo", "secret", private)
end

local function carrier(host: GithubHostFixture.Host, token: string): Git.Carrier
  local opts = host:options()
  return GithubCarrier.new(token, assert(Github.repository(URL)), { timeout_ns = TIMEOUT, request = opts.request })
end

local function clone(host: GithubHostFixture.Host, token: string, path: string, depth?: integer): Git.Repo
  return assert(Git.clone(URL, path, { carrier = carrier(host, token), timeout_ns = TIMEOUT, depth = depth }))
end

--- Writes `text` at `path` and commits it as Ann.
local function commit(repo: Git.Repo, path: string, text: string, message: string): string
  GitFixture.put(assert(repo.worktree), path, text)
  assert(repo:add({ path }))
  return assert(repo:commit({ message = message, author = ANN, committer = ANN }))
end

--- A clone has the remote's history and files, byte for byte; a public repository's files come from its file host, with
--- no token, and a private one's from the API.
local function test_clone_brings_the_history_and_the_files(tmp: string)
  for _, private in ipairs({ false, true }) do
    local host = hosted(tmp .. "/" .. tostring(private), private)
    local repo = clone(host, if private then "secret" else "" end, tmp .. "/" .. tostring(private) .. "/clone")
    assert(repo:head() == THIRD)
    assert(#assert(repo:log()) == 3)
    local status = assert(repo:status())
    assert(status.branch == "main" and #status.staged + #status.unstaged + #status.untracked == 0)
    for path, e in pairs(assert(repo:files("HEAD"))) do
      assert(assert(repo:read(e.oid)).data == assert(host:repo():read(e.oid)).data, path)
    end
    local raw = false
    for _, line in ipairs(host.asked) do
      if line:find("raw.githubusercontent.com", 1, true) ~= nil then raw = true end
    end
    assert(raw == (not private), "where the files come from")
  end
end

--- What the host of public files does not give comes from the API.
local function test_files_come_by_the_api_where_their_host_refuses(tmp: string)
  local host = hosted(tmp, false)
  local request = assert(host:options().request)
  local repo = assert(Git.clone(URL, tmp .. "/clone", { timeout_ns = TIMEOUT, carrier = GithubCarrier.new("", assert(Github.repository(URL)), {
    timeout_ns = TIMEOUT, request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      if url:find("raw.githubusercontent.com", 1, true) ~= nil then
        return { status = 200, headers = {}, body = "other" }
      end
      return request(method, url, opts)
    end }) }))
  local status = assert(repo:status())
  assert(#status.staged + #status.unstaged + #status.untracked == 0)
end

--- What fails for a moment is asked for again there, and not from the API, which answers few without a token.
local function test_what_fails_once_is_asked_for_again(tmp: string)
  for _, private in ipairs({ false, true }) do
    local host = hosted(tmp .. "/" .. tostring(private), private)
    host.asked = {}
    local request = assert(host:options().request)
    local first: mut {string: boolean} = {}
    local token = if private then "secret" else "" end
    assert(Git.clone(URL, tmp .. "/" .. tostring(private) .. "/clone", { timeout_ns = TIMEOUT, carrier = GithubCarrier.new(token, assert(Github.repository(URL)), {
      timeout_ns = TIMEOUT, request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        if (url:find("raw.githubusercontent.com", 1, true) ~= nil or url:find("/graphql", 1, true) ~= nil) and first[url] == nil then
          first[url] = true
          return nil, Failure.new("the connection broke")
        end
        return request(method, url, opts)
      end }) }))
    assert(next(first) ~= nil)
    for _, line in ipairs(host.asked) do
      assert(line:find("git/blobs", 1, true) == nil, line)
    end
  end
end

--- The texts of a private repository come together, and a file that is no text by itself.
local function test_private_texts_come_in_one_request(tmp: string)
  local host = hosted(tmp, true)
  commit(host:repo(), "binary", "a\0b", "binary")
  host.asked = {}
  local repo = clone(host, "secret", tmp .. "/clone", 1)
  local status = assert(repo:status())
  assert(#status.staged + #status.unstaged + #status.untracked == 0)
  local texts, files = 0, 0
  for _, line in ipairs(host.asked) do
    if line:find("/graphql", 1, true) ~= nil then texts = texts + 1 end
    if line:find("git/blobs", 1, true) ~= nil then files = files + 1 end
  end
  assert(texts == 1 and files == 1, table.concat(host.asked, "\n"))
end

--- With a depth the history is cut, and a later fetch with a greater one brings the rest.
local function test_a_depth_cuts_the_history_and_a_greater_one_mends_it(tmp: string)
  local host = hosted(tmp, false)
  local repo = clone(host, "", tmp .. "/clone", 1)
  assert(#assert(repo:log()) == 1 and repo:shallow())
  assert(repo:fetch(URL, { "HEAD" }, { carrier = carrier(host, ""), timeout_ns = TIMEOUT, depth = 5, remote = "origin" }))
  assert(#assert(repo:log()) == 3 and not repo:shallow())
end

--- A cut clone takes what came since, also when that is many commits, and joins it to what it holds. A fetch of more than
--- the carrier takes asks for no file before it refuses.
local function test_a_cut_clone_takes_many_new_commits(tmp: string)
  local host = hosted(tmp, false)
  local repo = clone(host, "", tmp .. "/clone", 1)
  local data = assert(host:repo():read(THIRD)).data
  local tip = THIRD
  local function grows(count: integer)
    for _ = 1, count do
      tip = GitFixture.loose(host.root, "commit", (data:gsub("\nparent %x+", "\nparent " .. tip)))
    end
    assert(Fs.write(host.root .. "/.git/refs/heads/main", tip .. "\n"))
  end
  local told: mut {string} = {}
  local function fetched(): (Git.Fetched) | (nil, Failure)
    local through = GithubCarrier.new("", assert(Github.repository(URL)), { timeout_ns = TIMEOUT,
      request = host:options().request, progress = function(done: integer, of: integer, part: GithubCarrier.Part)
        if done == of then told[#told + 1] = tostring(of) .. " " .. part end
      end })
    return repo:fetch(URL, { "refs/heads/main" }, { carrier = through, timeout_ns = TIMEOUT, remote = "origin" })
  end
  grows(300)
  assert(fetched())
  assert(repo:merge_base(THIRD, tip) == THIRD and #assert(repo:log({ from = tip })) == 301)
  assert(table.concat(told, ", ") == "300 commit", table.concat(told, ", "))
  grows(GithubCarrier.MOST_COMMITS + 1)
  host.asked = {}
  local none, why = fetched()
  assert(none == nil and tostring(why):find("`--depth`", 1, true) ~= nil, tostring(why))
  assert(table.concat(host.asked, "\n"):find("git/trees", 1, true) == nil)
end

--- A branch that began before the cut and was merged since does not bring all the history before it: the fetch cuts at
--- the commit where the branch began.
local function test_a_cut_clone_stays_cut_at_an_older_branch(tmp: string)
  local host = hosted(tmp, false)
  local repo = clone(host, "", tmp .. "/clone", 1)
  local data = assert(host:repo():read(THIRD)).data
  local second = assert(host:repo():commit_info(THIRD)).parents[1]!
  local side = GitFixture.loose(host.root, "commit", data .. "Side\n")
  local merge = GitFixture.loose(host.root, "commit",
    (data:gsub("\nparent %x+", "\nparent " .. THIRD .. "\nparent " .. side)))
  assert(Fs.write(host.root .. "/.git/refs/heads/main", merge .. "\n"))
  assert(repo:fetch(URL, { "refs/heads/main" }, { carrier = carrier(host, ""), timeout_ns = TIMEOUT, remote = "origin" }))
  local came: mut {string:boolean} = {}
  for _, c in ipairs(assert(repo:log({ from = merge }))) do
    came[c.oid] = true
  end
  for _, oid in ipairs({ merge, side, THIRD, second }) do
    assert(came[oid] == true, oid)
  end
  local first = assert(host:repo():commit_info(second)).parents[1]!
  assert(not repo:has(first) and repo:shallow() and repo:merge_base(THIRD, merge) == THIRD)
  -- The next fetch has nothing to bring, and a depth still takes the rest.
  assert(repo:fetch(URL, { "refs/heads/main" }, { carrier = carrier(host, ""), timeout_ns = TIMEOUT, remote = "origin" }))
  assert(repo:fetch(URL, { "refs/heads/main" }, { carrier = carrier(host, ""), timeout_ns = TIMEOUT, depth = 9, remote = "origin" }))
  assert(repo:has(first) and not repo:shallow())
end

--- A branch with a history of its own comes whole beside one that goes on from the cut.
local function test_a_cut_clone_takes_an_unrelated_branch(tmp: string)
  local host = hosted(tmp, false)
  local repo = clone(host, "", tmp .. "/clone", 1)
  local data = assert(host:repo():read(THIRD)).data
  local root = GitFixture.loose(host.root, "commit", (data:gsub("\nparent %x+", "")))
  local pages = GitFixture.loose(host.root, "commit", (data:gsub("\nparent %x+", "\nparent " .. root)))
  local tip = GitFixture.loose(host.root, "commit", (data:gsub("\nparent %x+", "\nparent " .. THIRD)))
  assert(Fs.write(host.root .. "/.git/refs/heads/main", tip .. "\n"))
  assert(Fs.write(host.root .. "/.git/refs/heads/pages", pages .. "\n"))
  assert(repo:fetch(URL, { "refs/heads/main", "refs/heads/pages" },
    { carrier = carrier(host, ""), timeout_ns = TIMEOUT, remote = "origin" }))
  assert(#assert(repo:log({ from = tip })) == 2 and #assert(repo:log({ from = pages })) == 2)
  assert(repo:merge_base(THIRD, tip) == THIRD and repo:has(root))
end

--- A commit GitHub tells with no zone, a signed one, and a tree too large for one list come as they are.
local function test_commits_and_trees_are_made_again(tmp: string)
  local host = hosted(tmp, false)
  local on = host:repo()
  local zoned = commit(on, "deep/er/x.txt", "x\n", "Zoned\n")
  local plain = assert(on:read(zoned)).data
  local signed = GitFixture.loose(host.root, "commit", (plain:gsub("^(tree %x+\n)parent %x+\n", "%1parent " .. zoned .. "\n")
    :gsub("\n\nZoned\n$", "\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n abc\n -----END PGP SIGNATURE-----\n\nSigned\n")))
  assert(Fs.write(host.root .. "/.git/refs/heads/main", signed .. "\n"))
  host.cuts_trees = true
  local repo = clone(host, "", tmp .. "/clone")
  local log = assert(repo:log())
  assert(#log == 5 and log[1]!.oid == signed and log[2]!.oid == zoned and log[2]!.author.tz == "+0530")
  assert(assert(Fs.read(tmp .. "/clone/deep/er/x.txt")) == "x\n")
end

--- A file's bytes are held to its name: the file host is asked again for wrong ones, and those of the API
--- are the failure, and nothing is left of the clone.
local function test_a_wrong_file_is_refused(tmp: string)
  local host = hosted(tmp, false)
  host.wrong_file = "other"
  clone(host, "", tmp .. "/clone")
  host.private = true
  host.wrong_file = "other"
  local repo, why = Git.clone(URL, tmp .. "/second", { carrier = carrier(host, "secret"), timeout_ns = TIMEOUT })
  assert(repo == nil and tostring(why):find("is not blob", 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(tmp .. "/second")).exists)
end

--- A push makes the commits on GitHub under the hashes they have here, moves the branch, and makes a new one.
local function test_push_makes_the_same_commits(tmp: string)
  local host = hosted(tmp, true)
  local repo = clone(host, "secret", tmp .. "/clone", 1)
  commit(repo, "new/dir/a.txt", "one\n", "One\n")
  local tip = commit(repo, "b.bin", "\0\255two", "Two, ünicode\n")
  for _, name in ipairs({ "main", "topic" }) do
    assert(repo:push(URL, { { ref = "refs/heads/" .. name, new = "HEAD", old = if name == "main" then THIRD else nil end } },
      { carrier = carrier(host, "secret"), timeout_ns = TIMEOUT }))
  end
  assert(host:branches()["refs/heads/main"] == tip and host:branches()["refs/heads/topic"] == tip)
  local log = assert(host:repo():log({ from = tip }))
  assert(#log == 5 and log[1]!.message == "Two, ünicode\n" and log[1]!.author.name == "Ann Öberg")
  assert(assert(host:repo():read(assert(host:repo():files(tip))["b.bin"]!.oid)).data == "\0\255two")
end

--- A push stops before the branch moves where GitHub makes another commit than this one, and where the branch has gone
--- on meanwhile.
local function test_push_that_would_lose_work_moves_no_branch(tmp: string)
  local host = hosted(tmp, true)
  local repo = clone(host, "secret", tmp .. "/clone")
  commit(repo, "a.txt", "one\n", "One\n")
  local function pushed(): string
    local ok, why = repo:push(URL, { { ref = "refs/heads/main", new = "HEAD", old = THIRD } },
      { carrier = carrier(host, "secret"), timeout_ns = TIMEOUT })
    assert(ok == nil)
    return tostring(why)
  end
  host.forgets_zones = true
  local why = pushed()
  assert(why:find("so nothing was pushed", 1, true) ~= nil, why)
  assert(host:branches()["refs/heads/main"] == THIRD)
  host.forgets_zones = false
  local theirs = commit(host:repo(), "theirs.txt", "t\n", "Theirs\n")
  assert(Fs.write(host.root .. "/.git/refs/heads/main", theirs .. "\n"))
  pushed()
  assert(host:branches()["refs/heads/main"] == theirs)
end

--- What a repository that is not there, one with no commit and a push with no token are answered.
local function test_refusals_name_what_to_do(tmp: string)
  local host = hosted(tmp, true)
  local _, hidden = Git.clone(URL, tmp .. "/a", { carrier = carrier(host, ""), timeout_ns = TIMEOUT })
  assert(tostring(hidden):find("a private one needs a token", 1, true) ~= nil, tostring(hidden))
  local repo = clone(host, "secret", tmp .. "/clone")
  commit(repo, "a.txt", "one\n", "One\n")
  local opts: Git.PushOptions = { carrier = carrier(host, "secret"), timeout_ns = TIMEOUT }
  assert(Fs.remove(host.root .. "/.git/refs/heads/main"))
  local _, empty = repo:push(URL, { { ref = "refs/heads/main", new = "HEAD" } }, opts)
  assert(tostring(empty):find("add a file to it on github.com first", 1, true) ~= nil, tostring(empty))
end
