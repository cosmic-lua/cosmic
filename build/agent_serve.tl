--- The web page of `cosmic agent serve`: a [`cosmic.web`] app that shows one
--- `cosmic agent rpc` session in a browser on this machine.
---
--- The app holds no key and runs no tool. The rpc child does both, held to
--- the sandbox its command line names; the app only passes the page's
--- commands to the child's standard input and the child's events (one JSON
--- object a line) to the page, as server-sent events. A page that loads
--- late, or comes back, gets the events kept so far first.
---
--- Who may use the page: whoever holds the token that `serve` printed in
--- its URL. `/login?token=...` swaps the token for a cookie of this server
--- (HttpOnly, SameSite=Strict), and every other path needs that cookie,
--- but the manifest and icon, which a browser fetches without it.
--- A request must name this machine's loopback as its Host, and a command
--- must come from the page itself (a custom header, and an Origin that is
--- this server's).
---
--- Behind a proxy such as `tailscale serve`, `origin` names the address the
--- browser opens (`https://pi.example.ts.net`): its host is taken as a Host
--- too, its Origin as the page's, the printed URL is at it, and an https
--- origin gives a Secure cookie.

local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Cookies = require("cosmic.web.cookies")
local Csp = require("cosmic.web.csp")
local Hash = require("cosmic.hash")
local Headers = require("cosmic.web.headers")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Url = require("cosmic.url")
local Rand = require("cosmic.rand")
local Sse = require("cosmic.web.sse")
local Web = require("cosmic.web")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local type Tailscale = require("cosmic.tailscale")
local type Sessions = require("cosmic.agent.sessions")
local Settings = require("cosmic.agent.settings")

local record Serve
  --- What [`Serve.build`] takes.
  record Options
    --- The secret of the URL that `serve` prints: its holder may log in.
    token: string
    --- Passes one JSON line to the rpc child's standard input: true, or
    --- false and why not (the child has ended).
    send: function(line: string): boolean, string
    --- The port the page is served at, which its Origin names.
    port: integer
    --- The kept sessions the page may show.
    library: Serve.Library
    --- The origin the browser opens when it is not this machine's
    --- loopback, as [`Serve.origin`] gives it.
    origin?: string
    --- Whether the session runs.
    started?: function(): boolean
    --- Called after the page sets a setting.
    changed?: function()
    --- The tailnet login whose requests are signed in with no token, as [`Web.tailnet`]
    --- finds it in the headers `tailscale serve` sets on a request at `socket`.
    login?: string
    --- The Unix socket a Serve configuration filed outside serve passes requests to
    --- (a Tailscale Service's); it comes with `login`. Only the daemon and this user
    --- may reach it, or anyone could send the headers.
    socket?: string
    --- The value of the sign-in cookie. Kept from run to run (in settings.db, as
    --- [`Settings.secret`]), a page stays signed in when the server starts again;
    --- nil makes a new one, which signs every page out.
    sid?: string
    --- As in [`Web.TailnetOptions`]: a test's stand-in for the daemon.
    whois?: function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
  end

  --- What the page reads of the kept sessions: the newest of this
  --- directory, and one by its id. Each is nil and why where it cannot.
  record Library
    list: function(): {Sessions.Summary}?, string
    load: function(id: integer): Sessions.Loaded?, string
    --- Which settings ([`cosmic.agent.settings`]) are set, by name: never their values.
    settings: function(): {string: boolean}?, string
    --- Sets a setting, or lets it go with no value: true, or false and why.
    set: function(name: string, value?: string): boolean, string
  end

  --- What [`Serve.main`] takes.
  record Setup
    --- `cosmic agent rpc ...`, run as the child that holds the session.
    command: {string}
    port: integer
    --- Writes a line to the person.
    say: function(line: string)
    library: Serve.Library
    --- As in [`Serve.Options`].
    origin?: string
    --- Whether the session has what it needs to start: a credential. Until it has, serve waits,
    --- and the page asks for the key.
    ready: function(): boolean
    --- A Unix socket to serve at, not the port of 127.0.0.1. It is made 0600, so only
    --- this user and root (tailscaled) reach it.
    socket?: string
    --- As in [`Serve.Options`]; it takes a socket and an origin.
    login?: string
    --- As in [`Serve.Options`].
    sid?: string
    --- The address the port is bound at (default 127.0.0.1): 0.0.0.0 in a container whose
    --- port the host publishes, which reaches its address and not its loopback.
    bind?: string
    --- Opens the login URL in a browser, where no page has come back [`Serve.OPEN_WAIT_NS`]
    --- after the server is up: so a restart under a page that is open opens no other.
    open?: function(url: string)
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
    --- How many pages are reading the events now.
    watchers: function(): integer
  end

  --- The commands a page may send, and whether each takes text.
  COMMANDS: {string: boolean}
  --- The most events kept for a page that loads late.
  KEPT: integer
  --- The most bytes of events kept.
  KEPT_BYTES: integer
  --- The longest event the page is sent whole.
  MAX_EVENT: integer
  --- How long the server stays up after the session ends, so the page reads why.
  LINGER_NS: integer
  --- How long a server that is up waits for a page to come back before it opens one.
  OPEN_WAIT_NS: integer
  --- How long a signal waits for the turn in progress to end before the server stops.
  DRAIN_NS: integer
  --- Waits while `still()` is true, for at most `limit_ns`: true where it ended, false where the time ran out.
  drain: function(still: function(): boolean, limit_ns: integer): boolean

  build: function(options: Serve.Options): Serve.Built
  --- `text` as an origin: `http` or `https`, a host, and maybe a port,
  --- lowercased and with no trailing slash. Nil and why where it is a URL
  --- with more (a path, query, fragment or user) or not one.
  origin: function(text: string): string?, string
  --- Runs the session's child and serves it at the port until it ends or a signal comes. Where the
  --- session is not ready, the child starts once a setting the page sets makes it so.
  main: function(setup: Serve.Setup): integer
end

Serve.COMMANDS = { prompt = true, steer = true, follow_up = true, abort = false, resume = false }
Serve.KEPT = 2000
Serve.KEPT_BYTES = 8 * 1024 * 1024
Serve.MAX_EVENT = 1024 * 1024
Serve.LINGER_NS = 500 * 1000 * 1000
Serve.OPEN_WAIT_NS = 3 * 1000 * 1000 * 1000
Serve.DRAIN_NS = 10 * 60 * 1000 * 1000 * 1000

--- How often a drain looks again for the turn's end.
local DRAIN_STEP_NS <const> = 100 * 1000 * 1000

function Serve.drain(still: function(): boolean, limit_ns: integer): boolean
  local waited = 0
  while still() do
    if waited >= limit_ns then return false end
    local _, _ = Clock.sleep(DRAIN_STEP_NS)
    waited = waited + DRAIN_STEP_NS
  end
  return true
end

local INDEX <const> = [==[<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="theme-color" content="#0a60ff">
<title>cosmic agent</title>
<link rel="manifest" href="/manifest.webmanifest">
<link rel="icon" href="/icon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/app.css">
</head>
<body>
<header><strong>cosmic agent</strong> <span id="session"></span><span id="status"></span>
<button id="sessions" type="button">Sessions</button>
<button id="config" type="button">Settings</button></header>
<nav id="list" hidden></nav>
<section id="settings" hidden></section>
<main id="log" aria-live="polite"></main>
<main id="past" hidden></main>
<form id="form">
<textarea id="text" rows="3" placeholder="Ask the agent (Enter sends, Shift+Enter adds a line)" autofocus></textarea>
<div class="row">
<button id="send" type="submit">Send</button>
<button id="abort" type="button" hidden>Stop</button>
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
header { padding: 8px 16px; border-bottom: 1px solid var(--line); display: flex; align-items: center; gap: 12px; }
header span { color: var(--dim); font-size: 14px; }
header #sessions { margin-left: auto; padding: 2px 12px; font-size: 14px; }
nav#list { border-bottom: 1px solid var(--line); max-height: 40dvh; overflow-y: auto; padding: 8px 16px;
  display: flex; flex-direction: column; gap: 4px; }
nav#list button { text-align: left; border: 0; background: none; padding: 6px 8px; border-radius: 6px;
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
nav#list button:hover { background: var(--tool); }
nav#list small { color: var(--dim); margin-right: 8px; }
section#settings { border-bottom: 1px solid var(--line); padding: 8px 16px; }
section#settings form { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; margin: 6px 0; }
section#settings label { font-weight: 600; }
section#settings small { color: var(--dim); flex-basis: 100%; }
section#settings input { flex: 1; min-width: 12em; font: inherit; padding: 6px; }
main { flex: 1; overflow-y: auto; padding: 16px; display: flex; flex-direction: column; gap: 12px; }
.msg { max-width: 48rem; white-space: pre-wrap; overflow-wrap: anywhere; }
.msg.user { align-self: flex-end; background: var(--me); padding: 8px 12px; border-radius: 12px; }
.msg.bad { color: var(--bad); }
.note { color: var(--dim); font-size: 14px; }
.note button { margin-left: 8px; padding: 2px 12px; font-size: 14px; }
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

local SCRIPT <const> = [==[
"use strict";
const $ = (id) => document.getElementById(id);
const log = $("log"), past = $("past"), list = $("list"), form = $("form"), box = $("text");
const send = $("send"), abort = $("abort"), settings = $("settings");
let busy = false, cost = 0, tokens = 0, resume = null;
const tools = new Map();
const LIMIT = 4000;

function setBusy(on) {
  busy = on;
  abort.hidden = !on;
  send.textContent = on ? "Steer" : "Send";
  $("status").textContent = on ? "working..." : "";
}

function add(cls, text, into = log) {
  const el = document.createElement("div");
  el.className = "msg " + cls;
  el.textContent = text;
  const stick = into.scrollTop + into.clientHeight >= into.scrollHeight - 40;
  into.appendChild(el);
  if (stick) into.scrollTop = into.scrollHeight;
  return el;
}

function toolBox(name, input, into) {
  const d = document.createElement("details");
  d.className = "tool";
  const s = document.createElement("summary");
  s.textContent = name;
  const pre = document.createElement("pre");
  pre.textContent = input && typeof input.code === "string" ? input.code : JSON.stringify(input, null, 2);
  d.append(s, pre);
  into.appendChild(d);
  into.scrollTop = into.scrollHeight;
  return d;
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.filter((b) => b && b.type === "text").map((b) => b.text).join("\n");
}

function output(d, r) {
  if (r.is_error) d.classList.add("bad");
  const out = textOf(r.content);
  if (!out) return;
  const pre = document.createElement("pre");
  pre.textContent = out.length > LIMIT ? out.slice(0, LIMIT) + "\n... " + (out.length - LIMIT) + " more bytes" : out;
  d.appendChild(pre);
}

// Draws one message into `into`; `boxes` maps a tool_use id to its box, so a result finds its call.
function draw(m, into, boxes) {
  const blocks = Array.isArray(m.content) ? m.content : [];
  if (m.role === "assistant") {
    const t = textOf(m.content);
    if (t) add("assistant", t, into);
    for (const b of blocks) if (b && b.type === "tool_use") boxes.set(b.id, toolBox(b.name, b.input, into));
    return "assistant";
  }
  const results = blocks.filter((b) => b && b.type === "tool_result");
  if (results.length > 0) {
    for (const r of results) {
      const d = boxes.get(r.tool_use_id);
      boxes.delete(r.tool_use_id);
      if (d) output(d, r);
    }
    return "results";
  }
  add("user", textOf(m.content), into);
  return "user";
}

function dropResume() {
  if (resume) resume.remove();
  resume = null;
}

function offerResume() {
  dropResume();
  resume = add("note", "This session's last turn did not finish.");
  const b = document.createElement("button");
  b.type = "button";
  b.textContent = "Finish it";
  b.addEventListener("click", async () => { if (await command({ type: "resume" })) { dropResume(); setBusy(true); } });
  resume.appendChild(b);
}

function onEvent(e) {
  switch (e.type) {
    case "session":
      $("session").textContent = "session " + e.id;
      if (e.unfinished) offerResume();
      break;
    case "message":
      if (draw(e.message, log, tools) === "user") { dropResume(); setBusy(true); }
      break;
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
      dropResume();
      if (!e.ok) add("bad", e.error || "the turn failed");
      break;
    case "error": add("bad", e.error); break;
    case "large": add("note", "(an event of " + e.bytes + " bytes was not sent)"); break;
    case "exit": setBusy(false); add("bad", "the session ended: " + e.why); send.disabled = true; break;
  }
}

const events = new EventSource("/events");
events.addEventListener("agent", (ev) => {
  try { onEvent(JSON.parse(ev.data)); } catch (err) { add("bad", String(err)); }
});
events.addEventListener("reset", () => location.reload());
events.addEventListener("open", () => { if (!busy) $("status").textContent = ""; });
events.addEventListener("error", () => { $("status").textContent = "not connected"; });

async function command(body) {
  const res = await fetch("/command", {
    method: "POST",
    headers: { "content-type": "application/json", "x-agent-ui": "1" },
    body: JSON.stringify(body),
  });
  if (!res.ok) add("bad", (await res.text()).trim());
  return res.ok;
}

async function getJson(path) {
  const res = await fetch(path);
  if (!res.ok) throw new Error((await res.text()).trim());
  return res.json();
}

function showLive() {
  past.hidden = true;
  log.hidden = false;
  form.hidden = false;
}

async function showPast(s) {
  list.hidden = true;
  let got;
  try { got = await getJson("/sessions/" + s.id); } catch (err) { add("bad", String(err.message || err)); return; }
  past.replaceChildren();
  const top = add("note", "session " + got.id + (got.model ? " (" + got.model + ")" : "") + ", read only", past);
  const back = document.createElement("button");
  back.type = "button";
  back.id = "live";
  back.textContent = "Back to this session";
  back.addEventListener("click", showLive);
  top.appendChild(back);
  const boxes = new Map();
  for (const m of Array.isArray(got.messages) ? got.messages : []) draw(m, past, boxes);
  log.hidden = true;
  form.hidden = true;
  past.hidden = false;
}

$("sessions").addEventListener("click", async () => {
  if (!list.hidden) { list.hidden = true; return; }
  let all;
  try { all = await getJson("/sessions"); } catch (err) { add("bad", String(err.message || err)); return; }
  if (!Array.isArray(all)) all = [];
  list.replaceChildren();
  if (all.length === 0) add("note", "no sessions kept in this directory yet", list);
  for (const s of all) {
    const b = document.createElement("button");
    b.type = "button";
    const when = document.createElement("small");
    when.textContent = "#" + s.id + " " + (s.started || "");
    b.append(when, document.createTextNode(s.first || "(no prompt)"));
    b.addEventListener("click", () => showPast(s));
    list.appendChild(b);
  }
  list.hidden = false;
});

form.addEventListener("submit", async (ev) => {
  ev.preventDefault();
  const text = box.value;
  if (!text.trim()) return;
  if (await command({ type: busy ? "steer" : "prompt", text })) box.value = "";
});
box.addEventListener("keydown", (ev) => {
  if (ev.key === "Enter" && !ev.shiftKey && !ev.isComposing) { ev.preventDefault(); form.requestSubmit(); }
});
abort.addEventListener("click", () => command({ type: "abort" }));

// Settings: each is shown as set or not, never with its value; a new value replaces it.
async function showSettings(note) {
  let got;
  try { got = await getJson("/settings"); } catch (err) { add("bad", String(err.message || err)); return; }
  settings.replaceChildren();
  if (note) add("note", note, settings);
  else if (got.started === false) add("note", "The session starts once the API key is set.", settings);
  else add("note", "A new value is used by the next session.", settings);
  for (const one of Array.isArray(got.settings) ? got.settings : []) {
    const f = document.createElement("form");
    const label = document.createElement("label");
    label.textContent = one.name + (one.set ? " (set)" : " (not set)");
    const about = document.createElement("small");
    about.textContent = one.about || "";
    const input = document.createElement("input");
    input.type = "password";
    input.autocomplete = "off";
    input.placeholder = one.set ? "a new value" : "the value";
    const save = document.createElement("button");
    save.type = "submit";
    save.textContent = "Save";
    f.append(label, about, input, save);
    if (one.set) {
      const forget = document.createElement("button");
      forget.type = "button";
      forget.textContent = "Forget";
      forget.addEventListener("click", () => setting(one.name, null));
      f.appendChild(forget);
    }
    f.addEventListener("submit", (ev) => {
      ev.preventDefault();
      if (input.value.trim()) setting(one.name, input.value.trim());
    });
    settings.appendChild(f);
  }
  settings.hidden = false;
  return got;
}

async function setting(name, value) {
  const res = await fetch("/settings", {
    method: "POST",
    headers: { "content-type": "application/json", "x-agent-ui": "1" },
    body: JSON.stringify({ name, value }),
  });
  if (!res.ok) { add("bad", (await res.text()).trim(), settings); return; }
  await showSettings(value === null ? name + " is forgotten." : name + " is saved.");
}

$("config").addEventListener("click", () => {
  if (!settings.hidden) { settings.hidden = true; return; }
  showSettings();
});

getJson("/settings").then((got) => {
  if (got && got.started === false) showSettings();
}).catch(() => {});

if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {});
]==]

--- The service worker: it keeps the page's shell, so the installed app opens
--- (and says the server is gone) when the server is not running. It asks the
--- network first, so a page never runs an old script while the server is up.
--- Events, commands and sessions always go to the network.
local WORKER <const> = [==[
"use strict";
const CACHE = "cosmic-agent-v1";
const SHELL = ["/", "/app.js", "/app.css", "/icon.svg", "/manifest.webmanifest"];

self.addEventListener("install", (ev) => {
  ev.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", (ev) => {
  ev.waitUntil(caches.keys()
    .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});

self.addEventListener("fetch", (ev) => {
  const url = new URL(ev.request.url);
  if (ev.request.method !== "GET" || url.origin !== self.location.origin || !SHELL.includes(url.pathname)) return;
  ev.respondWith(fetch(ev.request).then((res) => {
    if (res.ok) { const copy = res.clone(); caches.open(CACHE).then((c) => c.put(ev.request, copy)); }
    return res;
  }).catch(() => caches.match(ev.request)));
});
]==]

-- TODO: add PNG icons (192 and 512) if a browser will not install the app from the SVG alone.
local MANIFEST <const> = [==[{
  "name": "cosmic agent",
  "short_name": "agent",
  "start_url": "/",
  "scope": "/",
  "display": "standalone",
  "theme_color": "#0a60ff",
  "background_color": "#1c1c1e",
  "icons": [{ "src": "/icon.svg", "sizes": "any", "type": "image/svg+xml", "purpose": "any" }]
}
]==]

local ICON <const> = [==[<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
<rect width="64" height="64" rx="14" fill="#0a60ff"/>
<circle cx="32" cy="32" r="14" fill="none" stroke="#fff" stroke-width="5"/>
<circle cx="47" cy="17" r="5" fill="#fff"/>
</svg>
]==]

--- The paths a request without the cookie may have: the login, and the
--- manifest and icon, which a browser fetches without credentials.
local OPEN <const>: {string: boolean} = { ["/login"] = true, ["/manifest.webmanifest"] = true, ["/icon.svg"] = true }

local TOPIC <const> = "agent"
local MAX_COMMAND <const> = 256 * 1024

--- An event whose line is too long for the page, as a small one that says so.
local function stub(line: string): string
  local object, _ = Json.decode_object(line)
  local kind = if object ~= nil then object["type"] else nil end
  local text, _ = Json.encode({ type = "large", of = if kind is string then kind else "event" end, bytes = #line })
  return text or '{"type":"large"}'
end

--- The page, as a response of its own type and a cache of none.
local function asset(body: string, content_type: string): Web.Response
  return Web.text(body, { headers = { ["content-type"] = content_type, ["cache-control"] = "no-store" } })
end

function Serve.origin(text: string): string?, string
  local parts, why = Url.parse(text)
  if parts == nil then return nil, "not a URL: " .. tostring(why) end
  if parts.scheme ~= "http" and parts.scheme ~= "https" then
    return nil, "not http or https: " .. text
  end
  if parts.host == "" then return nil, "names no host: " .. text end
  if parts.userinfo ~= nil or (parts.path ~= "" and parts.path ~= "/") or parts.query ~= nil or parts.fragment ~= nil then
    return nil, "an origin is a scheme, a host and a port, with nothing more: " .. text
  end
  local host = if parts.host:find(":", 1, true) ~= nil then "[" .. parts.host .. "]" else parts.host end
  local port = parts.port
  local default = if parts.scheme == "http" then 80 else 443 end
  if port == nil or port == default then return parts.scheme .. "://" .. host, "" end
  return parts.scheme .. "://" .. host .. ":" .. tostring(port), ""
end

--- A new random text: 24 bytes as base64url.
local function random_text(): string
  return Codec.base64url(assert(Rand.entropy(24)))
end

function Serve.build(options: Serve.Options): Serve.Built
  local hub = Sse.new_hub{ replay = Serve.KEPT, queue = Serve.KEPT, max_event_bytes = Serve.MAX_EVENT }
  local sid = options.sid or random_text()
  -- Cookies of a host do not part by port, so the port names this server's cookie:
  -- two servers on one machine keep apart, and one does not take the other's sid.
  local cookie = "agent_serve_" .. tostring(options.port)
  local origin = "http://127.0.0.1:" .. tostring(options.port)
  local origin_name = "http://localhost:" .. tostring(options.port)
  local public = options.origin
  local hosts: mut {string} = { "127.0.0.1", "localhost" }
  local secure = false
  if public ~= nil then
    local parts = assert(Url.parse(public))
    hosts[#hosts + 1] = parts.host
    secure = parts.scheme == "https"
  end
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

  local function signed_in(req: Web.Request): boolean
    local login = options.login
    if login ~= nil then
      local who = Web.who(req).tailnet
      if who ~= nil and Hash.equal(who.login_name, login) then return true end
    end
    local jar = Cookies.parse(req:header("cookie"))
    local given = jar[cookie]
    return given ~= nil and Hash.equal(given, sid)
  end

  local function guard(inner: Web.Handler): Web.Handler
    return function(req: Web.Request): Web.Response
      if OPEN[req.path] == true or signed_in(req) then return inner(req) end
      return Web.text("this page is for the URL that `cosmic agent serve` printed\n", { status = 401 })
    end
  end

  local function from_page(req: Web.Request): boolean
    if req:header("x-agent-ui") ~= "1" then return false end
    local from = req:header("origin")
    return from ~= nil and (from == origin or from == origin_name or from == public)
  end

  local routes: {Web.Route} = {
    Web.get("/login", function(req: Web.Request): Web.Response
      local query, why = req:query()
      if query == nil then return Web.text(tostring(why) .. "\n", { status = 400 }) end
      local given = Url.query_first(query, "token")
      if given == nil or not Hash.equal(given, options.token) then
        return Web.text("not the token that `cosmic agent serve` printed\n", { status = 403 })
      end
      local res = Web.redirect("/")
      local ok, trouble = Cookies.set(res, cookie, sid, { http_only = true, secure = secure, same_site = "Strict", path = "/" })
      if not ok then return Web.text(tostring(trouble) .. "\n", { status = 500 }) end
      return res
    end),
    Web.get("/", function(_req: Web.Request): Web.Response
      return asset(INDEX, "text/html; charset=utf-8")
    end),
    Web.get("/app.js", function(_req: Web.Request): Web.Response
      return asset(SCRIPT, "text/javascript; charset=utf-8")
    end),
    Web.get("/app.css", function(_req: Web.Request): Web.Response
      return asset(STYLE, "text/css; charset=utf-8")
    end),
    Web.get("/sw.js", function(_req: Web.Request): Web.Response
      return asset(WORKER, "text/javascript; charset=utf-8")
    end),
    Web.get("/manifest.webmanifest", function(_req: Web.Request): Web.Response
      return asset(MANIFEST, "application/manifest+json")
    end),
    Web.get("/icon.svg", function(_req: Web.Request): Web.Response
      return asset(ICON, "image/svg+xml")
    end),
    Web.get("/sessions", function(_req: Web.Request): Web.Response
      local list, why = options.library.list()
      if list == nil then return Web.text("the sessions: " .. why .. "\n", { status = 500 }) end
      local out: mut {Json.Value} = {}
      for i, one in ipairs(list) do
        out[i] = { id = one.id, started = one.started, model = one.model, messages = one.messages,
          first = one.first, cost = one.cost, context = one.context }
      end
      return Web.json(Json.array(out), { headers = { ["cache-control"] = "no-store" } })
    end),
    Web.get("/sessions/:id", function(req: Web.Request): Web.Response
      local given = req.params["id"] or ""
      local id = if given:match("^%d+$") then math.tointeger(tonumber(given)) else nil end
      if id == nil then
        return Web.text("a session's id is a number\n", { status = 404 })
      end
      local loaded, why = options.library.load(id)
      if loaded == nil then return Web.text(why .. "\n", { status = 404 }) end
      return Web.json({ id = id, model = loaded.model, ended = loaded.ended, messages = Json.array(loaded.messages) },
        { headers = { ["cache-control"] = "no-store" } })
    end),
    Web.get("/settings", function(_req: Web.Request): Web.Response
      local set, why = options.library.settings()
      if set == nil then return Web.text("the settings: " .. why .. "\n", { status = 500 }) end
      local names: mut {string} = {}
      for name in pairs(Settings.NAMES) do names[#names + 1] = name end
      table.sort(names)
      local out: mut {Json.Value} = {}
      for _, name in ipairs(names) do
        out[#out + 1] = { name = name, about = Settings.NAMES[name] or "", set = set[name] == true }
      end
      local started = options.started
      return Web.json({ settings = Json.array(out), started = started == nil or started() },
        { headers = { ["cache-control"] = "no-store" } })
    end),
    Web.post("/settings", function(req: Web.Request): Web.Response
      if not from_page(req) then
        return Web.text("a setting comes from the page\n", { status = 403 })
      end
      local body, why = req:text()
      if body == nil then return Web.text(tostring(why) .. "\n", { status = 400 }) end
      if #body > Settings.MAX_VALUE * 2 then
        return Web.text("that setting is too long\n", { status = 413 })
      end
      local given, bad = Json.decode_object(body)
      if given == nil then
        return Web.text("not a JSON object: " .. tostring(bad) .. "\n", { status = 400 })
      end
      local name, value = given["name"], given["value"]
      if not name is string or Settings.NAMES[name] == nil then
        return Web.text("name is a setting's name\n", { status = 400 })
      end
      if value ~= nil and value ~= Json.null and not value is string then
        return Web.text("value is text, or null to let it go\n", { status = 400 })
      end
      local ok, trouble = options.library.set(name, if value is string then value else nil end)
      if not ok then return Web.text(trouble .. "\n", { status = 400 }) end
      local changed = options.changed
      if changed ~= nil then changed() end
      return Web.empty(204)
    end),
    Web.get("/events", function(req: Web.Request): Web.Response
      local after = Sse.last_event_id(req)
      -- A page that loads fresh is given all that is kept, and joins the hub
      -- in the same step, so that nothing is between.
      local initial: {Sse.Event} = {}
      if after == nil then
        local copy: mut {Sse.Event} = {}
        for i, ev in ipairs(kept) do copy[i] = ev end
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
      if #body > MAX_COMMAND then
        return Web.text("that command is too long\n", { status = 413 })
      end
      local command, bad = Json.decode_object(body)
      if command == nil then
        return Web.text("not a JSON object: " .. tostring(bad) .. "\n", { status = 400 })
      end
      local kind, text = command["type"], command["text"]
      if not kind is string or Serve.COMMANDS[kind] == nil then
        return Web.text("type is prompt, steer, follow_up, abort or resume\n", { status = 400 })
      end
      local line: string?
      if Serve.COMMANDS[kind] == true then
        if not text is string then return Web.text(kind .. " takes text\n", { status = 400 }) end
        if text:match("^%s*$") then return Web.text(kind .. " takes text\n", { status = 400 }) end
        line = Json.encode({ type = kind, text = text })
      else
        line = Json.encode({ type = kind })
      end
      local ok, trouble = options.send(assert(line))
      if not ok then
        return Web.text("the session: " .. trouble .. "\n", { status = 503 })
      end
      return Web.empty(204)
    end),
  }

  local middleware: mut {Web.Middleware} = { Headers.middleware{ csp = Csp.htmx_default(), referrer_policy = "no-referrer" } }
  if options.login ~= nil then
    -- Who asked, from the daemon's headers at the socket alone; elsewhere nobody, and the token as before.
    middleware[#middleware + 1] = Web.tailnet{ socket = assert(options.socket, "a login comes with a socket"),
      required = false, whois = options.whois }
  end
  middleware[#middleware + 1] = guard
  local app = Web.app{
    routes = routes,
    middleware = middleware,
    trusted_hosts = hosts,
    hubs = { hub },
  }

  return {
    app = app,
    feed = function(line: string)
      if line:match("^%s*$") then return end
      publish(if #line > Serve.MAX_EVENT then stub(line) else line end)
    end,
    finish = function(why: string)
      if ended then return end
      ended = true
      local text, _ = Json.encode({ type = "exit", why = why })
      publish(text or '{"type":"exit"}')
    end,
    kept = function(): integer return #kept end,
    watchers = function(): integer return hub:subscribers(TOPIC) end,
  }
end

function Serve.main(setup: Serve.Setup): integer
  local command, port, say, origin, socket = setup.command, setup.port, setup.say, setup.origin, setup.socket
  local token = random_text()
  local child: Child.Handle? = nil
  local over = false
  local guard, _ = Signal.guard()
  local code = 0
  local signalled: integer? = nil
  local server: Net.Server? = nil
  local made: Serve.Built? = nil
  -- Whether a turn is in progress: from a command the page sends to the child's `end`.
  local busy = false

  --- The `type` of a JSON line, or "".
  local function kind_of(line: string): string
    local object, _ = Json.decode_object(line)
    local kind = if object ~= nil then object["type"] else nil end
    return if kind is string then kind else "" end
  end

  --- The pump of the child's lines to `built`, until it ends; then the server goes too.
  local function pump(running: Child.Handle, at: Net.Server, built: Serve.Built)
    local lines = Stream.lines(assert(running.stdout_stream), Serve.MAX_EVENT * 4)
    for line in lines:each() do
      built.feed(line)
      if line:find('"end"', 1, true) ~= nil and kind_of(line) == "end" then busy = false end
    end
    over = true
    -- A line past the most `lines` holds ends the read with the rest unread, and a
    -- child left writing to a pipe nobody reads never ends: stop it first.
    local cut = lines:failure()
    if cut ~= "" then local _, _ = running:stop() end
    local result = running:wait()
    if signalled ~= nil then return end
    local ended = if result ~= nil then ("the rpc process ended, code " .. tostring(result.code)) else "the rpc process ended" end
    built.finish(if cut ~= "" then ("its output stopped: " .. cut .. "; " .. ended) else ended end)
    code = if result ~= nil and result.code ~= nil and cut == "" then result.code else 1 end
    -- The page reads the exit event before the server goes.
    local _, _ = Clock.sleep(Serve.LINGER_NS)
    at:stop()
  end

  --- Starts the child where it is not running and the session is ready: true, or false and why not.
  local function begin(): boolean, string
    if child ~= nil then return true, "" end
    local at = server
    if at == nil or not setup.ready() then return false, "" end
    local started, why = Child.start(command, { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
    if started == nil then return false, tostring(why) end
    child = started
    local built = assert(made)
    Poll.spawn(function() pump(started, at, built) end)
    return true, ""
  end

  local built = Serve.build{
    token = token,
    port = port,
    library = setup.library,
    origin = origin,
    login = setup.login,
    socket = socket,
    sid = setup.sid,
    started = function(): boolean return child ~= nil end,
    changed = function()
      local ok, why = begin()
      if not ok and why ~= "" then say("serve: the session did not start: " .. why) end
    end,
    send = function(line: string): boolean, string
      local running = child
      if running == nil then return false, "it has not started: set the API key under Settings" end
      if over then return false, "its process ended" end
      local ok, trouble = assert(running.stdin_stream):write(line .. "\n")
      if ok == nil then return false, tostring(trouble) end
      if kind_of(line) ~= "abort" then busy = true end
      return true, ""
    end,
  }
  made = built
  local failed = ""
  local listener = Net.tcp(setup.bind or "127.0.0.1", port)
  if socket ~= nil then
    -- A socket left by a server that ended is in the way of the bind; anything else at the path stays.
    local old = Fs.status(socket)
    if old ~= nil and old.stat ~= nil and old.stat.kind == "socket" then
      local _, _ = Fs.remove(socket)
    end
    listener = Net.unix(socket)
  end
  local served, trouble = Web.serve(built.app, {
    listeners = { listener },
    on_ready = function(_addresses: {Net.Address}, at: Net.Server)
      server = at
      if socket ~= nil then
        local held, why = Fs.chmod(socket, 384) -- 0600
        if held == nil then
          failed = "the socket: " .. tostring(why)
          at:stop()
          return
        end
      end
      local ok, why = begin()
      if not ok and why ~= "" then
        failed = why
        at:stop()
        return
      end
      local url = (origin or ("http://127.0.0.1:" .. tostring(port))) .. "/login?token=" .. token
      if setup.login ~= nil then url = assert(origin) .. " (as " .. setup.login .. ")" end
      if ok then
        say("serve: open " .. url)
      else
        say("serve: open " .. url .. " and set the API key under Settings: the session starts then")
      end
      local opener = setup.open
      if opener ~= nil and setup.login == nil then
        local link = url
        -- A page open before a restart reconnects in about a second (the events' retry), and is
        -- still signed in where the sid is kept: then there is no tab to open.
        Poll.spawn(function()
          local _, _ = Clock.sleep(Serve.OPEN_WAIT_NS)
          if not over and built.watchers() == 0 then opener(link) end
        end)
      end
      if guard ~= nil then
        Poll.spawn(function()
          local taken, _ = guard:wait()
          if taken ~= nil then
            signalled = taken
            -- A signal during a turn (the agent's own restart, say) waits for the turn to end, so
            -- its last reply is kept, and the next run goes on with the session.
            if busy and not over then
              say("serve: a signal came during a turn; the server stops when the turn ends")
              if not Serve.drain(function(): boolean return busy and not over end, Serve.DRAIN_NS) then
                say("serve: the turn did not end in time; stopping anyway")
              end
            end
            at:stop()
          end
        end)
      end
    end,
  })
  over = true
  local running = child
  if running ~= nil then
    local stdin = running.stdin_stream
    if stdin ~= nil then local _, _ = stdin:close() end
    local _, _ = running:close()
  end
  if guard ~= nil then local _, _ = guard:release() end
  if failed ~= "" then
    say("serve: the session did not start: " .. failed)
    return 2
  end
  if served == nil then
    say("serve: " .. tostring(trouble))
    return 2
  end
  local signo = signalled
  if signo ~= nil then return 128 + signo end
  return code
end

return Serve
