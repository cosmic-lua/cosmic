--- cosmic.agent.github against canned replies: a push's from `script`, the API's from a fake `request`. No git
--- program runs and no network is reached.

local AgentGithub = require("cosmic.agent.github")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } } }

--- HEAD and HEAD~1 of testdata/git/scratch.
local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local SECOND <const> = "b3209d672ef8550a275cec65a026cb24b8df9ca0"
local ORIGIN <const> = "https://github.com/whilp/scratch"

--- An App key, made once: RSA, as GitHub makes them.
local KEY <const> = Key.generate("rsa")

--- A request GitHub's API was sent.
local record Sent
  --- Its method.
  method: string
  --- Its URL.
  url: string
  --- Its headers.
  headers: {string:string}
  --- Its JSON body, `{}` for none.
  body: {string: Json.Value}
end

--- A reply of the fake API.
local record Reply
  --- Its status.
  status: integer
  --- Its JSON body.
  body: string
end

--- Options whose `request` answers each request with the next of `replies` and appends what it was sent to `sent`.
local function fake(replies: {Reply}, sent: mut {Sent}): Github.Options
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Body) | (nil, Failure)
    local reply = replies[#sent + 1]
    local body: {string: Json.Value} = {}
    if how.body ~= nil then body = assert(Json.decode_object(how.body!)) end
    sent[#sent + 1] = { method = method, url = url, headers = how.headers or {}, body = body }
    if reply == nil then return nil, Failure.new("no reply for " .. url) end
    return { status = reply.status, body = reply.body, headers = {} }
  end
  return { timeout_ns = Clock.seconds(30), request = request }
end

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
      ["a b/"] = "holds a character", ["-x/"] = "has a part that starts with", ["a..b/"] = "holds '..'" }) do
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
  local pushed = assert(AgentGithub.push(forge, repo, "agent/x"))
  assert(pushed.branch == "agent/x" and pushed.oid == THIRD, pushed.oid)
  assert(sent[1]!:find("^GET /whilp/scratch.git/info/refs%?service=git%-receive%-pack ") ~= nil, sent[1]!)
  assert(sent[2]!:find("Authorization: Basic " .. Codec.base64("x-access-token:t") .. "\r\n", 1, true) ~= nil,
    sent[2]!)
  assert(sent[2]!:find(ZERO .. " " .. THIRD .. " refs/heads/agent/x", 1, true) ~= nil, "a new branch")
  -- The same branch again names what this session pushed as old: a remote that has it there already is done.
  assert(AgentGithub.push(scripted(forge, { advertised({ { "refs/heads/agent/x", THIRD } }) }), repo, "agent/x"))
  -- HEAD moved back is no fast-forward of what was pushed: refused before the remote is reached.
  assert(Fs.write(repo.gitdir .. "/HEAD", SECOND .. "\n"))
  local moved = assert(Git.open(repo.worktree!))
  local got, why = AgentGithub.push(scripted(forge, {}), moved, "agent/x")
  refused(got, why, "HEAD does not descend from " .. THIRD .. ", which this session pushed to agent/x")
  -- A branch that exists on the remote, which this session did not push, is the remote's to refuse.
  got, why = AgentGithub.push(scripted(forge, { advertised({ { "refs/heads/agent/y", THIRD } }) }), moved, "agent/y")
  assert(got == nil and tostring(why):find("agent/y", 1, true) ~= nil, tostring(why))
end

--- A branch outside the prefix, the prefix alone, a name git refuses, a repository with no GitHub origin, and the
--- origin's default branch, are refused before anything is sent.
local function test_push_refuses_before_sending(tmp: string)
  local repo = scratch(tmp .. "/a", ORIGIN)
  local forge = forge_of({})
  local cases: {{string}} = { { "main", "does not start with agent/" }, { "agent/", "ends a part with" },
    { "other/x", "does not start with agent/" }, { "agent/a..b", "holds '..' or '//'" }, { "agent/x.lock", "ends a part with" }, { "agent/a b", "holds a character" } }
  for _, case in ipairs(cases) do
    local branch, want = case[1]!, case[2]!
    local pushed, push_why = AgentGithub.push(forge, repo, branch)
    refused(pushed, push_why, want)
    local pull, pull_why = AgentGithub.pull(forge, repo, { branch = branch, title = "T" })
    refused(pull, pull_why, want)
  end
  local got, why = AgentGithub.push(forge, scratch(tmp .. "/b"), "agent/x")
  refused(got, why, "the repository has no remote origin to push to")
  got, why = AgentGithub.push(forge, scratch(tmp .. "/c", "https://gitlab.com/a/b"), "agent/x")
  refused(got, why, "not a github.com repository URL")
  assert(Fs.mkdirs(repo.commondir .. "/refs/remotes/origin"))
  assert(Fs.write(repo.commondir .. "/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/agent/main\n"))
  got, why = AgentGithub.push(forge, repo, "agent/main")
  refused(got, why, "the branch agent/main is the origin's default branch")
end

--- A pull request opens as a draft into the origin's default branch, or into the base named, with the token as
--- its bearer; with neither, it is refused.
local function test_pull_opens_a_draft_into_the_default_branch(tmp: string)
  local repo = scratch(tmp .. "/a", ORIGIN)
  local sent: mut {Sent} = {}
  local made = '{"number": 7, "html_url": "https://github.com/whilp/scratch/pull/7"}'
  local forge = forge_of({}, nil, fake({ { status = 201, body = made }, { status = 201, body = made } }, sent))
  local got, why = AgentGithub.pull(forge, repo, { branch = "agent/x", title = "T" })
  refused(got, why, "records no default branch of origin")
  assert(#sent == 0)
  assert(Fs.mkdirs(repo.commondir .. "/refs/remotes/origin"))
  assert(Fs.write(repo.commondir .. "/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/trunk\n"))
  local pull = assert(AgentGithub.pull(forge, repo, { branch = "agent/x", title = "T", body = "Why." }))
  assert(pull.number == 7 and pull.url == "https://github.com/whilp/scratch/pull/7", pull.url)
  local first = sent[1]!
  assert(first.method == "POST" and first.url:find("/repos/whilp/scratch/pulls", 1, true) ~= nil, first.url)
  assert(first.headers["Authorization"] == "Bearer t", first.headers["Authorization"])
  assert(first.body["head"] == "agent/x" and first.body["base"] == "trunk" and first.body["draft"] == true and
      first.body["body"] == "Why.", "the default base, as a draft")
  assert(AgentGithub.pull(forge, repo, { branch = "agent/x", title = "T", base = "dev", draft = false }))
  assert(sent[2]!.body["base"] == "dev" and sent[2]!.body["draft"] == false, "the base named, not a draft")
end

--- The agent's process reaches GitHub only where a credential is set.
local function test_reaches_github_only_with_a_credential()
  assert(#AgentGithub.reaches(env({})) == 0 and #AgentGithub.reaches(env({ GITHUB_TOKEN = "" })) == 0)
  local targets = AgentGithub.reaches(env({ GITHUB_APP_CLIENT_ID = "Iv1" }))
  assert(targets[1] == "github.com:443" and targets[2] == "api.github.com:443", table.concat(targets, " "))
end
