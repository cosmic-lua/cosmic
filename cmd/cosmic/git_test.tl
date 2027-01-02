--- `cosmic git` (cmd/cosmic/git.tl), run in this process against a stand-in for GitHub: the round from a clone to a pull
--- request, what each command prints, and what each refuses. No network, and no git.

local bare_fixture = require("internal.build.bare_fixture")
local Fs = require("cosmic.fs")
local git = require("cmd.cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local GithubHostFixture = require("internal.build.github_host_fixture")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } } }

local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local URL <const> = "https://github.com/owner/repo"

--- Where the runs of a test happen.
local record World
  tmp: string
  host: GithubHostFixture.Host
  mut cwd: string
  mut token: string
  mut terminal: boolean
end

local function world(tmp: string): World
  local root = GitFixture.scratch(tmp, "host")
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/refs/heads/main", THIRD .. "\n"))
  return { tmp = tmp, host = GithubHostFixture.host(root, "owner/repo", "secret", false), cwd = tmp, token = "secret",
    terminal = false }
end

local function run(w: World, ...: string): bare_fixture.Ran
  local argv = bare_fixture.argv("git", { ... })
  local opts = w.host:options()
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return git.run(argv, { out = io.out, err = io.err, cwd = w.cwd, token = w.token, api = true, terminal = w.terminal,
      progress = function(_: integer, _: integer, _: string) end, request = assert(opts.request), global_config = w.tmp .. "/global" })
  end)
end

--- Runs a line that passes, and returns what it printed. On standard error it tells only its steps.
local function passes(w: World, ...: string): string
  local ran = run(w, ...)
  assert(ran.code == 0 and ran.err:gsub("git: [^\n]*\n", "") == "", table.concat({ ... }, " ") .. ": " .. ran.err)
  return ran.out
end

--- Runs a line that ends with `code`, and holds its complaint to `text`.
local function fails(w: World, code: integer, text: string, ...: string)
  local ran = run(w, ...)
  assert(ran.code == code and ran.err:find(text, 1, true) ~= nil,
    table.concat({ ... }, " ") .. ": " .. tostring(ran.code) .. " " .. ran.err)
end

local function holds(text: string, part: string)
  assert(text:find(part, 1, true) ~= nil, text)
end

--- Clones, and says who commits.
local function cloned(w: World)
  holds(passes(w, "clone", URL), "into repo, with its newest commit only")
  w.cwd = w.tmp .. "/repo"
  passes(w, "config", "user.name", "Ann")
  passes(w, "config", "user.email", "ann@example.com")
end

--- The whole round: clone, branch, change, look, stage, commit, and a pull request that names the branch and says what
--- the commit says.
local function test_from_a_clone_to_a_pull_request(tmp: string)
  local w = world(tmp)
  cloned(w)
  holds(passes(w, "status"), "on branch main, level with origin/main\nnothing changed")
  holds(passes(w, "switch", "-c", "topic"), "on the new branch topic")
  GitFixture.put(w.cwd, "sub/new.txt", "new\n")
  holds(passes(w, "status"), "not tracked (`git add`):\n  sub/new.txt")
  passes(w, "add", ".")
  holds(passes(w, "status"), "to be committed:\n  new        sub/new.txt")
  holds(passes(w, "diff"), "+new")
  holds(passes(w, "commit", "-m", "Add a file", "-m", "It is new."), "Add a file")
  holds(passes(w, "log", "--oneline"), " Add a file\n")
  holds(passes(w, "pr"), "https://github.com/owner/repo/pull/1")
  local pull = w.host.pulls[1]!
  assert(Json.string_of(pull["title"]) == "Add a file" and Json.string_of(pull["body"]) == "It is new.")
  assert(Json.string_of(pull["head"]) == "topic" and Json.string_of(pull["base"]) == "main")
  local tip = assert(w.host:branches()["refs/heads/topic"])
  assert(assert(w.host:repo():commit_info(tip)).message == "Add a file\n\nIt is new.\n")
  holds(passes(w, "status"), "level with origin/topic")
  holds(passes(w, "push", "-u", "origin", "topic"), "origin has all of topic already")
end

--- A push that would drop another's commit is refused; a pull merges it, and the push then goes.
local function test_pull_brings_what_another_pushed(tmp: string)
  local w = world(tmp)
  cloned(w)
  GitFixture.put(w.cwd, "mine.txt", "mine\n")
  passes(w, "add", "mine.txt")
  passes(w, "commit", "-m", "Mine")
  holds(passes(w, "status"), "ahead of origin/main")
  local theirs = w.host:repo()
  GitFixture.put(w.host.root, "theirs.txt", "theirs\n")
  assert(theirs:add({ "theirs.txt" }))
  local who = { name = "Bo", email = "bo@example.com", time = 1700000000, tz = "+0000" }
  local tip = assert(theirs:commit({ message = "Theirs", author = who, committer = who }))
  assert(Fs.write(w.host.root .. "/.git/refs/heads/main", tip .. "\n"))
  fails(w, 5, "run `git pull`, then push again", "push")
  assert(w.host:branches()["refs/heads/main"] == tip)
  holds(passes(w, "pull"), "merge: main is at ")
  assert(Fs.read(w.cwd .. "/theirs.txt") == "theirs\n" and Fs.read(w.cwd .. "/mine.txt") == "mine\n")
  holds(passes(w, "push"), "pushed main to https://github.com/owner/repo.git")
  assert(w.host:branches()["refs/heads/main"] ~= tip)
end

--- Paths are read from the directory the run is in, and `commit -a` takes the tracked files alone.
local function test_paths_and_commit_all(tmp: string)
  local w = world(tmp)
  cloned(w)
  local top = w.cwd
  GitFixture.put(top, "sub/one.txt", "1\n")
  GitFixture.put(top, "two.txt", "2\n")
  w.cwd = top .. "/sub"
  passes(w, "add", ".")
  local shown = passes(w, "status")
  holds(shown, "to be committed:\n  new        sub/one.txt\nnot tracked (`git add`):\n  two.txt")
  passes(w, "add", "../two.txt")
  passes(w, "commit", "-m", "Both")
  assert(Fs.write(top .. "/two.txt", "changed\n"))
  GitFixture.put(top, "three.txt", "3\n")
  assert(passes(w, "diff", ".") == "", "nothing changed under sub/")
  holds(passes(w, "diff", "../two.txt"), "+changed")
  passes(w, "commit", "-a", "-m", "All")
  holds(passes(w, "status"), "not tracked (`git add`):\n  three.txt")
  assert(Fs.remove(top .. "/two.txt"))
  passes(w, "add", "../two.txt")
  holds(passes(w, "status"), "deleted    two.txt")
  fails(w, 5, "nothing.txt: no such file", "add", "nothing.txt")
  fails(w, 5, "outside the repository", "add", "../../x")
end

--- What another party wrote does not act on the terminal; a pipe gets a diff as it is.
local function test_other_peoples_text_does_not_act_on_the_terminal(tmp: string)
  local w = world(tmp)
  cloned(w)
  GitFixture.put(w.cwd, "a.txt", "\27]0;title\7\n")
  passes(w, "add", "a.txt")
  holds(passes(w, "diff"), "+\27]0;title\7")
  passes(w, "commit", "-m", "Sub\27[2Jject")
  assert(passes(w, "log"):find("\27", 1, true) == nil)
  w.terminal = true
  assert(Fs.write(w.cwd .. "/a.txt", "\27]0;other\7\n"))
  local shown = passes(w, "diff")
  holds(shown, "\27[32m+\\x1B]0;other\\x07\27[0m")
end

--- Each refusal says what to do instead.
local function test_refusals_say_what_to_do(tmp: string)
  local w = world(tmp)
  fails(w, 5, "", "status")
  fails(w, 2, "clone takes a URL", "clone")
  cloned(w)
  fails(w, 5, "nothing is staged", "commit", "-m", "x")
  fails(w, 2, "-m <text>", "commit")
  fails(w, 5, "run `git switch -c <branch>` to move your commits", "pr")
  fails(w, 5, "`git fetch origin <branch>` to fetch one", "switch", "gone")
  fails(w, 2, "the remote is origin, not upstream", "push", "upstream")
  fails(w, 2, "not core.pager", "config", "core.pager", "x")
  w.token = ""
  fails(w, 5, "says which token", "push")
  w.token = "wrong"
  passes(w, "switch", "-c", "topic")
  fails(w, 5, "Bad credentials", "push")
  fails(w, 5, "the sign-in has ended", "push")
  -- One that the App is not installed on is not there for its token.
  w.token = "secret"
  fails(w, 5, "choose it at https://github.com/apps/", "clone", "https://github.com/owner/other")
end

--- A branch needs nobody's name; `init` makes a repository, and `config --global` one file for all.
local function test_init_and_the_global_config(tmp: string)
  local w = world(tmp)
  passes(w, "clone", URL)
  w.cwd = tmp .. "/repo"
  passes(w, "switch", "-c", "nobody")
  w.cwd = tmp
  passes(w, "init", "mine")
  w.cwd = tmp .. "/mine"
  holds(passes(w, "status"), "on branch main, with no commit yet")
  passes(w, "config", "--global", "user.name", "Ann")
  holds(assert(Fs.read(tmp .. "/global")), 'name = "Ann"')
  fails(w, 5, "no remote named origin", "push")
end

--- `add` says why it stages nothing: an ignored file, a repository inside this one. `.` leaves such a repository out.
local function test_add_says_what_it_leaves_out(tmp: string)
  local w = world(tmp)
  cloned(w)
  GitFixture.put(w.cwd, ".gitignore", "*.log\n")
  GitFixture.put(w.cwd, "a.log", "a\n")
  GitFixture.put(w.cwd, "b.txt", "b\n")
  GitFixture.empty(w.cwd .. "/inner")
  GitFixture.loose_commit(w.cwd .. "/inner", {})
  fails(w, 5, "a.log is ignored", "add", "b.txt", "a.log")
  assert(passes(w, "status"):find("to be committed", 1, true) == nil)
  fails(w, 5, "inner is a repository of its own", "add", "inner")
  GitFixture.put(w.cwd, "inner/f", "f\n")
  fails(w, 5, "inner/f is in a repository of its own, inner", "add", "inner/f")
  fails(w, 0, "inner/ is a repository of its own, and is left out", "add", ".")
  holds(passes(w, "status"), "new        b.txt\nnot tracked (`git add`):\n  inner/")
  passes(w, "add", "b.txt")
end

--- On a branch origin was not seen to have, a fetch in a cut clone brings the branch the clone was made of.
local function test_fetch_on_a_new_branch(tmp: string)
  local w = world(tmp)
  cloned(w)
  passes(w, "switch", "-c", "topic")
  holds(passes(w, "fetch"), "origin/main is at ")
  holds(passes(w, "pull", "--depth", "2", "origin", "main"), ": topic is at ")
end

--- Commits `path` on the host's main branch, over its tip.
local function theirs(w: World, path: string): string
  local repo = w.host:repo()
  GitFixture.put(w.host.root, path, path .. "\n")
  assert(repo:add({ path }))
  local who = { name = "Bo", email = "bo@example.com", time = 1700000000, tz = "+0000" }
  local tip = assert(repo:commit({ message = path .. "\n", author = who, committer = who }))
  assert(Fs.write(w.host.root .. "/.git/refs/heads/main", tip .. "\n"))
  return tip
end

--- Origin's main has moved on since the clone, and the clone's base is a commit that GitHub signed, which its API takes
--- from nobody: a pull request sends only what the branch added, and tells each step.
local function test_a_pull_request_from_an_older_base_sends_only_its_own(tmp: string)
  local w = world(tmp)
  local plain = assert(w.host:repo():read(THIRD)).data
  local head, message = plain:match("^(.-)\n(\n.*)$")
  local signed = GitFixture.loose(w.host.root, "commit", head! ..
      "\ngpgsig -----BEGIN PGP SIGNATURE-----\n abc\n -----END PGP SIGNATURE-----\n" .. message!)
  assert(Fs.write(w.host.root .. "/.git/refs/heads/main", signed .. "\n"))
  cloned(w)
  theirs(w, "theirs.txt")
  passes(w, "switch", "-c", "topic")
  GitFixture.put(w.cwd, "mine.txt", "mine\n")
  passes(w, "add", ".")
  passes(w, "commit", "-m", "Mine")
  w.host.asked = {}
  local ran = run(w, "pr")
  assert(ran.code == 0, ran.err)
  local steps: mut {string} = {}
  for line in ran.err:gmatch("[^\n]+") do
    steps[#steps + 1] = line
  end
  assert(table.concat(steps, "\n") == "git: asking https://github.com/owner/repo.git for its branches\n" ..
      "git: sending the commits of topic\ngit: updating origin/topic here\ngit: opening the pull request", ran.err)
  local sent: mut {string} = {}
  for _, line in ipairs(w.host.asked) do
    if line:sub(1, 5) == "POST " then sent[#sent + 1] = line:match("[^/]+$")! end
  end
  assert(table.concat(sent, " ") == "blobs trees commits refs pulls", table.concat(sent, " "))
  local tip = assert(w.host:branches()["refs/heads/topic"])
  assert(assert(w.host:repo():commit_info(tip)).parents[1] == signed)
end
