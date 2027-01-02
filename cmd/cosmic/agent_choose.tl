--- `cosmic agent model`: shows, sets or clears the model that a session starts with.

local Http = require("cosmic.http")
local Model = require("cmd.cosmic.agent_model")
local Models = require("cosmic.agent.models")
local OpenRouter = require("cosmic.agent.openrouter")
local Verb = require("cmd.cosmic.help.agent")
local Choice = require("cosmic.agent.choice")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Json = require("cosmic.json")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local AgentRun = require("cmd.cosmic.agent_run")
local AgentSession = require("cmd.cosmic.agent_session")
local type Run = AgentRun.Run
local type Stop = AgentSession.Stop

local record AgentChoose
end

--- Returns OpenRouter's models ([`OpenRouter.models`]), or nil and a reason if they cannot be read.
local function openrouter_models(r: Run): {string}?, string
  local why = "the list could not be read"
  local names = OpenRouter.models(function(path: string): string?
    -- No key is sent: the list is the same for everyone.
    local url = OpenRouter.base_url(r.io.env) .. path
    local how: Http.OpenOptions = { method = "GET", timeout_ns = Clock.seconds(30), connect_timeout_ns = Clock.seconds(10) }
    local send = r.io.send
    local status: integer? = nil
    local body: Stream.Reader? = nil
    local refused: Failure? = nil
    if send ~= nil then
      local reply, send_why = send(url, how)
      if reply ~= nil then status, body = reply.status, reply.body else refused = send_why end
    else
      local reply, open_why = Http.open(url, how)
      if reply ~= nil then status, body = reply.status, reply else refused = open_why end
    end
    if status == nil or body == nil then
      why = tostring(refused)
      return nil
    end
    local text, read_why = Stream.read_all(body)
    local _, _ = body:close()
    if status ~= 200 then
      why = "HTTP " .. tostring(status)
      return nil
    end
    if text == nil then why = tostring(read_why) end
    return text
  end)
  if names == nil then return nil, why end
  return names, ""
end

--- `cosmic agent model [name]`: sets the model for new sessions ([`Choice`]), clears it, or lists available models
--- when no name is given.
function AgentChoose.model(r: Run, got: Flags.Parsed): integer
  local path = Choice.path(r.io.env)
  if path == nil then
    r.complain("model: HOME is not set")
    return bare.undone
  end
  local name = got.words[1]
  local clear, json = got.set["--clear"] == true, got.set["--json"] == true
  if #got.words > 1 or (clear and (name ~= nil or json)) or (name ~= nil and json) then
    r.complain("model: takes one name, or --clear, or --json; " .. Flags.usage(Verb, "cosmic agent", { "model" }))
    return bare.refused
  end
  if clear then
    local gone, why = Choice.keep(path)
    if gone == nil then
      r.complain("model: " .. tostring(why))
      return bare.undone
    end
    return bare.written(r.complain, r.io.out("Cleared: a new session uses the first provider whose key is set.\n"))
  end
  local signed = AgentSession.signed_in(r)
  if #signed == 0 and Models.PROGRAMS[Choice.provider(name or r.io.env(AgentRun.CHOSEN) or "") or ""] == nil then
    r.complain("model: no provider key is set; run cosmic keys add NAME to add one")
    return bare.undone
  end
  local on, stop: Choice.Backend?, Stop? = nil, nil
  if name ~= nil then
    on, stop = AgentSession.backend(r, AgentSession.naming_model(r, got, name))
  end
  local unread = ""
  local rows: {Models.Model} = {}
  -- OpenRouter is the only provider whose model names are not known locally.
  if on == nil or on.provider.name == "openrouter" then
    rows = Model.rows(signed, function(): {string}?
      local names, why = openrouter_models(r)
      if names == nil then
        unread = why
        r.complain("model: OpenRouter models: " .. why)
      end
      return names
    end)
  end
  if name == nil then
    on = AgentSession.backend(r, got)
    local now = if on ~= nil then on.model else "" end
    local lines: mut {string} = {}
    local all: mut {Models.Model} = {}
    if on ~= nil and not Model.names(rows, now, on.provider.name) then
      -- A model chosen by its full name, or one not in the list.
      all[1] = { name = now, model = now, provider = on.provider.name }
    end
    for _, row in ipairs(rows) do
      all[#all + 1] = row
    end
    for _, row in ipairs(all) do
      local fresh = on ~= nil and row.model == now and row.provider == on.provider.name
      lines[#lines + 1] = if json then assert(Json.encode({ name = row.name, model = row.model, provider = row.provider, fresh = fresh })) .. "\n"
        else (if fresh then "* " else "  " end) .. row.name .. (if row.model ~= row.name then "  " .. row.model else "" end) ..
          "  " .. row.provider .. "\n" end
    end
    return bare.written(r.complain, r.io.out(table.concat(lines)))
  end
  if on == nil or (on.provider.name == "openrouter" and unread == "" and not Model.has(rows, name)) then
    local like = Model.like(rows, name)
    if like == "" and stop ~= nil then
      r.complain("model: " .. stop.why)
      return stop.code
    end
    r.complain("model: there is no model " .. bare.shown(name) ..
        (if like ~= "" then "; do you mean " .. like .. "?" else " that supports tools; cosmic agent model lists them" end))
    return bare.refused
  end
  local kept, why = Choice.keep(path, name)
  if kept == nil then
    r.complain("model: " .. tostring(why))
    return bare.undone
  end
  return bare.written(r.complain, r.io.out("New sessions use " .. on.model .. ", by " .. on.provider.name .. ". Existing sessions keep " ..
      "their own model until --model or /model sets another." .. (if Choice.fits(name, r.io.env) then "" else
        " COSMIC_AGENT_PROVIDER sets another provider. While that variable is set, sessions use its model." end) .. "\n"))
end

return AgentChoose
