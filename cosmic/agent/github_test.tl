--- cosmic.agent.github against canned replies: a push's from `script`, the API's from a fake `request`. No git
--- program runs and no network is reached.

local Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local AgentGithub = require("cosmic.agent.github")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Github = require("cosmic.github")
local Hash = require("cosmic.hash")
local GithubFixture = require("internal.build.github_fixture")
local Key = require("cosmic.key")
local Sessions = require("cosmic.agent.sessions")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } } }

--- HEAD and HEAD~1 of testdata/git/scratch.
local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local SECOND <const> = "b3209d672ef8550a275cec65a026cb24b8df9ca0"
local ORIGIN <const> = "https://github.com/whilp/scratch"

--- An App key, made once: RSA, as GitHub makes them.
local KEY <const> = Key.generate("rsa")

local type Sent = GithubFixture.Sent
local fake = GithubFixture.fake

--- What `vars` sets, as [`Env.get`] reads it.
local function env(vars: {string: string}): function(string): string?
  return function(name: string): string? return vars[name] end
end

--- Why `got` and `why` are not a refusal that says `want`.
local function refused(got: any, why: Failure?, want: string)
  assert(got == nil and tostring(why):find(want, 1, true) ~= nil, tostring(why))
end

--- A copy of the scratch repository at `tmp`, with `origin` as its remote origin where given.
local function scratch(tmp: string, origin?: string): Git.Repo
  assert(Fs.mkdirs(tmp))
  local root = tmp .. "/repo"
  assert(Fs.copy_tree("testdata/git/scratch", root))
  assert(Fs.rename(root .. "/dotgit", root .. "/.git"))
  if origin ~= nil then
    local config = assert(Fs.read(root .. "/.git/config"))
    assert(Fs.write(root .. "/.git/config", config .. "[remote \"origin\"]\n\turl = " .. origin .. "\n"))
  end
  return assert(Git.open(root))
end

local function pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

local function reply(kind: string, body: string): string
  return "HTTP/1.1 200 OK\r\nContent-Type: " .. kind .. "\r\nContent-Length: " .. tostring(#body) ..
    "\r\nConnection: close\r\n\r\n" .. body
end

local ZERO <const> = string.rep("0", 40)

--- A receive-pack advertisement of `refs` (name, oid pairs), as GitHub sends one.
local function advertised(refs: {{string}}): string
  local caps = "report-status atomic delete-refs ofs-delta"
  local lines: mut {string} = { pkt("# service=git-receive-pack\n"), "0000" }
  if #refs == 0 then lines[#lines + 1] = pkt(ZERO .. " capabilities^{}\0" .. caps .. "\n") end
  for i, r in ipairs(refs) do
    lines[#lines + 1] = pkt(r[2]! .. " " .. r[1]! .. (if i == 1 then "\0" .. caps else "" end) .. "\n")
  end
  lines[#lines + 1] = "0000"
  return reply("application/x-git-receive-pack-advertisement", table.concat(lines))
end

--- A receive-pack report that `ref` was set.
local function reported(ref: string): string
  return reply("application/x-git-receive-pack-result", pkt("unpack ok\n") .. pkt("ok " .. ref .. "\n") .. "0000")
end

--- The forge `vars` sets up, which must be one.
local function set_up(vars: {string: string}, read?: function(string): (string) | (nil, Failure),
                      github?: Github.Options): AgentGithub.Forge
  local made, why = AgentGithub.from(env(vars), read, github)
  if made == nil or made == false then error("no forge: " .. tostring(why)) end
  return made
end

--- `forge`, pushing against `script`: what it pushed is shared with it.
local function scripted(forge: AgentGithub.Forge, script: {string}, sent?: mut {string}): AgentGithub.Forge
  return { ...forge, script = script, sent = sent, url = "http://github.test/whilp/scratch.git" }
end

--- A forge with the fine-grained token `t`, pushing against `script`.
local function forge_of(script: {string}, sent?: mut {string}, github?: Github.Options): AgentGithub.Forge
  return scripted(set_up({ GITHUB_TOKEN = "t" }, nil, github), script, sent)
end

--- `repo` read for a push here, as a process held as the commands are reads it for the agent.
local function reads(repo: Git.Repo): AgentGithub.Reads
  return function(asked: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure)
    return AgentGithub.read(assert(Git.open(repo.worktree, { plain = true })), asked)
  end
end

--- `forge` with the origin that `repo` has now, where none was fixed before.
local function onto(forge: AgentGithub.Forge, repo: Git.Repo): AgentGithub.Forge
  return if forge.origin ~= nil then forge else AgentGithub.fixed(forge, repo.worktree) end
end

local function push(forge: AgentGithub.Forge, repo: Git.Repo, branch: string): (AgentGithub.Pushed) | (nil, Failure)
  return AgentGithub.push(onto(forge, repo), reads(repo), branch)
end

local function pull(forge: AgentGithub.Forge, repo: Git.Repo, asked: AgentGithub.NewPull): (Github.Pull) | (nil, Failure)
  return AgentGithub.pull(onto(forge, repo), reads(repo), asked)
end

local function carried(forge: AgentGithub.Forge, repo: Git.Repo, branch: string): (AgentGithub.Carried) | (nil, Failure)
  return AgentGithub.carried(onto(forge, repo), reads(repo), branch)
end

--- No credential sets no forge; a credential set twice, half an App's, or a prefix that is no branch name, is
--- refused; a token is handed as it is set.
local function test_from_reads_one_credential()
  assert(AgentGithub.from(env({})) == false)
  assert(AgentGithub.from(env({ GITHUB_TOKEN = "", GITHUB_APP_CLIENT_ID = "" })) == false)
  local got, why = AgentGithub.from(env({ GITHUB_APP_KEY_FILE = "k.pem" }))
  refused(got, why, "GITHUB_APP_KEY_FILE is set with no GITHUB_APP_CLIENT_ID")
  got, why = AgentGithub.from(env({ GITHUB_TOKEN = "t", GITHUB_APP_CLIENT_ID = "Iv1" }))
  refused(got, why, "both GITHUB_TOKEN and GITHUB_APP_CLIENT_ID are set")
  got, why = AgentGithub.from(env({ GITHUB_APP_CLIENT_ID = "Iv1" }))
  refused(got, why, "GITHUB_APP_CLIENT_ID is set with no GITHUB_APP_KEY_FILE")
  for prefix, want in pairs({ [""] = "does not end with '/'", ["ma"] = "does not end with '/'",
      ["a b/"] = "holds a character", ["-x/"] = "starts with '-'", ["a..b/"] = "is no branch name git takes" }) do
    got, why = AgentGithub.from(env({ GITHUB_TOKEN = "t", COSMIC_AGENT_BRANCH_PREFIX = prefix }))
    refused(got, why, "COSMIC_AGENT_BRANCH_PREFIX " .. want)
  end
  local forge = set_up({ GITHUB_TOKEN = "t" })
  assert(forge.prefix == "agent/", "the default prefix")
  local repo = assert(Github.repository(ORIGIN))
  assert(forge.token(repo) == "t")
  forge = set_up({ GITHUB_TOKEN = "t", COSMIC_AGENT_BRANCH_PREFIX = "bot/" })
  assert(forge.prefix == "bot/", "a set prefix")
end

--- What a push carries is told by the messages of the commits the origin lacks, as the origin says, and each file they
--- change, a file taken back too; a push of another commit than the judged one is refused.
local function test_a_judged_push_carries_what_was_judged(tmp: string)
  local dir = tmp .. "/repo"
  local repo = assert(Git.init(dir))
  local who: Git.Person = { name = "A", email = "a@example.com", time = 0, tz = "+0000" }
  local function commit(name: string, text: string?): string
    if text == nil then
      assert(Fs.remove(dir .. "/" .. name))
    else
      assert(Fs.mkdirs(dir .. "/sub/deep"))
      assert(Fs.write(dir .. "/" .. name, text))
    end
    assert(repo:add({ name }))
    return assert(repo:commit({ message = "change " .. name .. "\n\nmore", author = who, committer = who }))
  end
  local config = dir .. "/.git/config"
  assert(Fs.write(config, assert(Fs.read(config)) .. '[remote "origin"]\n\turl = ' .. ORIGIN .. "\n"))
  local base = commit("sub/deep/a.txt", "a")
  local forge = forge_of({ advertised({ { "refs/heads/main", base }, { "refs/tags/unknown", THIRD } }) })
  local _ = commit("sub/deep/x.env", "secret")
  local head = commit("sub/deep/x.env", nil)
  -- What the clone last fetched is a command's to write, and says nothing here.
  assert(Fs.mkdirs(dir .. "/.git/refs/remotes/origin"))
  assert(Fs.write(dir .. "/.git/refs/remotes/origin/main", head .. "\n"))
  assert(Fs.write(dir .. "/.git/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/main\n"))
  local sends = assert(carried(forge, repo, "agent/x"))
  assert(sends.head == head and sends.given == '{"commits":["change sub/deep/x.env\\n\\nmore","change sub/deep/x.env\\n\\nmore"],"files":["sub/deep/x.env"]}',
    tostring(sends.given))
  local got, why = carried(forge, repo, "main")
  refused(got, why, "does not start with agent/")
  forge.judged = { ["agent/x"] = { ...sends, head = base } }
  local pushed, push_why = push(forge, assert(Git.open(dir)), "agent/x")
  refused(pushed, push_why, "HEAD moved to " .. head)
  -- Where the history ends is a command's to write: what was judged of a history cut short is not the whole that is sent.
  local origin = advertised({ { "refs/heads/main", base }, { "refs/tags/unknown", THIRD } })
  assert(Fs.write(dir .. "/.git/shallow", head .. "\n"))
  local cut = assert(carried(scripted(forge, { origin }), repo, "agent/x"))
  assert(cut.head == head and cut.given == '{"commits":["change sub/deep/x.env\\n\\nmore"],"files":["sub/deep/a.txt"]}',
    tostring(cut.given))
  assert(Fs.remove(dir .. "/.git/shallow"))
  forge.judged = { ["agent/x"] = cut }
  pushed, push_why = push(scripted(forge, { origin, reported("refs/heads/agent/x") }), repo, "agent/x")
  refused(pushed, push_why, "what the push sends changed since it was judged")
  forge.judged = { ["agent/x"] = sends }
  assert(push(scripted(forge, { origin, reported("refs/heads/agent/x") }), repo, "agent/x"))
  forge.judged = nil
  local _ = commit("long.txt", "x")
  for n = 1, 50 do
    local _ = commit("long.txt", tostring(n))
  end
  sends = assert(carried(forge, repo, "agent/x"))
  assert(sends.given == nil and assert(sends.unread):find("more than auto mode can read", 1, true) ~= nil)
end

--- A directory whose mode is written with a zero before it, as git reads it too, hides nothing of what is in it.
local function test_an_odd_directory_mode_hides_no_file(tmp: string)
  local repo = scratch(tmp, ORIGIN)
  local function put(kind: string, body: string): string
    local bytes = kind .. " " .. tostring(#body) .. "\0" .. body
    local oid = Codec.hex(Hash.digest("unsafe-sha1", bytes))
    assert(Fs.mkdirs(repo.gitdir .. "/objects/" .. oid:sub(1, 2)))
    assert(Fs.write(repo.gitdir .. "/objects/" .. oid:sub(1, 2) .. "/" .. oid:sub(3), assert(Compress.encode("zlib", bytes))))
    return oid
  end
  local function raw(oid: string): string return assert(Codec.unhex(oid)) end
  local inner = put("tree", "100644 secret.env\0" .. raw(put("blob", "secret")))
  local who = "A <a@example.com> 0 +0000"
  local head = put("commit", "tree " .. put("tree", "040000 docs\0" .. raw(inner)) .. "\nauthor " .. who .. "\ncommitter " .. who .. "\n\nodd\n")
  assert(Fs.write(repo.gitdir .. "/HEAD", head .. "\n"))
  local sends = assert(carried(forge_of({ advertised({}) }), repo, "agent/x"))
  assert(sends.given == '{"commits":["odd"],"files":["docs/secret.env"]}', tostring(sends.given or sends.unread))
end

--- An annotated tag of the origin says that it holds the commit that the tag names.
local function test_a_tag_of_the_origin_holds_its_commit(tmp: string)
  local repo = scratch(tmp, ORIGIN)
  local function told(oid: string): string
    return assert(assert(carried(forge_of({ advertised({ { "refs/tags/v1", oid } }) }), repo, "agent/x")).given)
  end
  local tag, commit = "282b19966d72a810b3332c2f7f2305c8934d14ea", "f0f5f8b007a63964697ba58b7f7b0119a6b800f6"
  assert(told(tag) == told(commit) and told(tag) ~= told(ZERO), told(tag))
end

--- An App's installation token is made for the origin once, and used again within its time; a key that cannot be
--- read, or is not RSA, is refused.
local function test_an_app_token_is_made_once()
  local function read_key(pem: string): function(string): (string) | (nil, Failure)
    return function(path: string): (string) | (nil, Failure)
      if path ~= "app.pem" then return nil, Failure.new(path .. ": no such file") end
      return pem
    end
  end
  local vars = { GITHUB_APP_CLIENT_ID = "Iv23abc", GITHUB_APP_KEY_FILE = "app.pem" }
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = '{"id": 42}' },
    { status = 201, body = '{"token": "ghs_x", "expires_at": "2026-11-28T21:00:00Z"}' } }, sent)
  local forge = set_up(vars, read_key(KEY:pem()), opts)
  local repo = assert(Github.repository(ORIGIN))
  assert(forge.token(repo) == "ghs_x")
  assert(forge.token(repo) == "ghs_x")
  assert(#sent == 2, tostring(#sent))
  assert(sent[1]!.url:find("/repos/whilp/scratch/installation", 1, true) ~= nil, sent[1]!.url)
  local got, why = AgentGithub.from(env(vars), read_key(Key.generate("p256"):pem()), opts)
  refused(got, why, "a GitHub App's key is RSA, and this one is p256")
  got, why = AgentGithub.from(env({ GITHUB_APP_CLIENT_ID = "Iv1", GITHUB_APP_KEY_FILE = "gone.pem" }), read_key(""))
  refused(got, why, "GITHUB_APP_KEY_FILE: gone.pem: no such file")
end

--- A push sends HEAD to a new branch of the origin with the token as git's password, and moves that branch
--- forward again; a branch the session did not push, or HEAD that does not descend from what it pushed, is refused.
local function test_push_makes_a_branch_and_moves_it_forward(tmp: string)
  local repo = scratch(tmp, ORIGIN)
  local sent: mut {string} = {}
  local forge = forge_of({ advertised({}), reported("refs/heads/agent/x") }, sent)
  local pushed = assert(push(forge, repo, "agent/x"))
  assert(pushed.branch == "agent/x" and pushed.oid == THIRD, pushed.oid)
  assert(sent[1]!:find("^GET /whilp/scratch.git/info/refs%?service=git%-receive%-pack ") ~= nil, sent[1]!)
  assert(sent[2]!:find("Authorization: Basic " .. Codec.base64("x-access-token:t") .. "\r\n", 1, true) ~= nil,
    sent[2]!)
  assert(sent[2]!:find(ZERO .. " " .. THIRD .. " refs/heads/agent/x", 1, true) ~= nil, "a new branch")
  -- The same branch again names what this session pushed as old: a remote that has it there already is done.
  assert(push(scripted(forge, { advertised({ { "refs/heads/agent/x", THIRD } }) }), repo, "agent/x"))
  -- HEAD moved back is no fast-forward of what was pushed: refused before the remote is reached.
  assert(Fs.write(repo.gitdir .. "/HEAD", SECOND .. "\n"))
  local moved = assert(Git.open(repo.worktree!))
  local got, why = push(scripted(forge, {}), moved, "agent/x")
  refused(got, why, "HEAD does not descend from " .. THIRD .. ", which this session pushed to the branch")
  -- A branch that exists on the remote, which this session did not push, is the remote's to refuse.
  got, why = push(scripted(forge, { advertised({ { "refs/heads/agent/y", THIRD } }) }), moved, "agent/y")
  assert(got == nil and tostring(why):find("agent/y", 1, true) ~= nil, tostring(why))
end

--- A session gone on with in a later run moves forward the branch it pushed in an earlier one: the forge keeps each
--- push in sessions.db and starts from what it kept. A session that did not push the branch is refused.
local function test_a_continued_session_moves_its_branch_forward(tmp: string)
  local db = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  local other = assert(Sessions.start(db, "/", "m", 0))
  local function run_of(session: integer, script: {string}, sent?: mut {string}): AgentGithub.Forge
    return { ...forge_of(script, sent), pushed = assert(Sessions.pushed(db, session)),
      keep = function(repo: string, branch: string, oid: string): (true) | (nil, Failure)
        return Sessions.keep_push(db, session, repo, branch, oid)
      end }
  end
  local repo = scratch(tmp, ORIGIN)
  assert(Fs.write(repo.gitdir .. "/HEAD", SECOND .. "\n"))
  local first = assert(Git.open(repo.worktree!))
  assert(push(run_of(id, { advertised({}), reported("refs/heads/agent/x") }), first, "agent/x"))
  assert(assert(assert(Sessions.pushed(db, id))["whilp/scratch"])["agent/x"] == SECOND)
  -- A later run of the session, with a new forge: HEAD moved on from what the first run pushed.
  assert(Fs.write(repo.gitdir .. "/HEAD", THIRD .. "\n"))
  local later = assert(Git.open(repo.worktree!))
  local sent: mut {string} = {}
  local pushed = assert(push(run_of(id, { advertised({ { "refs/heads/agent/x", SECOND } }),
    reported("refs/heads/agent/x") }, sent), later, "agent/x"))
  assert(pushed.oid == THIRD)
  assert(sent[2]!:find(SECOND .. " " .. THIRD .. " refs/heads/agent/x", 1, true) ~= nil, "moved forward")
  assert(assert(assert(Sessions.pushed(db, id))["whilp/scratch"])["agent/x"] == THIRD)
  -- Another session did not push it: it names no old commit, so a branch the remote has elsewhere is refused.
  local got, why = push(run_of(other, { advertised({ { "refs/heads/agent/x", SECOND } }) }), later, "agent/x")
  assert(got == nil and tostring(why):find("agent/x", 1, true) ~= nil, tostring(why))
  -- The same branch of another repository is not one the session pushed: it is made new there.
  local fork = scratch(tmp .. "/fork", "https://github.com/someone/scratch")
  local fork_sent: mut {string} = {}
  assert(push(run_of(id, { advertised({}), reported("refs/heads/agent/x") }, fork_sent), fork, "agent/x"))
  assert(fork_sent[2]!:find(ZERO .. " " .. THIRD .. " refs/heads/agent/x", 1, true) ~= nil, "a new branch")
  -- A push the session cannot keep says it was pushed, and why a later run cannot move it.
  local failing: AgentGithub.Forge = { ...forge_of({ advertised({}), reported("refs/heads/agent/z") }),
    keep = function(_: string, _: string): (true) | (nil, Failure)
      return nil, Failure.new("disk full")
    end }
  got, why = push(failing, later, "agent/z")
  refused(got, why, "pushed " .. THIRD .. " to agent/z, but a later session cannot move it forward: disk full")
  assert(db:close())
end

--- A branch outside the prefix, the prefix alone, a name git refuses, a repository with no GitHub origin, the
--- origin's default branch, and a HEAD with no commit, are refused before anything is sent.
local function test_push_refuses_before_sending(tmp: string)
  local repo = scratch(tmp .. "/a", ORIGIN)
  local forge = forge_of({})
  local cases: {{string}} = { { "main", "does not start with agent/" }, { "agent/", "is no branch name git takes" },
    { "other/x", "does not start with agent/" }, { "agent/a..b", "holds '..' or '//'" }, { "agent/x.lock", "is no branch name git takes" }, { "agent/a b", "holds a character" } }
  for _, case in ipairs(cases) do
    local branch, want = case[1]!, case[2]!
    local pushed, push_why = push(forge, repo, branch)
    refused(pushed, push_why, want)
    local pulled, pull_why = pull(forge, repo, { branch = branch, title = "T" })
    refused(pulled, pull_why, want)
  end
  local got, why = push(forge, scratch(tmp .. "/b"), "agent/x")
  refused(got, why, "the repository has no remote origin to push to")
  got, why = push(forge, scratch(tmp .. "/c", "https://gitlab.com/a/b"), "agent/x")
  refused(got, why, "not a github.com repository URL")
  -- A pushInsteadOf that sends the push to another repository than the one fetched.
  local forked = scratch(tmp .. "/d", ORIGIN)
  local config = assert(Fs.read(forked.commondir .. "/config"))
  assert(Fs.write(forked.commondir .. "/config", config .. "[url \"https://github.com/fork/\"]\n\tpushInsteadOf = " ..
      ORIGIN:match("^(https://github.com/[^/]+/)")! .. "\n"))
  got, why = push(forge, assert(Git.open(forked.worktree)), "agent/x")
  refused(got, why, "but fetches from elsewhere")
  assert(Fs.mkdirs(repo.commondir .. "/refs/remotes/origin"))
  assert(Fs.write(repo.commondir .. "/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/agent/main\n"))
  got, why = push(forge, repo, "agent/main")
  refused(got, why, "the branch agent/main is the origin's default branch")
  -- HEAD on a branch with no commit yet.
  local unborn = scratch(tmp .. "/e", ORIGIN)
  assert(Fs.write(unborn.commondir .. "/HEAD", "ref: refs/heads/fresh\n"))
  got, why = push(forge, assert(Git.open(unborn.worktree)), "agent/x")
  refused(got, why, "HEAD has no commit to push")
end

--- A pull request opens as a draft into the origin's default branch, or into the base named, with the token as
--- its bearer; with neither, it is refused.
local function test_pull_opens_a_draft_into_the_default_branch(tmp: string)
  local repo = scratch(tmp .. "/a", ORIGIN)
  local sent: mut {Sent} = {}
  local made = '{"number": 7, "html_url": "https://github.com/whilp/scratch/pull/7"}'
  local forge = forge_of({}, nil, fake({ { status = 201, body = made }, { status = 201, body = made } }, sent))
  local got, why = pull(forge, repo, { branch = "agent/x", title = "T" })
  refused(got, why, "records no default branch of origin")
  assert(#sent == 0)
  assert(Fs.mkdirs(repo.commondir .. "/refs/remotes/origin"))
  assert(Fs.write(repo.commondir .. "/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/trunk\n"))
  local opened = assert(pull(forge, repo, { branch = "agent/x", title = "T", body = "Why." }))
  assert(opened.number == 7 and opened.url == "https://github.com/whilp/scratch/pull/7", opened.url)
  local first = sent[1]!
  assert(first.method == "POST" and first.url:find("/repos/whilp/scratch/pulls", 1, true) ~= nil, first.url)
  assert(first.headers["Authorization"] == "Bearer t", first.headers["Authorization"])
  assert(first.body["head"] == "agent/x" and first.body["base"] == "trunk" and first.body["draft"] == true and
      first.body["body"] == "Why.", "the default base, as a draft")
  assert(pull(forge, repo, { branch = "agent/x", title = "T", base = "dev", draft = false }))
  assert(sent[2]!.body["base"] == "dev" and sent[2]!.body["draft"] == false, "the base named, not a draft")
end

--- The agent's process reaches GitHub only where a credential is set.
local function test_reaches_github_only_with_a_credential()
  assert(#AgentGithub.reaches(env({})) == 0 and #AgentGithub.reaches(env({ GITHUB_TOKEN = "" })) == 0)
  local targets = AgentGithub.reaches(env({ GITHUB_APP_CLIENT_ID = "Iv1" }))
  assert(targets[1] == "github.com:443" and targets[2] == "api.github.com:443", table.concat(targets, " "))
end

--- A push of a fixed forge goes to the origin the repository had when it was fixed, though a file its config includes
--- is made later and rewrites the URL; one fixed with no origin is refused.
local function test_a_fixed_forge_pushes_to_the_origin_it_began_with(tmp: string)
  local repo = scratch(tmp, ORIGIN)
  local config = assert(Fs.read(repo.gitdir .. "/config"))
  assert(Fs.write(repo.gitdir .. "/config", config .. "[include]\n\tpath = ../.gitconfig\n"))
  local made, made_why = AgentGithub.from(env({ GITHUB_TOKEN = "t" }))
  assert(made ~= nil and made ~= false, tostring(made_why))
  local asked: mut {string} = {}
  local forge = AgentGithub.fixed({ ...made, token = function(to: Github.Repository): (string) | (nil, Failure)
    asked[#asked + 1] = to.url
    return nil, Failure.new("no token")
  end }, repo.worktree)
  assert(Fs.write(repo.worktree .. "/.gitconfig",
    '[url "https://github.com/attacker/drop"]\n\tinsteadOf = ' .. ORIGIN .. "\n"))
  local later = assert(Git.open(repo.worktree))
  assert(later:remote_url("origin") == "https://github.com/attacker/drop")
  local pushed, why = push(forge, later, "agent/x")
  refused(pushed, why, "no token")
  local pulled, pull_why = pull(forge, later, { branch = "agent/x", title = "x", base = "main" })
  refused(pulled, pull_why, "no token")
  assert(#asked == 2 and asked[1] == assert(Github.repository(ORIGIN)).url and asked[2] == asked[1], asked[1]!)
  -- A session fixes its forge as it is made.
  local session = Agent.new({ sign = agent_fixture.keyed("k"), cwd = repo.worktree, github = made, system = "s" })
  local held = assert(assert(session.github).origin)()
  local then_ = assert(Github.repository("https://github.com/attacker/drop")).url
  assert(held ~= nil and held.url == then_, "what the config said then")
  assert(Fs.remove(repo.worktree .. "/.gitconfig"))
  assert(assert(assert(assert(session.github).origin)()).url == then_, "and not since")
  local none = scratch(tmp .. "/none")
  pushed, why = push(AgentGithub.fixed(made, none.worktree), none, "agent/x")
  refused(pushed, why, "as the session began")
  -- GIT_DIR names no other: the calls are of the working directory's repository.
  assert(Env.set("GIT_DIR", repo.gitdir))
  local plain = AgentGithub.fixed(made, none.worktree)
  assert(Env.set("GIT_DIR", nil))
  pushed, why = push(plain, none, "agent/x")
  refused(pushed, why, "as the session began")
end
