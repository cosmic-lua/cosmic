--- Runs a session of `cosmic agent` in a sandbox of its own ([`AgentHold.held`]), and answers its requests for more
--- paths.

local Array = require("cosmic.array")
local Map = require("cosmic.map")
local AgentGithub = require("cosmic.agent.github")
local Ask = require("cmd.cosmic.agent_ask")
local Auto = require("cmd.cosmic.agent_auto")
local AgentGrant = require("cmd.cosmic.agent_grant")
local AgentMcp = require("cosmic.agent.mcp")
local Auth = require("cosmic.agent.auth")
local Models = require("cosmic.agent.models")
local Ip = require("cosmic.net.ip")
local Judge = require("cosmic.agent.judge")
local Keys = require("cosmic.agent.keys")
local Child = require("cosmic.child")
local Choice = require("cosmic.agent.choice")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Policy = require("cosmic.agent.policy")
local Proc = require("cosmic.proc")
local Prompt = require("cosmic.agent.prompt")
local Resume = require("cmd.cosmic.agent_resume")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local TerminalText = require("cosmic.terminal_text")
local Url = require("cosmic.url")
local HeldRun = require("cosmic.sandbox.held_run")
local bare = require("internal.build.bare")
local AgentRun = require("cmd.cosmic.agent_run")
local AgentSession = require("cmd.cosmic.agent_session")
local type Openings = AgentRun.Openings
local type Run = AgentRun.Run

--- The sandbox holding a session: either its policy, or the reason there is none and whether the session runs unheld
--- instead of being refused.
local record Holding
  policy?: Sandbox.Policy
  why: string
  unheld: boolean
end

local record AgentHold
end

--- Returns `url`'s host and port as a connect target, or nil if `url` has no host.
local function target_of(url: string): string?
  local parts, _ = Url.parse(url)
  if parts == nil or parts.host == "" then return nil end
  local port = parts.port or (if parts.scheme == "http" then 80 else 443 end)
  return Ip.authority(parts.host, port)
end

--- Environment variables set by a `connect` relay so the session can reach the network.
local RELAY_SETS <const>: {string: boolean} = {
  ALL_PROXY = true, HTTPS_PROXY = true, HTTP_PROXY = true, NODE_USE_ENV_PROXY = true, NO_PROXY = true,
  all_proxy = true, http_proxy = true, https_proxy = true, no_proxy = true,
}

--- Returns `argv` with each image, clip, and --grant resolved to its real path, plus the resolved image and clip
--- paths. The session's root then needs no symlinks to reach them. `-` is standard input, and the session reports
--- missing files when reading them, so both stay as given.
local function with_real_names(r: Run, argv: {string}, here: string, tools: Sandbox.Policy): {string}, {string}
  local words: mut {string} = {}
  local files: mut {string} = {}
  local function real(file: string): string
    if file == "-" or file == "" then return file end
    local found, _ = Fs.absolute(if file:sub(1, 1) == "/" then file else here .. "/" .. file end)
    if found == nil then return file end
    files[#files + 1] = found
    return found
  end
  local function real_of(flag: string, value: string): string
    if flag ~= "--grant" then return real(value) end
    local grant = AgentRun.grant_of(r, value, here)
    local found, _ = Fs.absolute(grant.path)
    -- Resolve only paths granted by `tools`. A link swapped since keeps its original name so the session walks and
    -- refuses it.
    for _, given in ipairs(Sandbox.paths(tools)) do
      if given.path == found then return given.path .. ":" .. grant.letters end
    end
    return grant.path .. ":" .. grant.letters
  end
  local names_file: {string: boolean} = { ["--image"] = true, ["--audio"] = true, ["--grant"] = true }
  -- The option the next word is the value of, or "".
  local valued, options = "", true
  for _, word in ipairs(argv) do
    local flag, file = word:match("^(%-%-%l+)=(.*)$")
    if valued ~= "" then
      words[#words + 1] = real_of(valued, word)
    elseif options and flag ~= nil and file ~= nil and names_file[flag] == true then
      words[#words + 1] = flag .. "=" .. real_of(flag, file)
    else
      words[#words + 1] = word
    end
    -- What follows `--` is the prompt's.
    if valued == "" and word == "--" then options = false end
    valued = if options and valued == "" and names_file[word] == true then word else "" end
  end
  return words, files
end

--- Builds the session's own policy ([`Policy.session`]) for `got` in `here`, with `tools` (made from `config`), MCP
--- `servers`, and real paths of images and clips in `media`. The session runs unheld if a server runs unsandboxed or
--- names a socket. It is refused if any part of the policy cannot be built. `resumes` says that it goes on with the newest
--- session.
local function session_policy(r: Run, got: Flags.Parsed, here: string, tools: Sandbox.Policy, config: Policy.Config,
                              servers: {AgentMcp.Server}, media: {string}, resumes: boolean): Holding
  local connect: mut {string} = {}
  -- Returns the model of the session that continues here, or nil for a fresh one. The session meets an error here again.
  local function kept_model(): string?
    local id: (string | false)? = got.values["--session"]
    if id == nil and not (resumes or got.set["--continue"] == true or got.set["--fork"] == true) then
      return nil
    end
    local db, _ = AgentRun.store(r)
    if db == nil then return nil end
    local _ <close> = Defer.new(function() local _, _ = db:close() end)
    if id == nil then id = Sessions.latest(db, here) end
    if not (id is string) then return nil end
    local model, _ = Sessions.model(db, id)
    return if model is string and model ~= "" then model else nil end
  end
  -- Anthropic's is always open. Another provider's is open when it is asked for or its key is set.
  local wanted = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER") or
    Choice.provider(got.values["--model"] or kept_model() or r.io.env(AgentRun.CHOSEN) or "")
  local program = Models.PROGRAMS[wanted or ""]
  if program ~= nil then
    return { why = program .. " answers, which needs its own files and sign-in", unheld = true }
  end
  local signed = " " .. table.concat(AgentSession.signed_in(r), " ") .. " "
  for _, name in ipairs(Keys.PROVIDERS) do
    if name ~= "anthropic" and name ~= wanted and signed:find(" " .. name .. " ", 1, true) == nil then
      continue
    end
    local reached = target_of(Choice.base_url(name, r.io.env)!)
    if reached ~= nil then connect[#connect + 1] = reached end
  end
  for _, target in ipairs(AgentGithub.reaches(r.io.env)) do
    connect[#connect + 1] = target
  end
  local held_servers: mut {Sandbox.Policy} = {}
  for _, server in ipairs(servers) do
    local url, server_policy = server.url, server.policy
    if url ~= nil then
      local reached = target_of(url)
      if reached ~= nil then connect[#connect + 1] = reached end
    elseif server.socket ~= nil then
      -- A session that nests other sandboxes cannot be given one socket of a directory.
      return { why = "the MCP server " .. server.name .. " uses a socket, which a held session cannot be granted alone", unheld = true }
    elseif server_policy ~= nil then
      held_servers[#held_servers + 1] = server_policy
    else
      return { why = "the MCP server " .. server.name .. " runs unsandboxed, with the agent's rights", unheld = true }
    end
  end
  local keeps: mut {string} = {}
  local data, data_why = Fs.data_dir("cosmic", { environment = r.environment })
  if data == nil then
    return { why = "no data directory: " .. tostring(data_why), unheld = false }
  end
  local cache, cache_why = Fs.cache_dir("agent", { environment = r.environment })
  if cache == nil then
    return { why = "no cache directory: " .. tostring(cache_why), unheld = false }
  end
  for _, dir in ipairs({ data .. "/agent", cache }) do
    local made, made_why = Fs.mkdirs(dir, 0x1c0)
    if not made then return { why = dir .. ": " .. tostring(made_why), unheld = false } end
    keeps[#keeps + 1] = dir
  end
  -- Bind each file by its real path, not through a symlink a command may have left. Bind the identity token by its
  -- directory so a token renamed over the old one (including a projected symlink into a swapped directory) is read
  -- fresh on each exchange.
  local named: mut {string} = { got.values["--mcp"] or AgentRun.mcp_config(r), r.io.env("SSL_CERT_FILE") or "",
    r.io.env("GITHUB_APP_KEY_FILE") or "", got.values["--run-text"] or "" }
  local token = r.io.env("ANTHROPIC_IDENTITY_TOKEN_FILE") or ""
  if token ~= "" then
    named[#named + 1] = Fs.dirname(if token:sub(1, 1) == "/" then token else here .. "/" .. token end)
  end
  local reads: mut {string} = {}
  for _, file in ipairs(named) do
    if file ~= "" then
      local real, _ = Policy.reach(here, config, file)
      if real ~= nil then reads[#reads + 1] = real end
    end
  end
  -- Skip media files already under a path granted to the tools. Adding a separate read grant would make them
  -- read-only to the tools.
  for _, file in ipairs(media) do
    local granted = false
    for _, grant in ipairs(Sandbox.paths(tools)) do
      local at, _ = Fs.absolute(grant.path)
      if at ~= nil and Fs.within(file, at) then granted = true end
    end
    if not granted then reads[#reads + 1] = file end
  end
  -- Grant each instructions file by the path where it is found. The root keeps both the symlink and its target.
  for _, context in ipairs(Prompt.contexts(here, r.complain)) do
    reads[#reads + 1] = context.path
  end
  -- The secrets go by a descriptor (Auth.hand), not by the environment.
  local kept: mut {string: boolean} = { COSMIC_AGENT_HELD = true, [AgentRun.GOES_ON] = true, [Resume.LABEL] = true, [Resume.TELLS] = true }
  for _, name in ipairs(Auth.SECRETS) do
    kept[name] = true
  end
  local env: mut {string} = {}
  for name, _ in pairs(Env.all()) do
    if RELAY_SETS[name] ~= true and kept[name] ~= true then env[#env + 1] = name end
  end
  table.sort(env)
  local set_env: mut {string: string} = { [Auth.KEYS_VARIABLE] = tostring(Auth.KEYS_FD), [AgentRun.KEPT] = r.io.env(AgentRun.KEPT) or "",
    [AgentRun.CHOSEN] = r.io.env(AgentRun.CHOSEN) or "", [AgentRun.GOES_ON] = AgentRun.goes_on(r) }
  if Resume.wanted(r.io.env, r.chats and r.from == nil) then set_env[Resume.TELLS] = "1" end
  -- The session makes the tools' policy again, and the person's git config is not there.
  if config.person ~= nil then
    for name, value in pairs(Policy.commits_as(config.person)) do
      set_env[name] = value
    end
  end
  local held_to, why = Policy.session(tools, { keeps = keeps, reads = reads, connect = connect, env = env,
    set_env = set_env, servers = held_servers })
  return { policy = held_to, why = tostring(why), unheld = false }
end

--- Returns the conversation of session `id` (held by this process) and what its judge uses. Returns `last` unchanged
--- while the session has no new messages.
local function talk_of(r: Run, got: Flags.Parsed, id?: string, last?: Auto.Talk): (Auto.Talk) | (nil, Failure)
  if id == nil then return nil, Failure.new("the session has not reported its id") end
  local db, why = AgentRun.store(r)
  if db == nil then return nil, why end
  local _db <close> = Defer.new(function() local _, _ = db:close() end)
  if last ~= nil and Sessions.count(db, id) == #last.messages then return last end
  local loaded, load_why = Sessions.load(db, id)
  if loaded == nil then return nil, load_why end
  local on, stop = AgentSession.backend(r, AgentSession.with_model(r, got, loaded.model), loaded.model)
  if on == nil then return nil, Failure.new(stop.why) end
  return { messages = loaded.messages, judge = AgentSession.judge_on(r, on), keep = function(request: Sessions.Request)
    local own, _ = AgentRun.store(r)
    if own == nil then return end
    local _, _ = Sessions.request(own, id, { ...request, build = AgentRun.build() })
    local _, _ = own:close()
  end }
end

--- Limits per run: how many paths a run can open (each restarting the session), and how many refusals stop further
--- requests until the user writes.
local MOST_GRANTED <const> = 16
local MOST_REFUSED <const> = 3

--- Returns the command line to restart a session with the grants in `openings`. Skips any path that is gone and
--- reports it to `tell`.
function AgentHold.opened_line(openings: Openings, tell: function(line: string)): {string}
  local first = openings.first
  local out: mut {string} = { first[1] or "agent", first[2] or "ask" }
  local kept: mut {string} = {}
  for _, grant in ipairs(openings.opened) do
    local path = grant:match("^(.*):[rwxc]+$") or grant
    local real, _ = Fs.absolute(path)
    -- A link in its place would be refused, and the session with it.
    if real == path then
      out[#out + 1] = "--grant=" .. grant
      kept[#kept + 1] = grant
    else
      tell("cosmic: agent: continuing without " .. grant .. ", which is gone")
    end
  end
  for at = 3, #first do
    out[#out + 1] = first[at]
  end
  openings.opened = kept
  return out
end

--- Returns the permission letters that `config`'s grants already allow at `path`, or nil if none match.
local function covered(config: Policy.Config, path: string): string?
  local nearest, held = "", ""
  for _, each in ipairs(config.grants) do
    local real, _ = Fs.absolute(each.path)
    if real ~= nil and Fs.within(path, real) then
      if #real > #nearest then nearest, held = real, "" end
      if real == nearest then held = held .. each.letters end
    end
  end
  return if nearest == "" then nil else held end
end

--- Returns `got` with `more` grants added.
local function with_grants(got: Flags.Parsed, more: {string}): Flags.Parsed
  local grants: mut {string} = {}
  for _, list in ipairs({ got.all["--grant"] or {}, more }) do
    for _, each in ipairs(list) do
      grants[#grants + 1] = each
    end
  end
  local all = Map.copy(got.all)
  all["--grant"] = grants
  return { ...got, all = all }
end

--- Decides `request` for a session held in `here`, using the judge if present and otherwise asking the user. Returns
--- nil if opened or a reason if refused, plus whether the path was already open. Appends new grants to `granted`.
local function granting(r: Run, got: Flags.Parsed, here: string, request: Auto.Request, granted: mut {string},
                        openings: Openings, judged?: Auto.Judged): string?, boolean
  local asker = openings.asker
  if request.question ~= "" then
    if asker == nil then return "nobody is there to ask", false end
    return if asker:once(request.question, "Allow it this once?", request.why) == true then nil else "the user did not allow it" end, false
  end
  local now, now_why = AgentRun.config_of(r, got, here)
  if now == nil then return now_why, false end
  -- Include grants approved during this session that have not taken effect yet.
  local soon, soon_why = AgentRun.config_of(r, with_grants(got, granted), here)
  if soon == nil then return soon_why, false end
  local real, _ = Fs.absolute(request.path)
  local open = if real ~= nil then covered(soon, real) else nil end
  local function gives(held?: string): boolean
    return held ~= nil and request.letters ~= "" and request.letters:find("[^" .. held .. "]") == nil
  end
  if gives(open) then return nil, real ~= nil and gives(covered(now, real)) end
  -- A deeper grant overrides an outer one, so include the outer grant's letters too.
  local wanted, why = AgentGrant.wanted(request.path, request.letters .. (open or ""), here, r.io.env("HOME"))
  if wanted == nil then return tostring(why), false end
  local grant = wanted.path .. ":" .. wanted.letters
  local refused_before = openings.refused[grant]
  if refused_before ~= nil then
    return refused_before .. " Do not ask again before the user writes", false
  end
  if openings.refusals >= MOST_REFUSED then
    return "too many requests were refused; do not ask for any path until the user writes", false
  end
  if #openings.opened + #granted >= MOST_GRANTED then
    return "this run opened " .. tostring(MOST_GRANTED) .. " paths, and opens no more", false
  end
  -- Refuse grants that would fail on restart before asking anyone.
  local more = Array.copy(granted)
  more[#more + 1] = grant
  local config, config_why = AgentRun.config_of(r, with_grants(got, more), here)
  if config == nil then return config_why, false end
  local held_to, held_why = AgentRun.tools_policy(here, config)
  if held_to == nil then return tostring(held_why), false end
  local function yes(): string?, boolean
    granted[#granted + 1] = grant
    return nil, false
  end
  local function no(said: string): string?, boolean
    openings.refused[grant] = said
    openings.refusals = openings.refusals + 1
    return said, false
  end
  local function person(left?: string): string?, boolean
    if asker == nil then
      return no("nobody is there to ask: tell the user, who can start the session with --grant " .. grant .. "." ..
          (if judged ~= nil and left == AgentGrant.WRITTEN then ' Auto mode may open it to read ("r"), not to write.' else "" end))
    end
    local said = asker:once("the agent wants to " .. wanted.does,
      "Open it until this chat ends? What the agent left running then ends.", left)
    if said == nil then return "stopped", false end
    if said then return yes() end
    return no("the user did not allow it.")
  end
  if open ~= nil then return person("so far it is open for less") end
  if judged == nil or wanted.left ~= nil then return person(wanted.left) end
  local found = judged:judge("have the sandbox of the agent, which works in " .. Json.quote(TerminalText.escape(here, { strict_utf8 = true })) ..
      ", opened to " .. wanted.does)
  if found == nil then return "stopped", false end
  if found.answer == "ask" then return person("auto mode is not sure: " .. found.why) end
  if found.answer == "no" then return no("auto mode refused: " .. found.why) end
  return yes()
end

--- Re-runs `argv` (a session's command line) in a child held to the session's own policy. Returns its exit code, or
--- nil if the session runs here (already held, or on macOS, which cannot nest sandboxes). Relays standard streams
--- when a nesting child cannot hold them (a terminal or a write-only file), and forwards SIGHUP, SIGINT and SIGTERM
--- ([`cosmic.sandbox.held_run`]). If the session cannot be held, it runs unheld for --sandbox off or an MCP server
--- that runs unsandboxed or uses a socket (reporting why for the server). Otherwise it is refused, including when the
--- tools' policy or MCP config fails to load, since an unheld run would re-read it and continue if that succeeded.
function AgentHold.held(r: Run, got: Flags.Parsed, argv: {string}): integer?
  local from = r.from
  if r.io.env("COSMIC_AGENT_HELD") == "1" or Sandbox.on_macos() then return nil end
  local here = AgentRun.cwd(r)
  local name = argv[2] or "agent"
  local config, config_why = AgentRun.config_of(r, got, here)
  if config == nil then
    r.complain(name .. ": " .. config_why)
    return bare.refused
  end
  local tools, tools_why = AgentRun.tools_policy(here, config)
  if tools == nil then
    r.complain(name .. ": " .. tostring(tools_why))
    return bare.refused
  end
  if tools == false then return nil end
  local servers, servers_why = AgentRun.mcp_servers(r, got)
  if servers == nil then
    r.complain(name .. ": " .. servers_why)
    return bare.undone
  end
  local words, media = with_real_names(r, argv, here, tools)
  local holding = session_policy(r, got, here, tools, config, servers, media, name == "resume")
  local held_to = holding.policy
  if held_to == nil then
    if holding.unheld then
      r.complain("the session runs unheld: " .. holding.why)
      return nil
    end
    r.complain("the session's sandbox: " .. holding.why)
    return bare.undone
  end
  local program, missing = Proc.executable()
  if program == nil then
    r.complain("the session's sandbox: this program: " .. tostring(missing))
    return bare.undone
  end
  -- A kept key is in no environment (cmd/cosmic/agent.tl's `with_kept`).
  local handed, hand_why = Auth.hand(r.io.env)
  if handed == nil then
    r.complain("the session's sandbox: " .. tostring(hand_why))
    return bare.undone
  end
  local fds = Map.copy(handed.fds)
  local telling: Resume.Pipe? = nil
  if Resume.wanted(r.io.env, r.chats and r.from == nil) then
    local made, made_why = Resume.pipe()
    if made == nil then
      handed.release()
      r.complain("the session's sandbox: " .. tostring(made_why))
      return bare.undone
    end
    telling = made
    for number, fd in pairs(made.fds) do
      fds[number] = fd
    end
  end
  --- Waits for the id of a session that is about to start, in a task.
  local function watched(): Poll.Task?
    return if telling ~= nil then telling.watch(function(id: string) Resume.keep(got, r.io.env, here, id, r.complain) end) else nil end
  end
  local start: Child.Options = { policy = held_to, cwd = here, fds = fds, timeout_ns = Child.FOREVER }
  local ended: Child.Result? = nil
  local trouble: Failure? = nil
  local command = { program, table.unpack(words) }
  if AgentRun.answers(r, got) then
    -- Prompt here rather than in the session, which is held and cannot reach hosts on its own.
    local openings: Openings = if from ~= nil then from.openings else
      { asker = if AgentRun.asks(r, got) then Ask.new() else nil end, judged = nil, first = argv, opened = {}, refused = {}, refusals = 0, said = 0 } end
    local asker = openings.asker
    local pipes, pipes_why = Auto.pipes(if from ~= nil then from.auto else AgentRun.judges(got) end)
    if pipes == nil then
      handed.release()
      if telling ~= nil then telling.release() end
      r.complain("the session's sandbox: " .. tostring(pipes_why))
      return bare.undone
    end
    local last: Auto.Talk? = nil
    local function talk_now(): (Auto.Talk) | (nil, Failure)
      local talk, why = talk_of(r, got, pipes.said().id, last)
      last = talk
      if talk == nil then return nil, why end
      return talk
    end
    local judged = openings.judged or Auto.new(talk_now, pipes.note, asker)
    judged:moves(talk_now, pipes.note)
    openings.judged = judged
    for number, fd in pairs(pipes.fds) do
      fds[number] = fd
    end
    local granted: mut {string} = {}
    Poll.run(function()
      -- Each request waits in its own task so one the session cancels withdraws its question.
      local waits: mut {integer: Poll.Task} = {}
      -- Decide path requests one at a time.
      local one = Poll.lock("requests for paths wait in tasks")
      local function serve_request(request: Auto.Request)
        local path = request.question == ""
        if path and not one:acquire() then return end
        local _ <close> = Defer.new(function()
          if path then one:release() end
        end)
        local talk, _ = talk_now()
        local wrote = if talk ~= nil then Judge.said(talk.messages) else openings.said end
        if wrote ~= openings.said then
          openings.said, openings.refused, openings.refusals = wrote, {}, 0
        end
        local refused, already = granting(r, got, here, request, granted, openings, if pipes.said().auto then judged else nil end)
        pipes.answer(request.n, refused, already)
      end
      local requests = if AgentRun.opens(r, got) then Poll.spawn(function()
        while pipes.wait() do
          local said = pipes.said()
          while #said.requests > 0 do
            local request = table.remove(said.requests, 1)!
            waits[request.n] = Poll.spawn(function() serve_request(request) end)
          end
          while #said.cancelled > 0 do
            local task = waits[table.remove(said.cancelled, 1)!]
            if task ~= nil then task:cancel() end
          end
        end
      end) else nil end
      local watch = watched()
      ended, trouble = HeldRun.run(command, { ...start,
        ask_connect = function(host: string, port: integer): Child.Approval?
          if pipes.said().auto then return judged:decide(host, port) end
          return if asker ~= nil then asker:decide(host, port) else nil end
        end },
        if asker == nil then nil else { open = function(): string? return asker:open() end,
          answer = function(line: string): boolean return asker:answer(line) end } end)
      if watch ~= nil then
        watch:cancel()
        local _, _ = watch:join()
      end
      if requests ~= nil then
        requests:cancel()
        local _, _ = requests:join()
        for _, task in pairs(waits) do
          task:cancel()
        end
      end
    end)
    local said = pipes.said()
    if from ~= nil then from.started = said.id ~= nil end
    pipes.release()
    local id = said.id
    local done = ended
    if done ~= nil and done.code == AgentRun.AGAIN and #granted > 0 and id ~= nil then
      handed.release()
      if telling ~= nil then telling.release() end
      for _, grant in ipairs(granted) do
        openings.opened[#openings.opened + 1] = grant
      end
      r.again = { argv = AgentHold.opened_line(openings, r.io.err), granted = granted, id = id, auto = said.auto, openings = openings, started = false }
      return bare.ok
    end
  elseif telling ~= nil then
    Poll.run(function()
      local watch = watched()
      ended, trouble = HeldRun.run(command, start)
      if watch ~= nil then
        watch:cancel()
        local _, _ = watch:join()
      end
    end)
  else
    ended, trouble = HeldRun.run(command, start)
  end
  handed.release()
  if telling ~= nil then telling.release() end
  local result = ended
  if result == nil then
    local said = tostring(trouble)
    -- A wait failure means the session started, so it is not a sandbox refusal.
    if said:find("held run: wait", 1, true) == 1 then
      r.complain("the session: " .. said)
      return bare.undone
    end
    r.complain("the session's sandbox: " .. said)
    return bare.undone
  end
  local code = result.code or (128 + (result.signal or 0))
  -- The session wrote to a pipe and exits cleanly or on SIGPIPE. Only this process knows output was lost.
  if result.lost_output ~= nil then
    r.complain(result.lost_output)
    if code == 0 or result.signal == sys.SIGPIPE then return bare.undone end
  end
  return code
end

return AgentHold
