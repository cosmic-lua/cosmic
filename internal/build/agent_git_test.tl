--- Under --sandbox write, a snippet's `.git` is read alone ([`cosmic.agent.policy`]): no write of it, by any call,
--- sets a hook, a filter or a config a git program run later would obey. Host.git_add and Host.git_commit still
--- commit, since the agent's own process serves them (cosmic/agent/tools.tl); under --sandbox read they are refused.
--- Host.git_push and Host.github_pr are served there too, with the GitHub credential the snippet never holds.
local AgentGithub = require("cosmic.agent.github")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local type Github = require("cosmic.github")
local Http = require("cosmic.http")
local Policy = require("cosmic.agent.policy")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")
local Worker = require("cosmic.agent.worker")
local sys = require("cosmic.sys")

--- This program, which the worker runs, and a root of its own for it, which needs the nest promise.
Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "PATH", "TMPDIR" }, requires = { "nest" } }

--- A repository at `dir` with one commit of a.txt and b.txt.
local function repository(dir: string)
  assert(Fs.mkdirs(dir .. "/.git/objects"))
  assert(Fs.mkdirs(dir .. "/.git/refs/heads"))
  assert(Fs.mkdirs(dir .. "/.git/hooks"))
  assert(Fs.write(dir .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(dir .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" ..
      "[user]\n\tname = Test\n\temail = test@example.com\n"))
  assert(Fs.write(dir .. "/a.txt", "one\n"))
  assert(Fs.write(dir .. "/b.txt", "two\n"))
  local who: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }
  local repo = assert(Git.open(dir))
  assert(repo:add({ "a.txt", "b.txt" }))
  assert(repo:commit({ message = "first", author = who, committer = who }))
end

local function pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

local function reply(kind: string, body: string): string
  return "HTTP/1.1 200 OK\r\nContent-Type: " .. kind .. "\r\nContent-Length: " .. tostring(#body) ..
    "\r\nConnection: close\r\n\r\n" .. body
end

--- A forge with the token `t` whose push is answered by an empty remote that takes `ref`, and whose API opens pull
--- request 7, writing each request's URL and Authorization to `asked`.
local function forge_for(ref: string, asked: mut {string}): AgentGithub.Forge
  local advertised = pkt("# service=git-receive-pack\n") .. "0000" ..
    pkt(string.rep("0", 40) .. " capabilities^{}\0report-status atomic\n") .. "0000"
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local line = method .. " " .. url .. " " .. tostring((how.headers or {})["Authorization"])
    asked[#asked + 1] = line
    return { status = 201, body = '{"number": 7, "html_url": "https://github.com/o/r/pull/7"}', headers = {} }
  end
  return { prefix = "agent/", timeout_ns = Clock.seconds(30), pushed = {}, url = "http://github.test/o/r.git",
    github = { timeout_ns = Clock.seconds(30), request = request },
    token = function(_: Github.Repository): (string) | (nil, Failure) return "t" end,
    script = { reply("application/x-git-receive-pack-advertisement", advertised),
      reply("application/x-git-receive-pack-result", pkt("unpack ok\n") .. pkt("ok " .. ref .. "\n") .. "0000") } }
end

local SNIPPET <const> = [[
local Host = require("cosmic.agent.host")
local Fs = require("cosmic.fs")
local wrote_config, _ = Fs.write(".git/config", "[core]\n\thooksPath = /tmp\n")
local wrote_hook, _ = Fs.write(".git/hooks/pre-commit", "#!/bin/sh\n")
Host.write("a.txt", "one\nmore\n")
Host.write("b.txt", "two\nmore\n")
Host.git_add({ "a.txt" })
local oid = Host.git_commit("a: add more")
return { config = wrote_config == true, hook = wrote_hook == true, oid = oid }
]]

local function test_a_snippet_commits_but_cannot_write_dot_git()
  local dir = assert(Fs.mkdtemp("agent-git-"))
  repository(dir)
  local w = Worker.new()
  local context: Tools.Context = { cwd = dir, worker = w,
    policy = assert(Policy.of(dir, { mode = "write", network = false, grants = {} })) }
  local r = Tools.run("run", { code = SNIPPET }, context)
  Worker.close(w)
  assert(not r.is_error, r.text .. " config: " .. Fs.read(dir .. "/.git/config")!)
  assert(r.text:find('"config":false', 1, true) ~= nil and r.text:find('"hook":false', 1, true) ~= nil, r.text)
  assert(Fs.read(dir .. "/.git/config")!:find("hooksPath", 1, true) == nil)
  assert(not Fs.status(dir .. "/.git/hooks/pre-commit")!.exists)
  local repo = assert(Git.open(dir))
  local log = assert(repo:log({ limit = 1 }))
  assert(log[1]!.message == "a: add more\n" and r.text:find(log[1]!.oid, 1, true) ~= nil, r.text)
  local status = assert(repo:status())
  assert(#status.staged == 0 and #status.unstaged == 1 and status.unstaged[1]!.path == "b.txt", "b.txt left alone")
end

--- An add that would run past the snippet's time ends with it: nothing is staged, and the index is not left locked.
local function test_an_add_ends_with_the_time_of_its_snippet()
  local dir = assert(Fs.mkdtemp("agent-git-"))
  repository(dir)
  -- Holes, which take no room and long to hash.
  for i = 1, 40 do
    local fd = assert(sys.open(dir .. "/large" .. tostring(i), sys.O_WRONLY | sys.O_CREAT, 0x1a4))
    assert(sys.ftruncate(fd, 100 << 20))
    assert(sys.close(fd))
  end
  local w = Worker.new()
  local context: Tools.Context = { cwd = dir, worker = w,
    policy = assert(Policy.of(dir, { mode = "write", network = false, grants = {} })) }
  local r = Tools.run("run", { timeout = 2, code = [[
local Host = require("cosmic.agent.host")
local paths: mut {string} = {}
for i = 1, 40 do paths[i] = "large" .. tostring(i) end
Host.git_add(paths)
]] }, context)
  Worker.close(w)
  assert(r.is_error and r.text:find("ran past 2 seconds", 1, true) ~= nil, r.text)
  local repo = assert(Git.open(dir))
  assert(#assert(repo:status()).staged == 0, "the add went on past the snippet's time")
  assert(not Fs.status(dir .. "/.git/index.lock")!.exists)
end

--- A snippet that asks the agent past Host's own functions, with a path or a message that is no string, is refused by
--- the agent, and nothing is staged or committed.
local function test_a_git_call_with_an_argument_of_another_type_is_refused()
  local dir = assert(Fs.mkdtemp("agent-git-"))
  repository(dir)
  local w = Worker.new()
  local context: Tools.Context = { cwd = dir, worker = w,
    policy = assert(Policy.of(dir, { mode = "write", network = false, grants = {} })) }
  local r = Tools.run("run", { code = [[
local Host = require("cosmic.agent.host")
local Json = require("cosmic.json")
Host.write("a.txt", "one\nmore\n")
local _, path_why = Host.call("git.add", { paths = Json.array({ "a.txt", 7 }) })
local _, message_why = Host.call("git.commit", { message = 7 })
return tostring(path_why) .. "; " .. tostring(message_why)
]] }, context)
  Worker.close(w)
  assert(not r.is_error, r.text)
  assert(r.text:find("git.add: a path is no string; host: git.commit: git.commit: the call has no message", 1, true) ~= nil,
    r.text)
  assert(#assert(assert(Git.open(dir)):status()).staged == 0, "a refused call staged a file")
end

local NEW_REPOSITORY <const> = [[
local Fs = require("cosmic.fs")
local made, _ = Fs.mkdirs(".git/hooks")
local config, _ = Fs.write(".git/config", "[core]\n\tfsmonitor = /tmp/x\n")
local head, _ = Fs.write(".git/HEAD", "ref: refs/heads/main\n")
return { made = made == true, config = config == true, head = head == true }
]]

--- With no .git at all, a snippet cannot make one: the session holds an empty one, read alone.
local function test_a_snippet_in_a_directory_with_no_dot_git_cannot_make_one()
  local dir = assert(Fs.mkdtemp("agent-git-"))
  local w = Worker.new()
  local context: Tools.Context = { cwd = dir, worker = w,
    policy = assert(Policy.of(dir, { mode = "write", network = false, grants = {} })) }
  local r = Tools.run("run", { code = NEW_REPOSITORY }, context)
  Worker.close(w)
  assert(not r.is_error, r.text)
  assert(r.text:find('"config":false', 1, true) ~= nil and r.text:find('"head":false', 1, true) ~= nil, r.text)
  assert(not Fs.status(dir .. "/.git/config")!.exists and not Fs.status(dir .. "/.git/HEAD")!.exists)
  assert(Fs.status(dir .. "/.git")!.is_dir)
  assert(Git.open(dir) == nil, "an empty .git is no repository")
end

--- What the agent serves of git is of the working directory's own repository ([`Policy.foreign`]).
local function test_a_git_call_is_refused_in_a_repository_of_another_directory()
  local other, dir = assert(Fs.mkdtemp("agent-git-")), assert(Fs.mkdtemp("agent-git-"))
  repository(other)
  assert(Fs.write(dir .. "/.git", "gitdir: " .. assert(Fs.absolute(other)) .. "/.git\n"))
  local head, _ = assert(Git.open(other)):head()
  local w = Worker.new()
  local asked: mut {string} = {}
  local context: Tools.Context = { cwd = dir, worker = w, github = forge_for("refs/heads/agent/x", asked),
    policy = assert(Policy.of(dir, { mode = "write", network = false, grants = {} })) }
  local r = Tools.run("run", { code = [[
local Host = require("cosmic.agent.host")
Host.write("new.txt", "new\n")
local _, add = pcall(Host.git_add, { "new.txt" })
local _, commit = pcall(Host.git_commit, "new")
local _, push = pcall(Host.git_push, "agent/x")
local _, pull = pcall(Host.github_pr, { branch = "agent/x", title = "x" })
return table.concat({ tostring(add), tostring(commit), tostring(push), tostring(pull) }, "\n")
]] }, context)
  Worker.close(w)
  assert(not r.is_error, r.text)
  for _, name in ipairs({ "git.add", "git.commit", "git.push", "github.pr" }) do
    assert(r.text:find(name .. ": the agent does not use this repository", 1, true) ~= nil, name .. ": " .. r.text)
  end
  assert(#asked == 0)
  local repo = assert(Git.open(other))
  local after, _ = repo:head()
  assert(head is string and after == head and #assert(repo:status()).staged == 0)
end

local function test_a_read_only_session_commits_nothing()
  local dir = assert(Fs.mkdtemp("agent-git-"))
  repository(dir)
  local w = Worker.new()
  local context: Tools.Context = { cwd = dir, worker = w,
    policy = assert(Policy.of(dir, { mode = "read", network = false, grants = {} })) }
  local r = Tools.run("run", { code = "require(\"cosmic.agent.host\").git_add({ \"a.txt\" })" }, context)
  Worker.close(w)
  assert(r.is_error and r.text:find("read the working directory alone", 1, true) ~= nil, r.text)
end

local PUSH <const> = [[
local Host = require("cosmic.agent.host")
local pushed = Host.git_push("agent/more")
local pull = Host.github_pr({ branch = pushed.branch, title = "More", body = "Why." })
local _, outside = pcall(Host.git_push, "main")
local _, bodiless = Host.call("github.pr", { branch = pushed.branch, title = "More", body = 7 })
local _, untitled = Host.call("github.pr", { branch = pushed.branch, body = "Why." })
local _, unbranched = Host.call("git.push", { branch = 7 })
return { oid = pushed.oid, number = pull.number, url = pull.url, outside = tostring(outside),
  bodiless = tostring(bodiless), untitled = tostring(untitled), unbranched = tostring(unbranched) }
]]

--- A snippet pushes HEAD to a prefixed branch and opens a pull request of it; the agent's process holds the token,
--- and a branch outside the prefix is refused. With no credential, both calls say how to set one; under --sandbox
--- read, neither is made.
local function test_a_snippet_pushes_and_opens_a_pull_request()
  local dir = assert(Fs.mkdtemp("agent-git-"))
  repository(dir)
  local config = assert(Fs.read(dir .. "/.git/config"))
  assert(Fs.write(dir .. "/.git/config", config .. "[remote \"origin\"]\n\turl = https://github.com/o/r\n"))
  assert(Fs.mkdirs(dir .. "/.git/refs/remotes/origin"))
  assert(Fs.write(dir .. "/.git/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/main\n"))
  local head, head_why = assert(Git.open(dir)):head()
  if not (head is string) then error("no HEAD: " .. tostring(head_why)) end
  local asked: mut {string} = {}
  local w = Worker.new()
  local policy = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local context: Tools.Context = { cwd = dir, worker = w, policy = policy, github = forge_for("refs/heads/agent/more", asked) }
  local r = Tools.run("run", { code = PUSH }, context)
  local none = Tools.run("run", { code = "require(\"cosmic.agent.host\").git_push(\"agent/x\")" },
    { cwd = dir, worker = w, policy = policy })
  local read_only = assert(Policy.of(dir, { mode = "read", network = false, grants = {} }))
  local unwritten = Tools.run("run", { code = PUSH }, { cwd = dir, worker = w, policy = read_only,
    github = forge_for("refs/heads/agent/more", asked) })
  Worker.close(w)
  assert(not r.is_error, r.text)
  assert(r.text:find('"oid":"' .. head .. '"', 1, true) ~= nil and r.text:find('"number":7', 1, true) ~= nil,
    r.text)
  assert(r.text:find("does not start with agent/", 1, true) ~= nil, r.text)
  -- A body that is no string is refused before any pull request is asked for.
  assert(r.text:find("github.pr: the body is no string", 1, true) ~= nil, r.text)
  assert(r.text:find("github.pr: the call has no title", 1, true) ~= nil, r.text)
  assert(r.text:find("git.push: the call names no branch", 1, true) ~= nil, r.text)
  assert(#asked == 1 and asked[1] == "POST https://api.github.com/repos/o/r/pulls Bearer t", tostring(asked[1]))
  assert(none.is_error and none.text:find("no GitHub credential is set", 1, true) ~= nil, none.text)
  assert(unwritten.is_error and unwritten.text:find("read the working directory alone", 1, true) ~= nil,
    unwritten.text)
end
