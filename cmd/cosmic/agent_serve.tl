--- The web page of `cosmic agent serve`: a [`cosmic.web`] app that shows one
--- `cosmic agent rpc` session in a browser on this machine.
---
--- The app signs no request and runs no tool. The rpc child does both, held to
--- the sandbox its command line names; the app only passes the page's
--- commands to the child's standard input and the child's events (one JSON
--- object a line) to the page, as server-sent events. A page that loads
--- late, or comes back, gets the events kept so far first.
---
--- Who may use the page: whoever holds the token that `serve` printed in
--- its URL, after the `#`, which a browser sends to no server. The page
--- keeps it for its tab and sends it as the header `x-agent-token` with
--- each request for the events and each command. The page itself, which
--- holds nothing of the session, is anyone's. No cookie is set: a browser
--- sends one to every port of its host. A request must name this machine's
--- loopback as its Host, and a command must come with this server's Origin.
---
--- A prompt or a follow-up may carry images and sounds, as `ask --image`
--- and `--audio` do: the page sends each file's bytes in base64, and the
--- rpc child holds them to its own limits. The page is told that a message
--- carries one, not its bytes.

local Attachment = require("cosmic.agent.attachment")
local Auth = require("cosmic.agent.auth")
local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Csp = require("cosmic.web.csp")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Headers = require("cosmic.web.headers")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Rand = require("cosmic.rand")
local Sse = require("cosmic.web.sse")
local Web = require("cosmic.web")

local record Serve
  --- What [`Serve.build`] takes.
  record Options
    --- The secret of the URL that `serve` prints: its holder reads the events and sends commands.
    token: string
    --- Passes one JSON line to the rpc child's standard input: true, or
    --- false and why not (the child has ended).
    send: function(line: string): boolean, string
    --- The port the page is served at, which its Origin names.
    port: integer
  end

  --- A built page.
  record Built
    app: Web.App
    --- Takes one line of the child's standard output.
    feed: function(line: string)
    --- Tells the page that the child ended, and with what text.
    finish: function(why: string)
    --- How many events are kept for a page that loads.
    kept: function(): integer
  end

  --- The commands a page may send, and whether each takes text.
  COMMANDS: {string: boolean}
  --- The most events kept for a page that loads late.
  KEPT: integer
  --- The most bytes of events kept.
  KEPT_BYTES: integer
  --- The longest event the page is sent whole.
  MAX_EVENT: integer
  --- The longest command the page may send: a prompt with its images and sounds.
  MAX_COMMAND: integer
  --- How long the server stays up after the session ends, so the page reads why.
  LINGER_NS: integer
  --- How long the session may take to write its first line before serve refuses it, where `main` is given no other.
  START_NS: integer

  build: function(options: Serve.Options): Serve.Built
  --- What writes lines to the session's standard input `to` until `ended`: false and why where one was not written.
  --- Each line is written by a task of its own, after the one before it. A prompt of many megabytes waits on the
  --- pipe, where another command would land in its middle, and a request that ends meanwhile would leave half of it.
  sender: function(to: Stream.Writer, ended: function(): boolean): function(line: string): boolean, string
  --- Runs `command` (`cosmic agent rpc ...`) and serves its session at `port` of `host` (127.0.0.1 where nil) until
  --- it ends or a signal comes. `say` writes a line to the person. The session has `start_ns` (START_NS) to write its
  --- first line, before which no URL is printed. A `host` that is not the loopback is said, since any machine that
  --- reaches it may try the token: it is for a container whose port is published to the host's loopback. The URL
  --- printed, and the Host and Origin the page takes, stay 127.0.0.1 and `port`.
  main: function(command: {string}, port: integer, say: function(line: string), start_ns?: integer,
                 host?: string): integer
end

Serve.COMMANDS = { prompt = true, steer = true, follow_up = true, abort = false, resume = false, clear = false }
-- The media a session holds at most, in base64, and room for the prompt's words, the JSON around them and an image
-- that is made smaller.
Serve.MAX_COMMAND = Attachment.SESSION_MAX + 8 * 1024 * 1024
Serve.KEPT = 2000
Serve.KEPT_BYTES = 8 * 1024 * 1024
Serve.MAX_EVENT = 1024 * 1024
Serve.LINGER_NS = 500 * 1000 * 1000
Serve.START_NS = 60 * 1000 * 1000 * 1000

local INDEX <const> = [==[<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>cosmic agent</title>
<link rel="stylesheet" href="/app.css">
</head>
<body>
<header><strong>cosmic agent</strong> <span id="session"></span><span id="status"></span></header>
<main id="log" aria-live="polite"></main>
<form id="form">
<textarea id="text" rows="3" placeholder="Ask the agent (Enter sends, Shift+Enter adds a line)" autofocus></textarea>
<div class="row">
<button id="send" type="submit">Send</button>
<button id="abort" type="button" hidden>Stop</button>
<label>Attach <input id="files" type="file" multiple
  accept="image/png,image/jpeg,image/gif,image/webp,audio/wav,audio/mpeg,audio/mp4,audio/x-m4a,audio/ogg,audio/flac,.m4a,.mp4,.ogg,.oga,.opus,.flac"></label>
<span id="cost"></span>
</div>
</form>
<script src="/app.js"></script>
</body>
</html>
]==]

local STYLE <const> = [==[
:root { color-scheme: light dark; --fg: #1d1d1f; --bg: #fff; --dim: #6e6e73; --line: #d2d2d7; --me: #e8f0fe;
  --tool: #f5f5f7; --bad: #b3261e; }
@media (prefers-color-scheme: dark) {
  :root { --fg: #f5f5f7; --bg: #1c1c1e; --dim: #98989d; --line: #3a3a3c; --me: #1f3350; --tool: #2c2c2e; --bad: #ff6b60; }
}
* { box-sizing: border-box; }
body { margin: 0; font: 16px/1.5 system-ui, sans-serif; color: var(--fg); background: var(--bg);
  display: flex; flex-direction: column; height: 100dvh; }
header { padding: 8px 16px; border-bottom: 1px solid var(--line); }
header span { color: var(--dim); margin-left: 12px; font-size: 14px; }
main { flex: 1; overflow-y: auto; padding: 16px; display: flex; flex-direction: column; gap: 12px; }
.msg { max-width: 48rem; white-space: pre-wrap; overflow-wrap: anywhere; }
.msg.user { align-self: flex-end; background: var(--me); padding: 8px 12px; border-radius: 12px; }
.msg.bad { color: var(--bad); }
.note { color: var(--dim); font-size: 14px; }
details.tool { max-width: 48rem; background: var(--tool); border-radius: 8px; padding: 4px 12px; }
details.tool summary { cursor: pointer; color: var(--dim); font-size: 14px; }
details.tool.bad summary { color: var(--bad); }
pre { margin: 8px 0; overflow-x: auto; font: 13px/1.4 ui-monospace, monospace; white-space: pre-wrap; }
form { border-top: 1px solid var(--line); padding: 12px 16px; }
textarea { width: 100%; font: inherit; color: inherit; background: var(--bg); border: 1px solid var(--line);
  border-radius: 8px; padding: 8px; resize: vertical; }
.row { display: flex; gap: 8px; align-items: center; margin-top: 8px; }
.row #cost { color: var(--dim); font-size: 14px; margin-left: auto; }
button { font: inherit; padding: 6px 16px; border-radius: 8px; border: 1px solid var(--line);
  background: var(--tool); color: inherit; cursor: pointer; }
button[type=submit] { background: #0a60ff; border-color: #0a60ff; color: #fff; }
button:disabled { opacity: .5; cursor: default; }
[hidden] { display: none !important; }
]==]

local SCRIPT <const> = '"use strict";\nconst FILES_MAX = ' .. tostring(Serve.MAX_COMMAND - (1024 * 1024)) .. [==[;
const $ = (id) => document.getElementById(id);
const log = $("log"), form = $("form"), box = $("text"), send = $("send"), abort = $("abort");
const files = $("files");
let busy = false, sending = false, ended = false, cost = 0, tokens = 0, tools = new Map();

function setBusy(on) {
  busy = on;
  abort.hidden = !on;
  send.textContent = on ? "Steer" : "Send";
  $("status").textContent = on ? "working..." : "";
}

function add(cls, text) {
  const el = document.createElement("div");
  el.className = "msg " + cls;
  el.textContent = text;
  const stick = log.scrollTop + log.clientHeight >= log.scrollHeight - 40;
  log.appendChild(el);
  if (stick) log.scrollTop = log.scrollHeight;
  return el;
}

function tool(id, name, input) {
  const d = document.createElement("details");
  d.className = "tool";
  const s = document.createElement("summary");
  s.textContent = name;
  const pre = document.createElement("pre");
  pre.textContent = input && typeof input.code === "string" ? input.code : JSON.stringify(input, null, 2);
  d.append(s, pre);
  log.appendChild(d);
  log.scrollTop = log.scrollHeight;
  tools.set(id, d);
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const said = { image: "[image]", input_audio: "[sound]" };
  return content.map((b) => b && (b.type === "text" ? b.text : said[b.type])).filter((t) => t).join("\n");
}

function onMessage(m) {
  if (m.role === "assistant") {
    const t = textOf(m.content);
    if (t) add("assistant", t);
    if (Array.isArray(m.content)) for (const b of m.content) if (b && b.type === "tool_use") tool(b.id, b.name, b.input);
    return;
  }
  const results = Array.isArray(m.content) ? m.content.filter((b) => b && b.type === "tool_result") : [];
  if (results.length > 0) {
    for (const r of results) {
      const d = tools.get(r.tool_use_id);
      tools.delete(r.tool_use_id);
      if (d && r.is_error) d.classList.add("bad");
      const out = textOf(r.content);
      if (d && out) {
        const pre = document.createElement("pre");
        pre.textContent = out.length > 4000 ? out.slice(0, 4000) + "\n... " + (out.length - 4000) + " more bytes" : out;
        d.appendChild(pre);
      }
    }
    return;
  }
  add("user", textOf(m.content));
  setBusy(true);
}

function onEvent(e) {
  switch (e.type) {
    case "session": $("session").textContent = "session " + e.id; break;
    case "message": onMessage(e.message); break;
    case "blocked": add("note", "blocked: " + e.name + ": " + e.reason); break;
    case "request": {
      const r = e.request || {};
      cost += r.cost || 0;
      tokens += (r.input_tokens || 0) + (r.output_tokens || 0);
      $("cost").textContent = tokens + " tokens, $" + cost.toFixed(4);
      break;
    }
    case "end":
      setBusy(false);
      if (!e.ok) add("bad", e.error || "the turn failed");
      break;
    case "error": add("bad", e.error); break;
    case "large": add("note", "(an event of " + e.bytes + " bytes was not sent)"); break;
    case "exit": setBusy(false); add("bad", "the session ended: " + e.why); ended = send.disabled = true; break;
  }
}

// The token of the URL, taken out of the address and kept for this tab: whether there was one.
function takeToken() {
  const given = location.hash.match(/^#token=(.+)$/);
  if (!given) return false;
  sessionStorage.setItem("token", given[1]);
  history.replaceState(null, "", location.pathname);
  return true;
}
takeToken();
// The URL of a server started again, opened in this tab, changes the address alone.
addEventListener("hashchange", () => { if (takeToken()) location.reload(); });
const token = sessionStorage.getItem("token") || "";
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The id of the last event read, from which a stream that broke goes on.
let last = "";

function onBlock(block) {
  let kind = "", data = "";
  for (const line of block.split("\n")) {
    if (line.startsWith("event: ")) kind = line.slice(7);
    else if (line.startsWith("id: ")) last = line.slice(4);
    else if (line.startsWith("data: ")) data += line.slice(6);
  }
  if (kind === "reset") location.reload();
  if (kind !== "agent") return;
  try { onEvent(JSON.parse(data)); } catch (err) { add("bad", String(err)); }
}

// Reads the events until the server ends the stream: whether to ask again. An EventSource can send no header.
async function readEvents() {
  const headers = { "x-agent-token": token };
  if (last) headers["last-event-id"] = last;
  const res = await fetch("/events", { headers, cache: "no-store" });
  // Another ask would get the same refusal; a server with too many pages open answers 503.
  if (res.status >= 400 && res.status < 500) { add("bad", (await res.text()).trim()); return false; }
  if (!res.ok) return true;
  const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
  let text = "";
  for (;;) {
    const { value, done } = await reader.read();
    if (done) return true;
    // Only what came can end a block, so what waits is not searched again.
    let from = Math.max(text.length - 1, 0), end;
    text += value;
    let start = 0;
    while ((end = text.indexOf("\n\n", from)) >= 0) {
      onBlock(text.slice(start, end));
      start = from = end + 2;
    }
    text = text.slice(start);
  }
}

(async () => {
  for (let more = true; more && !ended; ) {
    try { more = await readEvents(); } catch (err) { more = true; }
    if (more && !ended) await pause(1000);
  }
})();

async function command(body) {
  const res = await fetch("/command", {
    method: "POST",
    headers: { "content-type": "application/json", "x-agent-token": token },
    body: JSON.stringify(body),
  });
  if (!res.ok) add("bad", (await res.text()).trim());
  return res.ok;
}

// A file's bytes in base64, from its data URL.
function base64(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result.slice(reader.result.indexOf(",") + 1));
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(file);
  });
}

async function submit() {
  const text = box.value;
  if (!text.trim()) return;
  const picked = Array.from(files.files);
  const body = { type: busy ? "steer" : "prompt", text };
  if (picked.length > 0) {
    // The session holds each file to its limits, once a large image is made smaller: this only keeps the page
    // from sending what no command takes, with room for the words.
    const size = picked.reduce((sum, f) => sum + Math.ceil(f.size / 3) * 4, 0);
    if (size > FILES_MAX) { add("bad", "the files are more than one prompt takes here, " + Math.floor(FILES_MAX * 3 / 4 / 1048576) + " MiB: send fewer or smaller ones"); return; }
    if (busy) body.type = "follow_up";
    body.attachments = await Promise.all(picked.map(base64));
  }
  if (!await command(body)) return;
  if (body.type === "follow_up") add("note", "the files go with a follow-up, which runs after this turn");
  // The box takes words while a prompt without files goes: those typed since stay.
  if (box.value === text) box.value = "";
  if (picked.length > 0) files.value = "";
}

form.addEventListener("submit", async (ev) => {
  ev.preventDefault();
  if (sending || ended) return;
  // What is picked while files go would be cleared with them.
  const held = files.files.length > 0 ? [box, files, send] : [];
  sending = true;
  for (const el of held) el.disabled = true;
  try { await submit(); } catch (err) { add("bad", String(err)); }
  sending = false;
  for (const el of held) el.disabled = el === send && ended;
  // A disabled box lost the focus: it is given back where nothing else took it.
  if (held.length > 0 && document.activeElement === document.body) box.focus();
});
box.addEventListener("keydown", (ev) => {
  if (ev.key === "Enter" && !ev.shiftKey && !ev.isComposing) { ev.preventDefault(); form.requestSubmit(); }
});
abort.addEventListener("click", () => command({ type: "abort" }));
]==]

local TOPIC <const> = "agent"
--- The paths that need no token: the page, before its script can send one.
local OPEN <const>: {string: boolean} = { ["/"] = true, ["/app.js"] = true, ["/app.css"] = true }
--- The longest line of the session's output: a prompt's message holds its images and sounds, and its words, which JSON
--- may write longer than the page did.
local MAX_LINE <const> = 2 * Serve.MAX_COMMAND

--- An event whose line is too long for the page, as a small one that says so.
local function stub(line: string): string
  local object, _ = Json.decode_object(line)
  local kind = if object ~= nil then object["type"] else nil end
  local text, _ = Json.encode({ type = "large", of = if kind is string then kind else "event" end, bytes = #line })
  return text or '{"type":"large"}'
end

--- `block` of a message, an image or a sound without its bytes, and a tool's result with each of its blocks so.
local function without_media(block: Json.Value): Json.Value
  local held = Json.object_of(block)
  if held == nil then return block end
  local kind = held["type"]
  if kind == "image" or kind == "input_audio" then return { type = kind } end
  local content = Json.array_of(held["content"])
  if kind ~= "tool_result" or content == nil then return block end
  local blocks: mut {Json.Value} = {}
  for i, one in ipairs(content) do
    blocks[i] = without_media(one)
  end
  local out: mut {string: Json.Value} = {}
  for name, value in pairs(held) do
    out[name] = value
  end
  out["content"] = Json.array(blocks)
  return out
end

--- `line`, an event of the session, as the page is sent it: one that holds an image or a sound without the bytes, which
--- the page does not show, and one still too long as [`stub`] tells it.
local function shown(line: string): string
  local text = line
  if line:find('"type":"image"', 1, true) ~= nil or line:find('"type":"input_audio"', 1, true) ~= nil then
    local event, _ = Json.decode_object(line)
    local message = Json.object_of(event and event["message"])
    local content = Json.array_of(message and message["content"])
    if message ~= nil and content ~= nil then
      local role = message["role"]
      local blocks: mut {Json.Value} = {}
      for i, block in ipairs(content) do
        blocks[i] = without_media(block)
      end
      local without, _ = Json.encode({ type = "message",
        message = { role = if role is string then role else "user" end, content = Json.array(blocks) } })
      text = without or line
    end
  end
  return if #text > Serve.MAX_EVENT then stub(text) else text end
end

--- The page, as a response of its own type and a cache of none.
local function asset(body: string, content_type: string): Web.Response
  return Web.text(body, { headers = { ["content-type"] = content_type, ["cache-control"] = "no-store" } })
end

--- A new random text: 24 bytes as base64url.
local function random_text(): string
  return Codec.base64url(assert(Rand.entropy(24)))
end

function Serve.build(options: Serve.Options): Serve.Built
  local hub = Sse.new_hub{ replay = Serve.KEPT, queue = Serve.KEPT, max_event_bytes = Serve.MAX_EVENT }
  local origin = "http://127.0.0.1:" .. tostring(options.port)
  local origin_name = "http://localhost:" .. tostring(options.port)
  local kept: mut {Sse.Event} = {}
  local sizes: mut {integer} = {}
  local total = 0
  local seq = 0
  local ended = false

  local function keep(ev: Sse.Event)
    local size = #(ev.data or "")
    kept[#kept + 1] = ev
    sizes[#sizes + 1] = size
    total = total + size
    while #kept > Serve.KEPT or total > Serve.KEPT_BYTES do
      table.remove(kept, 1)
      total = total - (table.remove(sizes, 1) or 0)
    end
  end

  local function publish(data: string)
    seq = seq + 1
    local ev: Sse.Event = { id = tostring(seq), event = "agent", data = data }
    keep(ev)
    hub:publish(TOPIC, ev)
  end

  local function guard(inner: Web.Handler): Web.Handler
    return function(req: Web.Request): Web.Response
      local given = req:header("x-agent-token")
      if OPEN[req.path] == true or (given ~= nil and Hash.equal(given, options.token)) then
        return inner(req)
      end
      return Web.text("open the URL that `cosmic agent serve` printed\n", { status = 401 })
    end
  end

  local function from_page(req: Web.Request): boolean
    local from = req:header("origin")
    return from == origin or from == origin_name
  end

  local routes: {Web.Route} = {
    Web.get("/", function(_req: Web.Request): Web.Response
      return asset(INDEX, "text/html; charset=utf-8")
    end),
    Web.get("/app.js", function(_req: Web.Request): Web.Response
      return asset(SCRIPT, "text/javascript; charset=utf-8")
    end),
    Web.get("/app.css", function(_req: Web.Request): Web.Response
      return asset(STYLE, "text/css; charset=utf-8")
    end),
    Web.get("/events", function(req: Web.Request): Web.Response
      local after = Sse.last_event_id(req)
      -- A page that loads fresh is given all that is kept, and joins the hub
      -- in the same step, so that nothing is between.
      local initial: {Sse.Event} = {}
      if after == nil then
        local copy: mut {Sse.Event} = {}
        for i, ev in ipairs(kept) do
          copy[i] = ev
        end
        initial = copy
      end
      local sub, why = hub:subscribe({ TOPIC }, { after = after })
      if sub == nil then
        return Web.text(tostring(why), { status = 503, headers = { ["Retry-After"] = "5" } })
      end
      return Sse.EventStream(req, sub, { retry_ms = 1000, initial = initial })
    end),
    Web.post("/command", function(req: Web.Request): Web.Response
      if not from_page(req) then
        return Web.text("a command comes from the page\n", { status = 403 })
      end
      local body, why = req:text()
      if body == nil then return Web.text(tostring(why) .. "\n", { status = 400 }) end
      if #body > Serve.MAX_COMMAND then
        return Web.text("that command is too long\n", { status = 413 })
      end
      local command, bad = Json.decode_object(body)
      if command == nil then
        return Web.text("not a JSON object: " .. tostring(bad) .. "\n", { status = 400 })
      end
      local kind, text = command["type"], command["text"]
      if not kind is string or Serve.COMMANDS[kind] == nil then
        return Web.text("type is prompt, steer, follow_up, abort, resume or clear\n", { status = 400 })
      end
      if Serve.COMMANDS[kind] == true and (not text is string or text:match("^%s*$") ~= nil) then
        return Web.text(kind .. " takes text\n", { status = 400 })
      end
      local attachments = command["attachments"]
      if attachments ~= nil and kind ~= "prompt" and kind ~= "follow_up" then
        return Web.text(kind .. " takes no attachments\n", { status = 400 })
      end
      if attachments ~= nil and Json.array_of(attachments) == nil then
        return Web.text("attachments is a list of files, each its bytes in base64\n", { status = 400 })
      end
      -- The body as it came, not encoded again, since it may be many megabytes. It is JSON, so a line break in it is
      -- space between tokens, never in a string.
      local ok, trouble = options.send(if body:find("[\r\n]") ~= nil then (body:gsub("[\r\n]", " ")) else body end)
      if not ok then
        return Web.text("the session has ended: " .. trouble .. "\n", { status = 503 })
      end
      return Web.empty(204)
    end, { body_limit = Serve.MAX_COMMAND }),
  }

  local app = Web.app{
    routes = routes,
    middleware = {
      Headers.middleware{ csp = Csp.htmx_default(), referrer_policy = "no-referrer" },
      guard,
    },
    trusted_hosts = { "127.0.0.1", "localhost" },
    hubs = { hub },
  }

  return {
    app = app,
    feed = function(line: string)
      if line:match("^%s*$") then return end
      publish(shown(line))
    end,
    finish = function(why: string)
      if ended then return end
      ended = true
      local text, _ = Json.encode({ type = "exit", why = why })
      publish(text or '{"type":"exit"}')
    end,
    kept = function(): integer return #kept end,
  }
end

function Serve.sender(to: Stream.Writer, ended: function(): boolean): function(line: string): boolean, string
  local last: Poll.Task? = nil
  return function(line: string): boolean, string
    local before = last
    local written, refused = false, "the page's request ended"
    local writing = Poll.spawn(function()
      local first = before
      before = nil
      if first ~= nil then local _, _ = first:join() end
      if ended() then
        refused = "its process ended"
        return
      end
      local ok, trouble = to:write(line)
      if ok ~= nil then ok, trouble = to:write("\n") end
      written, refused = ok ~= nil, if ok == nil then tostring(trouble) else "" end
    end)
    last = writing
    local _, _ = writing:join()
    if not written then return false, refused end
    return true, ""
  end
end

function Serve.main(command: {string}, port: integer, say: function(line: string), start_ns?: integer,
                    host?: string): integer
  local start = start_ns or Serve.START_NS
  local at = host or "127.0.0.1"
  if not Net.loopback(at) then
    say("serve: listening at " .. at .. ", not the loopback: any machine that reaches this address (a container's " ..
        "is reached from its network) may try the token; publish the port to the host's loopback, the same number " ..
        "on both sides (container run -p 127.0.0.1:" .. tostring(port) .. ":" .. tostring(port) .. ")")
  end
  local token = random_text()
  local handed, hand_why = Auth.hand()
  if handed == nil then
    say("serve: the session did not start: " .. tostring(hand_why))
    return 5
  end
  local child, why = Child.start(command, { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream",
    env = handed.env, fds = handed.fds })
  handed.release()
  if child == nil then
    say("serve: the session did not start: " .. tostring(why))
    return 5
  end
  local stdin = assert(child.stdin_stream)
  -- The session's first line comes once it has started: held to its sandbox, with a database and a credential. Only
  -- then is the URL printed, so that a session that cannot start (a kernel with no Landlock) is refused before anyone
  -- opens the page; it says why on standard error, which it shares.
  local lines = Stream.lines(assert(child.stdout_stream), MAX_LINE)
  local read_line: string? = nil
  local first_why: Failure? = nil
  local waited = false
  Poll.within(function()
    local reading = Poll.spawn(function()
      local line, read_why = lines:next()
      if line is string then read_line = line elseif line == nil then first_why = read_why end
    end)
    local done, _ = reading:join(start)
    if not done then
      waited = true
      reading:cancel()
      local _, _ = reading:join()
    end
  end)
  local opening = read_line
  if opening == nil then
    local _, _ = stdin:close()
    -- A session that ended its output may still run: it is ended either way.
    local _, _ = child:stop()
    local result = child:wait()
    local _, _ = child:close()
    local ended = if result ~= nil and result.code ~= nil then ", code " .. tostring(result.code) else "" end
    local late = if waited then "it wrote no line in " .. String.counted(start // 1000000000, "second") .. "; "
      elseif first_why ~= nil then tostring(first_why) .. "; " else "" end
    say("serve: the session did not start: " .. late ..
        "the rpc process ended" .. ended .. "; no page is served")
    return if result ~= nil and result.code ~= nil and result.code ~= 0 then result.code else 5 end
  end
  local over = false
  local built = Serve.build{
    token = token,
    port = port,
    send = Serve.sender(stdin, function(): boolean return over end),
  }
  local guard, _ = Signal.guard()
  local code = 0
  local signalled: integer? = nil
  local served, trouble = Web.serve(built.app, { server = {
    listeners = { Net.tcp(at, port) },
    on_ready = function(_addresses: {Net.Address}, server: Net.Server)
      say(("serve: open http://127.0.0.1:%d/#token=%s"):format(port, token))
      built.feed(opening)
      local watcher: Poll.Task? = nil
      Poll.spawn(function()
        for line in lines:each() do
          built.feed(line)
        end
        over = true
        -- A line past the most `lines` holds ends the read with the rest unread, and a
        -- child left writing to a pipe nobody reads never ends: stop it first.
        local cut = lines:failure()
        if cut ~= nil then local _, _ = child:stop() end
        local result = child:wait()
        if signalled ~= nil then return end
        local ended = if result ~= nil then ("the rpc process ended, code " .. tostring(result.code)) else "the rpc process ended" end
        built.finish(if cut ~= nil then ("its output stopped: " .. tostring(cut) .. "; " .. ended) else ended end)
        code = if result ~= nil and result.code ~= nil and cut == nil then result.code else 5 end
        -- The page reads the exit event before the server goes.
        local _, _ = Clock.sleep(Serve.LINGER_NS)
        server:stop()
        -- The server returns once every task has ended, and no signal may come to end this one.
        local waiting = watcher
        if waiting ~= nil then waiting:cancel() end
      end)
      if guard ~= nil then
        watcher = Poll.spawn(function()
          local taken, _ = guard:wait()
          if taken ~= nil then
            signalled = taken
            server:stop()
          end
        end)
      end
    end,
  } })
  over = true
  local _, _ = stdin:close()
  local _, _ = child:close()
  if guard ~= nil then local _, _ = guard:release() end
  if served == nil then
    say("serve: " .. tostring(trouble))
    return 5
  end
  local signo = signalled
  if signo ~= nil then return 128 + signo end
  return code
end

return Serve
