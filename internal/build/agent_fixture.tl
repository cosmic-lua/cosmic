--- Shared fixtures for the [`cosmic.agent`] tests (cosmic/agent/*_test.tl): a Messages API that streams preset
--- replies and records each request, a signer, and a session in its own database. Test support.

local Agent = require("cosmic.agent")
local Auth = require("cosmic.agent.auth")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Sessions = require("cosmic.agent.sessions")
local Sandbox = require("cosmic.sandbox")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local type Streamed = require("cosmic.agent.stream")
local Tools = require("cosmic.agent.tools")

local record agent_fixture
  --- A Messages API that replies with each of `replies` in turn, keeping each request.
  record Api
    replies: {string}
    sent: mut {{string: Json.Value}}
    bodies: mut {string}
    headers: mut {{string: string}}
    --- Sends a request to the API, for use as an agent's `send`.
    send: Agent.Send
  end
  --- What the model said and the tools it called, in order.
  record Seen
    texts: mut {string}
    tools: mut {string}
    --- Records text and tool events, for use as an agent's `on`.
    on: function(event: Agent.Event)
  end
  --- A test tool for the model. It returns its `text`, or the last 10000 bytes with the full text as `raw` if `text`
  --- is longer, like a tool that truncates its output. When `wait` is true, it waits until the turn is stopped or its
  --- deadline expires.
  SAY: Tools.Tool
  --- A session kept in a database of its own, and the API it sends to.
  record Kept
    session: Agent.Session
    api: Api
    db: Sqlite.Handle
  end
end

local type Api = agent_fixture.Api
local type Seen = agent_fixture.Seen

local NONE <const>: {string: Json.Value} = {}

--- Returns a signer that signs requests with the API key `key`.
function agent_fixture.keyed(key: string): Auth.Sign
  return (assert(Auth.from(function(name: string): string?
    if name == "ANTHROPIC_API_KEY" then return key end
    return nil
  end, "https://api.test")))
end

--- Returns the text of the file at `path`, or "" if it cannot be read.
function agent_fixture.slurp(path: string): string
  local text, _ = Fs.read(path)
  return text or ""
end

--- Creates and returns a fresh temporary directory.
function agent_fixture.scratch(): string
  return (assert(Fs.mkdtemp("agent-test-")))
end

--- Returns a reader that streams `reply` as API events in 7-byte chunks, splitting events across reads.
function agent_fixture.streamed(reply: string): Stream.Reader
  local m = assert(Json.decode_object(reply))
  local events: mut {Json.Value} = {}
  local usage: mut {string: Json.Value} = {}
  local given, _ = Json.to_object(m["usage"])
  for k, v in pairs(given or {}) do
    usage[k] = v
  end
  local out = usage["output_tokens"]
  usage["output_tokens"] = nil
  local start: mut {string: Json.Value} = { type = "message", role = "assistant", content = Json.array({}),
    usage = usage }
  for _, k in ipairs({ "model", "id", "diagnostics", "reasoning_details" }) do
    local v = m[k]
    if v ~= nil then start[k] = v end
  end
  events[#events + 1] = { type = "message_start", message = start }
  local content, _ = Json.to_array(m["content"])
  for i, item in ipairs(content or {}) do
    local block = assert(Json.to_object(item))
    local index = i - 1
    local first: mut {string: Json.Value} = {}
    for k, v in pairs(block) do
      first[k] = v
    end
    local deltas: mut {Json.Value} = {}
    local kind = block["type"]
    if kind == "text" then
      first["text"] = ""
      local text = block["text"]
      if text is string then
        deltas[#deltas + 1] = { type = "text_delta", text = text:sub(1, 2) }
        deltas[#deltas + 1] = { type = "text_delta", text = text:sub(3) }
      end
    elseif kind == "tool_use" then
      first["input"] = NONE
      -- Stream a block's `raw_input` as-is, valid JSON or not (for example, a truncated tool call).
      local raw = block["raw_input"]
      first["raw_input"] = nil
      local input = block["input"]
      local json = if raw is string then raw else assert(Json.encode(if input == nil then NONE else input end)) end
      deltas[#deltas + 1] = { type = "input_json_delta", partial_json = json:sub(1, 3) }
      deltas[#deltas + 1] = { type = "input_json_delta", partial_json = json:sub(4) }
    -- A summary comes whole, with no pieces.
    elseif kind == "thinking" then
      first["thinking"], first["signature"] = "", ""
      local thought, signature = block["thinking"], block["signature"]
      assert(thought ~= nil and signature ~= nil)
      deltas[#deltas + 1] = { type = "thinking_delta", thinking = thought }
      deltas[#deltas + 1] = { type = "signature_delta", signature = signature }
    end
    events[#events + 1] = { type = "content_block_start", index = index, content_block = first }
    for _, d in ipairs(deltas) do
      events[#events + 1] = { type = "content_block_delta", index = index, delta = d }
    end
    events[#events + 1] = { type = "content_block_stop", index = index }
  end
  local delta: mut {string: Json.Value} = {}
  local stop = m["stop_reason"]
  if stop ~= nil then delta["stop_reason"] = stop end
  events[#events + 1] = { type = "message_delta", delta = delta, usage = { output_tokens = if out == nil then 0 else out end } }
  events[#events + 1] = { type = "message_stop" }
  local wire: mut {string} = {}
  for _, e in ipairs(events) do
    local name = assert(Json.to_object(e))["type"]
    wire[#wire + 1] = "event: " .. tostring(name) .. "\ndata: " .. assert(Json.encode(e)) .. "\n\n"
  end
  return Stream.from_string(table.concat(wire), 7)
end

--- Returns a fake API that replies to each request with the next item in `replies`: a streamed message, or a non-JSON
--- string sent whole with status 500.
function agent_fixture.api(replies: {Json.Value}): Api
  local texts: mut {string} = {}
  for _, r in ipairs(replies) do
    local text = if r is string then r else assert(Json.encode(r)) end
    texts[#texts + 1] = text
  end
  local sent: mut {{string: Json.Value}} = {}
  local bodies: mut {string} = {}
  local headers: mut {{string: string}} = {}
  local function send(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    assert(opts.method == "POST" and url == "https://api.test/v1/messages", url)
    local given = opts.body
    local text = if given is string then given else "" end
    local body = assert(Json.decode_object(text))
    sent[#sent + 1] = body
    bodies[#bodies + 1] = text
    headers[#headers + 1] = opts.headers or {}
    local reply = texts[#sent]
    if reply == nil then return nil, Failure.new("no more replies") end
    if reply:sub(1, 1) ~= "{" then
      -- "400 ..." is sent with status 400, anything else with 500.
      local status = if reply:sub(1, 4) == "400 " then 400 else 500 end
      return { status = status, headers = {}, body = Stream.from_string(reply) }
    end
    local h: {string: string} = { ["request-id"] = "req_1", ["anthropic-ratelimit-tokens-remaining"] = "9",
      ["server"] = "x", ["set-cookie"] = "c" }
    -- A request not streamed (a warm one) gets the reply whole.
    if body["stream"] == false then
      return { status = 200, headers = h, body = Stream.from_string(reply) }
    end
    return { status = 200, headers = h, body = agent_fixture.streamed(reply) }
  end
  return { replies = texts, sent = sent, bodies = bodies, headers = headers, send = send }
end

--- Returns a reader that reads `text` as a provider reads a streamed reply.
function agent_fixture.reading(text: string): Streamed.Read
  local whole = Stream.from_string(text)
  return function(): (string | false) | (nil, Failure) return whole:read() end
end

--- Returns the raw body text of the `i`th request sent to `a`.
function agent_fixture.said_whole(a: Api, i: integer): string
  return (assert(a.bodies[i], "no request " .. tostring(i)))
end

--- Returns the `i`th request sent to `a`.
function agent_fixture.sent(a: Api, i: integer): {string: Json.Value}
  return (assert(a.sent[i], "no request " .. tostring(i)))
end

--- Returns the messages of the `i`th request sent to `a`, as JSON text.
function agent_fixture.said(a: Api, i: integer): string
  local m = agent_fixture.sent(a, i)["messages"]
  assert(m ~= nil)
  return (assert(Json.encode(m)))
end

--- Returns the headers of the `i`th request sent to `a`.
function agent_fixture.header(a: Api, i: integer): {string: string}
  return (assert(a.headers[i]))
end

--- Returns a reply with one text block and stop reason `stop` (defaults to "end_turn").
function agent_fixture.text_reply(text: string, stop?: string): Json.Value
  return { content = { { type = "text", text = text } }, stop_reason = stop or "end_turn" }
end

--- Waits until `is` returns true.
function agent_fixture.waits(is: function(): boolean)
  while not is() do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

--- Sends `text` to the conversation whose files are in `talk` ([`cosmic.agent.srv`]), and returns the whole answer.
function agent_fixture.ask(talk: string, text: string): string
  assert(Fs.write(talk .. "/cons", text))
  return assert(Fs.read(talk .. "/cons"))
end

--- Returns a collector that records what the model says and the tools it calls.
function agent_fixture.events(): Seen
  local texts: mut {string} = {}
  local tools: mut {string} = {}
  return { texts = texts, tools = tools, on = function(e: Agent.Event)
    if e.kind == "text" then
      texts[#texts + 1] = e.text
    elseif e.kind == "tool" then
      tools[#tools + 1] = e.name
    end
  end }
end

-- The maximum number of bytes SAY returns.
local SAID <const> = 10000

agent_fixture.SAY = {
  name = "say", snippet = "Say a text", guidelines = {}, description = "Answers its text.",
  schema = { type = "object", properties = { text = { type = "string" }, wait = { type = "boolean" } } },
  run = function(input: Tools.Object, context: Tools.Context): Tools.Result
    if input["wait"] == true then
      local stopped = context.stopped
      while not (stopped ~= nil and stopped()) do
        local deadline = context.deadline_ns
        if deadline ~= nil and Clock.monotonic_ns() >= deadline then
          return { text = "(no output)\n\nTimed out", is_error = true }
        end
        local _, _ = Clock.sleep(Clock.ms(10))
      end
      return { text = "Stopped", is_error = true }
    end
    local text = input["text"]
    local said = if text is string then text else "" end
    if #said <= SAID then return { text = said, is_error = false } end
    return { text = said:sub(#said - SAID + 1), is_error = false, raw = said }
  end,
}

--- Returns a [`agent_fixture.SAY`] tool call with `id` that returns `text`, or that waits to be stopped or to time
--- out if `wait` is true.
function agent_fixture.say_call(id: string, text: string, wait?: boolean): Json.Value
  return { type = "tool_use", id = id, name = "say", input = { text = text, wait = wait == true } }
end

--- Returns a conversation of `2 * rounds + 1` messages: a prompt, then `rounds` replies that each include text and a
--- [`agent_fixture.SAY`] call followed by its tool result. Each call and result holds `bytes` bytes.
function agent_fixture.history(rounds: integer, bytes: integer): {Json.Value}
  local said = string.rep("x", bytes)
  local out: mut {Json.Value} = { { role = "user", content = "go" } }
  for i = 1, rounds do
    local id = "t" .. tostring(i)
    out[#out + 1] = { role = "assistant", content = Json.array({ { type = "text", text = "Let me look." },
      agent_fixture.say_call(id, said) }) }
    out[#out + 1] = { role = "user", content = Json.array({
      { type = "tool_result", tool_use_id = id, content = said, is_error = false } }) }
  end
  return out
end

--- Creates and returns a session in its own database, backed by an API that sends `replies`.
function agent_fixture.kept(replies: {Json.Value}, messages?: {Json.Value}, model?: string): agent_fixture.Kept
  local db = assert(Sessions.open(agent_fixture.scratch() .. "/sessions.db"))
  local a = agent_fixture.api(replies)
  local s = Agent.new({ model = model or "m", effort = "low", sign = agent_fixture.keyed("k"),
    base_url = "https://api.test", system = "", cwd = "/", send = a.send, messages = messages,
    tools = { Tools.find(Tools.all(), "run")!, agent_fixture.SAY },
    db = db, id = assert(Sessions.start(db, "/", "m", 0)) })
  for _, m in ipairs(messages or {}) do
    assert(Sessions.add(db, assert(s.id), m, "m"))
  end
  return { session = s, api = a, db = db }
end

--- Returns true if `p` lets the agent's tools perform each action in `letters` at `path` via [`Sandbox.permits`] (r
--- reads, w writes, c creates, x runs), or false and the reason otherwise.
function agent_fixture.allows(p: Sandbox.Policy, path: string, letters: string): boolean, string
  local actions: {string: string} = { r = "read", w = "write", c = "create", x = "run" }
  for letter in letters:gmatch(".") do
    local real, why = Sandbox.permits(p, path, assert(actions[letter]))
    if real == nil then return false, tostring(why) end
  end
  return true, ""
end

return agent_fixture
