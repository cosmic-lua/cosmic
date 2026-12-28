--- `cosmic tailscale` talks to the machine's own Tailscale node from the command line through [`cosmic.tailscale`],
--- without a `tailscale` binary.
---
--- `cosmic tailscale status` prints this node and each peer, one line each. Each line shows the node's first address,
--- MagicDNS name, owner (or tags, for a tagged node), OS, and how traffic reaches it. If the node is not running,
--- `status` prints its state first and exits 1, as `tailscale status` does.
---
--- `cosmic tailscale whois <address>` prints the node a tailnet address belongs to, the user it acts for, and the
--- capabilities the tailnet policy grants it on this node, one line each. `whois` exits 1 if no node has the
--- address. Both `whois` and `ping` also take a node's name (its MagicDNS name, that name's first label, or its host
--- name), which `status` resolves to the node's first address.
---
--- `cosmic tailscale cert [domain]` fetches the certificate and key for one of the node's names
--- ([`Status.cert_domains`], the first by default). It writes them to `<domain>.crt` and `<domain>.key`, as
--- `tailscale cert` does, or to `--cert-file` and `--key-file`. Use `-` for standard output; if both go to standard
--- output, the key comes first. The key file gets mode 0600. Each file is written to `<file>.new` and renamed into
--- place once both succeed, so a failed write leaves the old pair intact. `--min-validity
--- <duration>` (`30d`, `12h`) has the daemon renew first a certificate
--- that expires sooner.
---
--- `cosmic tailscale ping <address>` prints the round-trip time to a peer over the tailnet and the path the reply
--- took. `--kind` chooses the ping type (`disco`, `ICMP`, `TSMP` or `peerapi`).
---
--- `cosmic tailscale file` sends and receives files with Taildrop. `file targets` lists the nodes a file can go to.
--- `file send <file|->
--- <target>` sends one, streamed, to a target named by its MagicDNS name,
--- the name's first label, its host name, an address or its stable id. It uses the file's own name or `--name`.
--- Standard input requires `--name` and is read in full first, because a send must state its size before its bytes.
--- `file list` lists the waiting files sent to this node, with their sizes. `file get <dir>` writes each file into
--- `<dir>` through a temporary file renamed into place, prints the path it wrote, and removes the file from the
--- daemon (`--keep` leaves it waiting). If a file's name already exists, `file get` skips it, leaves it waiting, and
--- exits 1. Pass `--conflict overwrite` to replace it, or `--conflict rename` to write `name (1).ext`. `--wait` waits
--- for a file when none is waiting.
---
--- `cosmic tailscale proxy`, `browse`, `run`, `connect` and `forward` do not use a daemon. They join a tailnet as
--- their own node ([`cmd/cosmic/tailnet.tl`], loaded only for them).
---
--- `--json` prints the result of `status`, `whois` or `ping` as a JSON object with the fields of
--- [`cosmic.tailscale`]'s record. For `file targets` and `file list`, it prints one JSON object per line. `--socket
--- <path>` names the daemon's socket, where it is not where
--- [`Tailscale.connect`] looks. Subcommands that do not use a daemon accept neither flag.
---
--- Each node chooses its own names, OS and tags, so text output and error messages write control bytes, C1 controls,
--- bidi and other invisible format characters ([`bare.spoofing`]), and non-UTF-8 bytes as `\xHH`. `--json` writes
--- each of those characters as a `\uXXXX` escape.
---
--- Like `cosmic json`, it prints no summary. Exit codes:
---
--- - `0`: success.
--- - `1`: the node is not running, no node has the given address or name, the node has no name for a certificate, or
---   a waiting file collides with an existing name.
--- - `2`: invalid command line.
--- - `5`: the daemon could not be reached or refused the request, or a read or write failed.
---
--- Subcommands that do not use a daemon exit as [`cmd.cosmic.help.tailscale`] describes. Errors go to standard error
--- as `cosmic: tailscale: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.tailscale")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local PageOnly = require("cmd.cosmic.page_only")
local Stream = require("cosmic.stream")
local Tailscale = require("cosmic.tailscale")
local Time = require("cosmic.time")
local bare = require("internal.build.bare")
local plural = require("internal.build.plural")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic tailscale` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- A file `open` returns: its bytes as they are read, and how many.
  record Opened
    reader: Stream.Reader
    size: integer
  end
  --- Where `run` writes and which daemon it connects to, so tests can replace them.
  record Io is bare.Io
    --- Writes a file whole with a mode: [`Fs.write`].
    write: function(path: string, data: string, mode: integer): boolean, string
    --- Renames a file over another: [`Fs.rename`].
    rename: function(from: string, to: string): boolean, string
    --- Opens a file for sending and returns its reader and size ([`Stream.open`] and [`Fs.stat`]). Refuses
    --- directories.
    open: function(path: string): verb.Opened?, string
    --- Standard input: [`bare.stdin`].
    stdin: bare.Stdin
    --- Creates a file through a temporary neighbor, renamed into place on `close` ([`Stream.create`]).
    create: function(path: string): Stream.Writer?, string
    --- Reports whether `path` exists, using [`Fs.status`].
    exists: function(path: string): boolean?, string
    --- Reports whether `path` is a directory.
    is_dir: function(path: string): boolean
    --- Connects to the daemon ([`Tailscale.connect`]).
    connect: function(opts: Tailscale.Daemon): Tailscale.Client?, string
    --- Runs a command that does not use a daemon (`proxy`, `run`) and returns its exit code.
    join: function(read: verb_spec.Read): integer
  end
end

--- Reports `why` to `complain`, followed by the usage line for the named subcommand (outermost first).
local function refuse(complain: function(line: string), why: string, ...: string): integer
  return Flags.refuser(Verb, "cosmic tailscale", complain)(why, ...)
end

local KINDS <const>: {string: Tailscale.PingKind} = {
  disco = "disco", ICMP = "ICMP", TSMP = "TSMP", peerapi = "peerapi",
}

--- A day of 24 hours, in nanoseconds.
local DAY_NS <const> = 86400 * 1000000000

--- Mode 0600: a key file only its owner reads.
local OWNER_ONLY <const> = 0x180
--- Mode 0644: a certificate chain anyone reads.
local READABLE <const> = 0x1a4

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  write = function(path: string, data: string, mode: integer): boolean, string
    local wrote, why = Fs.write(path, data, mode)
    if not wrote then return false, tostring(why) end
    return true, ""
  end,
  rename = function(from: string, to: string): boolean, string
    local moved, why = Fs.rename(from, to)
    if not moved then return false, tostring(why) end
    return true, ""
  end,
  open = function(path: string): verb.Opened?, string
    local st, why = Fs.stat(path)
    if st == nil then return nil, tostring(why) end
    if st.kind ~= "file" then return nil, path .. ": not a file" end
    local reader, trouble = Stream.open(path)
    if reader == nil then return nil, tostring(trouble) end
    return { reader = reader, size = st.size }, ""
  end,
  stdin = bare.stdin,
  create = function(path: string): Stream.Writer?, string
    local writer, trouble = Stream.create(path)
    if writer == nil then return nil, tostring(trouble) end
    return writer, ""
  end,
  exists = function(path: string): boolean?, string
    local found, why = Fs.status(path)
    if found == nil then return nil, tostring(why) end
    return found.exists, ""
  end,
  is_dir = function(path: string): boolean
    local st, _ = Fs.stat(path)
    return st ~= nil and st.kind == "dir"
  end,
  connect = function(opts: Tailscale.Daemon): Tailscale.Client?, string
    local client, why = Tailscale.connect(opts)
    if client == nil then return nil, tostring(why) end
    return client, ""
  end,
  -- Loaded lazily: querying the daemon does not need the node's WireGuard and network stack.
  join = function(read: verb_spec.Read): integer return require("cmd.cosmic.tailnet").run(read) end,
}

--- Returns `text` safe to print, with control bytes, C1 controls, bidi and other invisible format characters, and
--- non-UTF-8 bytes escaped as `\xHH` ([`bare.escape`]). Each node chooses its own name, OS and tags, so a peer could
--- otherwise write escape sequences to the terminal.
local function safe(text: string): string
  return bare.escape(text, { strict_utf8 = true })
end

--- Returns `text`, or `-` when `text` is empty, so a column is never blank.
local function shown(text: string): string
  return if text == "" then "-" else text end
end

--- Why a run stops, and the exit code it stops with.
local record Miss
  code: integer
  why: string
end

--- Reports whether `word` looks like an IP address (alone or with a port) as the LocalAPI accepts it: only digits and
--- dots, or containing a colon.
local function numeric(word: string): boolean
  return word:match("^[%d.]+$") ~= nil or word:find(":", 1, true) ~= nil
end

--- Returns the address that `word` names: `word` itself if it is an IP address, or the first address of the peer (or
--- this node) matching its MagicDNS name, that name's first label, or its host name. Returns nil and a [`Miss`]
--- otherwise: [`bare.failed`] if no node matches, or [`bare.undone`] if the daemon cannot be reached.
local function address_of(ts: Tailscale.Client, word: string): string?, Miss
  if numeric(word) then return word, { code = bare.ok, why = "" } end
  local status, why = ts:status()
  if status == nil then
    return nil, { code = bare.undone, why = (tostring(why):gsub("^tailscale: ", "")) }
  end
  local wanted = word:lower():gsub("%.$", "")
  local nodes: mut {Tailscale.Peer} = {}
  local me = status.self
  if me ~= nil then nodes[#nodes + 1] = me end
  for _, peer in ipairs(status.peers) do
    nodes[#nodes + 1] = peer
  end
  for _, node in ipairs(nodes) do
    local name = node.dns_name:lower()
    if name == wanted or name:match("^[^.]*") == wanted or node.host_name:lower() == wanted then
      local first = node.addresses[1]
      if first == nil then
        return nil, { code = bare.failed, why = "the node " .. word .. " has no address" }
      end
      return first, { code = bare.ok, why = "" }
    end
  end
  if status.backend_state ~= "Running" then
    local health = status.health[1]
    return nil, { code = bare.failed, why = "this node is " .. status.backend_state .. ", so it knows no " .. word ..
        (if health ~= nil then ": " .. health else "" end) }
  end
  return nil, { code = bare.failed, why = "no node of the tailnet is named " .. word }
end

--- Encodes `value` as one line of JSON with a trailing newline, escaping each [`bare.spoofing`] character as
--- `\uXXXX`. JSON escapes C0 controls but leaves these characters raw, and a terminal obeys them. The encoder writes
--- valid UTF-8, so each lead byte starts a full character.
local function json_line(value: Json.Value): string
  local text = assert(Json.encode(value)):gsub("[\194-\244][\128-\191]*", function(char: string): string
    local c = assert(utf8.codepoint(char), "the encoder writes valid UTF-8")
    if not bare.spoofing(c) then return char end
    if c < 0x10000 then return ("\\u%04x"):format(c) end
    return ("\\u%04x\\u%04x"):format(0xD7C0 + (c >> 10), 0xDC00 + (c & 0x3FF))
  end)
  return text .. "\n"
end

--- Returns `list` as a JSON array, even when empty.
local function strings(list: {string}): {Json.Value}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(list) do
    out[#out + 1] = item
  end
  return Json.array(out)
end

--- Returns `list` as a JSON array, even when empty.
local function values_of(list: {Json.Value}): {Json.Value}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(list) do
    out[#out + 1] = item
  end
  return Json.array(out)
end

local function user_json(user: Tailscale.User): Json.Value
  local out: mut {string: Json.Value} = {
    id = user.id, login_name = user.login_name, display_name = user.display_name,
  }
  local picture = user.picture_url
  if picture ~= nil then out["picture_url"] = picture end
  return out
end

local function peer_json(peer: Tailscale.Peer): Json.Value
  local out: mut {string: Json.Value} = {
    id = peer.id, host_name = peer.host_name, dns_name = peer.dns_name, os = peer.os, user_id = peer.user_id,
    addresses = strings(peer.addresses), tags = strings(peer.tags), online = peer.online, active = peer.active,
    exit_node = peer.exit_node, exit_node_option = peer.exit_node_option, relay = peer.relay, direct = peer.direct,
  }
  local seen, expiry = peer.last_seen, peer.key_expiry
  if seen ~= nil then out["last_seen"] = seen end
  if expiry ~= nil then out["key_expiry"] = expiry end
  return out
end

--- Returns `lines`, each a list of columns, made [`safe`] and aligned as text. Two spaces separate columns, and the
--- last column is unpadded.
local function aligned(raw: {{string}}): string
  local lines: mut {{string}} = {}
  for _, columns in ipairs(raw) do
    local escaped: mut {string} = {}
    for i, column in ipairs(columns) do
      escaped[i] = safe(column)
    end
    lines[#lines + 1] = escaped
  end
  local widths: mut {integer: integer} = {}
  for _, columns in ipairs(lines) do
    for i, column in ipairs(columns) do
      if i < #columns and #column > (widths[i] or 0) then widths[i] = #column end
    end
  end
  local out: mut {string} = {}
  for _, columns in ipairs(lines) do
    local parts: mut {string} = {}
    for i, column in ipairs(columns) do
      parts[i] = if i < #columns then column .. string.rep(" ", (widths[i] or 0) - #column) else column end
    end
    out[#out + 1] = table.concat(parts, "  ") .. "\n"
  end
  return table.concat(out)
end

--- Returns how traffic reaches `peer`, formatted like `tailscale status` (`-` for an online, idle peer).
local function reached(peer: Tailscale.Peer): string
  if not peer.online then
    local seen = peer.last_seen
    return if seen ~= nil then "offline, last seen " .. seen else "offline" end
  end
  local how: mut {string} = {}
  if peer.active then
    if peer.direct ~= "" then
      how[#how + 1] = "active; direct " .. peer.direct
    elseif peer.relay ~= "" then
      how[#how + 1] = "active; relay " .. string.format("%q", peer.relay)
    else
      how[#how + 1] = "active"
    end
  end
  if peer.exit_node then
    how[#how + 1] = "exit node"
  elseif peer.exit_node_option then
    how[#how + 1] = "offers exit node"
  end
  if #how == 0 then return "-" end
  return table.concat(how, "; ")
end

--- The columns of `peer`'s line.
local function peer_line(status: Tailscale.Status, peer: Tailscale.Peer, state: string): {string}
  local user = status.users[peer.user_id]
  local owner = if #peer.tags > 0 then table.concat(peer.tags, ",")
    elseif user ~= nil then user.login_name
    else "user " .. tostring(peer.user_id) end
  return { peer.addresses[1] or "-", shown(peer.dns_name), owner, shown(peer.os), state }
end

--- Returns `status` as JSON, with `users` keyed by string IDs because JSON object keys are strings.
local function status_json(status: Tailscale.Status): Json.Value
  local users: mut {string: Json.Value} = {}
  for id, user in pairs(status.users) do
    users[tostring(id)] = user_json(user)
  end
  local peers: mut {Json.Value} = {}
  for _, peer in ipairs(status.peers) do
    local value = peer_json(peer)
    peers[#peers + 1] = value
  end
  local out: mut {string: Json.Value} = {
    version = status.version, backend_state = status.backend_state, addresses = strings(status.addresses),
    health = strings(status.health), tailnet = status.tailnet, magic_dns_suffix = status.magic_dns_suffix,
    magic_dns = status.magic_dns, cert_domains = strings(status.cert_domains), peers = Json.array(peers), users = users,
  }
  local auth, me = status.auth_url, status.self
  if auth ~= nil then out["auth_url"] = auth end
  if me ~= nil then out["self"] = peer_json(me) end
  return out
end

--- `cosmic tailscale status`.
local function show_status(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                           parsed: Flags.Parsed): integer
  if #parsed.words > 0 then
    return refuse(complain, "status takes no words", "status")
  end
  local status, why = ts:status()
  if status == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  -- A node that is not running exits 1, as `tailscale status` does, so a
  -- script can tell.
  local running = status.backend_state == "Running"
  if parsed.set["--json"] == true then
    local wrote = bare.written(complain, to.out(json_line(status_json(status))))
    return if wrote ~= bare.ok or running then wrote else bare.failed end
  end
  local text: mut {string} = {}
  local me = status.self
  if me == nil or not running then
    local auth = status.auth_url
    text[#text + 1] = safe(status.backend_state .. (if auth ~= nil then ": log in at " .. auth else "" end)) .. "\n"
  end
  local lines: mut {{string}} = {}
  if me ~= nil then lines[#lines + 1] = peer_line(status, me, "this node") end
  for _, peer in ipairs(status.peers) do
    lines[#lines + 1] = peer_line(status, peer, reached(peer))
  end
  text[#text + 1] = aligned(lines)
  for _, health in ipairs(status.health) do
    text[#text + 1] = "health: " .. safe(health) .. "\n"
  end
  local wrote = bare.written(complain, to.out(table.concat(text)))
  return if wrote ~= bare.ok or running then wrote else bare.failed end
end

--- `cosmic tailscale whois <address>`.
local function show_whois(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                          parsed: Flags.Parsed): integer
  if #parsed.words ~= 1 then
    return refuse(complain, ("whois takes one address, not %d"):format(#parsed.words), "whois")
  end
  local address, unknown = address_of(ts, assert(parsed.words[1]))
  if address == nil then
    complain(unknown.why)
    return unknown.code
  end
  local who, why = ts:whois(address)
  if who == false then
    complain("no node has the address " .. address)
    return bare.failed
  end
  if who == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  if parsed.set["--json"] == true then
    local caps: mut {string: Json.Value} = {}
    for name, values in pairs(who.caps) do
      caps[name] = values_of(values)
    end
    local node: {string: Json.Value} = {
      id = who.node.id, stable_id = who.node.stable_id, name = who.node.name, host_name = who.node.host_name,
      os = who.node.os, user_id = who.node.user_id, addresses = strings(who.node.addresses),
      tags = strings(who.node.tags),
    }
    local value: {string: Json.Value} = { node = node, user = user_json(who.user), tagged = who.tagged, caps = caps,
      own = who.own }
    return bare.written(complain, to.out(json_line(value)))
  end
  local lines: mut {{string}} = {
    { "node", who.node.name .. " (" .. who.node.stable_id .. ")" },
    { "addresses", shown(table.concat(who.node.addresses, " ")) },
  }
  if who.tagged then
    lines[#lines + 1] = { "tags", table.concat(who.node.tags, " ") }
  else
    lines[#lines + 1] = { "user", who.user.login_name .. " (" .. who.user.display_name .. ")" }
  end
  if who.node.os ~= "" then lines[#lines + 1] = { "os", who.node.os } end
  local names: mut {string} = {}
  for name in pairs(who.caps) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local values = assert(who.caps[name])
    lines[#lines + 1] = { "cap", name .. (if #values > 0 then " " .. json_line(values_of(values)):sub(1, -2) else "" end) }
  end
  return bare.written(complain, to.out(aligned(lines)))
end

--- Parses a `--min-validity` duration into nanoseconds (hours, minutes, seconds, and 24-hour days). Returns nil and
--- an error message if `text` is invalid.
local function validity(text: string): integer?, string
  local d, why = Time.parse_duration(text)
  if d == nil then return nil, "--min-validity: " .. tostring(why) end
  if (d.years or 0) ~= 0 or (d.months or 0) ~= 0 then
    return nil, "--min-validity is days, hours, minutes and seconds, not years or months: " .. text
  end
  local days, rest = d.days or 0, d.ns or 0
  if days < 0 or rest < 0 then return nil, "--min-validity cannot be negative: " .. text end
  -- Past what nanoseconds hold, and no certificate lives so long.
  if days > (math.maxinteger - rest) // DAY_NS then
    return nil, "--min-validity is too long: " .. text
  end
  local ns = days * DAY_NS + rest
  if ns < 0 then return nil, "--min-validity cannot be negative: " .. text end
  return ns, ""
end

--- A file `cert` writes: its path ("-": standard output), its bytes and
--- its mode.
local record Output
  path: string
  data: string
  mode: integer
end

--- `cosmic tailscale cert [domain]`.
local function write_cert(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                          parsed: Flags.Parsed): integer
  if #parsed.words > 1 then
    return refuse(complain, ("cert takes at most one domain, not %d"):format(#parsed.words), "cert")
  end
  local min_validity: integer? = nil
  local validity_text = parsed.values["--min-validity"]
  if validity_text ~= nil then
    local ns, refused = validity(validity_text)
    if ns == nil then return refuse(complain, refused, "cert") end
    min_validity = ns
  end
  local cert_file, key_file = parsed.values["--cert-file"], parsed.values["--key-file"]
  if cert_file == "" or key_file == "" then
    return refuse(complain, bare.empty_file, "cert")
  end
  if cert_file ~= nil and cert_file == key_file and cert_file ~= "-" then
    return refuse(complain, "--cert-file and --key-file name the same file, which the key would overwrite", "cert")
  end
  local domain = parsed.words[1]
  if domain ~= nil then
    domain = domain:gsub("%.$", "")
    if domain == "" or domain:match("^[%w.-]+$") == nil then
      return refuse(complain, "no such domain " .. string.format("%q", parsed.words[1]), "cert")
    end
  else
    local status, why = ts:status()
    if status == nil then
      complain((tostring(why):gsub("^tailscale: ", "")))
      return bare.undone
    end
    domain = status.cert_domains[1]
    if domain == nil then
      local auth = status.auth_url
      if status.backend_state ~= "Running" then
        complain("the node is " .. status.backend_state .. (if auth ~= nil then ": log in at " .. auth else "" end) ..
            ", so it has no name to get a certificate for")
      else
        complain("the node has no name to get a certificate for: is HTTPS enabled for the tailnet?")
      end
      return bare.failed
    end
  end
  local name = assert(domain)
  local pair, why = ts:cert(name, { min_validity_ns = min_validity })
  if pair == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  -- Write each file beside its target first, then rename both into place only after both writes succeed. That way a
  -- failed write leaves the existing key and certificate pair intact, never half-updated.
  local chain_file = cert_file or (name .. ".crt")
  local files: {Output} = {
    { path = key_file or (name .. ".key"), data = pair.key, mode = OWNER_ONLY },
    { path = chain_file, data = pair.cert, mode = Fs.output_mode(chain_file) or READABLE },
  }
  local staged: mut {string} = {}
  for _, file in ipairs(files) do
    local path = file.path
    if path ~= "-" then
      local ok, trouble = to.write(path .. ".new", file.data, file.mode)
      if not ok then
        complain(trouble .. "; nothing was written over")
        return bare.undone
      end
      staged[#staged + 1] = path
    end
  end
  for _, path in ipairs(staged) do
    local ok, trouble = to.rename(path .. ".new", path)
    if not ok then
      complain(trouble)
      return bare.undone
    end
  end
  -- The key first, then the chain, where both go to standard output.
  for _, file in ipairs(files) do
    if file.path == "-" and not bare.delivered(complain, to.out(file.data)) then
      return bare.undone
    end
  end
  return bare.ok
end

--- `cosmic tailscale ping <address>`.
local function show_ping(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                         parsed: Flags.Parsed): integer
  if #parsed.words ~= 1 then
    return refuse(complain, ("ping takes one address, not %d"):format(#parsed.words), "ping")
  end
  -- The option's choices, which Flags.parse holds it to, are KINDS' keys.
  local kind = assert(KINDS[parsed.values["--kind"] or "disco"], "--kind takes only its choices")
  local address, unknown = address_of(ts, assert(parsed.words[1]))
  if address == nil then
    complain(unknown.why)
    return unknown.code
  end
  local ping, why = ts:ping(address, kind)
  if ping == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  if parsed.set["--json"] == true then
    local value: mut {string: Json.Value} = { latency_ns = ping.latency_ns }
    local endpoint, region, relay = ping.endpoint, ping.derp_region, ping.peer_relay
    if endpoint ~= nil then value["endpoint"] = endpoint end
    if region ~= nil then value["derp_region"] = region end
    if relay ~= nil then value["peer_relay"] = relay end
    return bare.written(complain, to.out(json_line(value)))
  end
  local via = if ping.endpoint ~= nil then "direct " .. assert(ping.endpoint)
    elseif ping.peer_relay ~= nil then "peer relay " .. assert(ping.peer_relay)
    elseif ping.derp_region ~= nil then "DERP " .. assert(ping.derp_region)
    else "the tailnet" end
  local ms = string.format("%.1fms", ping.latency_ns / 1e6)
  return bare.written(complain, to.out(safe("pong from " .. address .. " via " .. via .. " in " .. ms) .. "\n"))
end

--- Returns the file target matching `word` by stable id, MagicDNS name, that name's first label, host name, or
--- address. Returns nil and an error message if no target matches or more than one does.
local function target_of(targets: {Tailscale.FileTarget}, word: string): Tailscale.FileTarget?, string
  local wanted = word:lower():gsub("%.$", "")
  local found: mut {Tailscale.FileTarget} = {}
  for _, target in ipairs(targets) do
    local node = target.node
    local name = node.name:lower()
    local hit = node.stable_id == word or name == wanted or name:match("^[^.]*") == wanted or
      node.host_name:lower() == wanted
    for _, address in ipairs(node.addresses) do
      if address == word then hit = true end
    end
    if hit then found[#found + 1] = target end
  end
  if #found == 1 then return assert(found[1]), "" end
  if #found > 1 then
    return nil, word .. " names more than one target; name one by its stable id"
  end
  return nil, "no node takes files as " .. word .. " (`cosmic tailscale file targets` lists those that do)"
end

--- `file targets`.
local function file_targets(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                            parsed: Flags.Parsed): integer
  if #parsed.words > 0 then
    return refuse(complain, "file targets takes no words", "file", "targets")
  end
  local targets, why = ts:file_targets()
  if targets == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  if parsed.set["--json"] == true then
    local list: mut {string} = {}
    for _, target in ipairs(targets) do
      local node = target.node
      local value: {string: Json.Value} = {
        stable_id = node.stable_id, name = node.name, host_name = node.host_name, os = node.os,
        addresses = strings(node.addresses), peerapi_url = target.peerapi_url,
      }
      list[#list + 1] = json_line(value)
    end
    return bare.written(complain, to.out(table.concat(list)))
  end
  local lines: mut {{string}} = {}
  for _, target in ipairs(targets) do
    local node = target.node
    lines[#lines + 1] = { shown(node.name), node.stable_id, node.addresses[1] or "-", shown(node.os) }
  end
  return bare.written(complain, to.out(aligned(lines)))
end

--- `file send <file|-> <target>`.
local function file_send(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                         parsed: Flags.Parsed): integer
  if #parsed.words ~= 2 then
    return refuse(complain, "file send takes a file and a target, not " .. plural.count(#parsed.words, "word"), "file", "send")
  end
  local path, word = assert(parsed.words[1]), assert(parsed.words[2])
  if path == "" then
    return refuse(complain, bare.empty_file, "file", "send")
  end
  local name = parsed.values["--name"] or (if path == "-" then nil else path:match("([^/]+)/*$") end)
  if name == nil then
    return refuse(complain, "a file sent from standard input needs --name", "file", "send")
  end
  if not Tailscale.file_name_ok(name) then
    return refuse(complain, "no file may go as " .. string.format("%q", name) ..
        ": a name is one path element, with no control byte or backslash, not ending in .partial or .deleted", "file", "send")
  end
  local body: Stream.Reader
  local size: integer
  if path == "-" then
    local text, why = bare.read_all(to.stdin)
    if text == nil then
      complain(why)
      return bare.refused
    end
    body, size = Stream.from_string(text), #text
  else
    local opened, why = to.open(path)
    if opened == nil then
      complain(why)
      return bare.undone
    end
    body, size = opened.reader, opened.size
  end
  local targets, why = ts:file_targets()
  if targets == nil then
    local _, _ = body:close()
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  local target, unknown = target_of(targets, word)
  if target == nil then
    local _, _ = body:close()
    complain(unknown)
    return bare.failed
  end
  local sent, trouble = ts:send_file(target.node.stable_id, name, body, size)
  local _, _ = body:close()
  if not sent then
    complain((tostring(trouble):gsub("^tailscale: ", "")))
    return bare.undone
  end
  return bare.ok
end

--- `file list`.
local function file_list(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                         parsed: Flags.Parsed): integer
  if #parsed.words > 0 then
    return refuse(complain, "file list takes no words", "file", "list")
  end
  local files, why = ts:waiting_files()
  if files == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  if parsed.set["--json"] == true then
    local list: mut {string} = {}
    for _, file in ipairs(files) do
      local value: {string: Json.Value} = { name = file.name, size = file.size }
      list[#list + 1] = json_line(value)
    end
    return bare.written(complain, to.out(table.concat(list)))
  end
  local lines: mut {{string}} = {}
  for _, file in ipairs(files) do
    lines[#lines + 1] = { tostring(file.size), file.name }
  end
  return bare.written(complain, to.out(aligned(lines)))
end

--- How long `file get --wait` asks the daemon to hold each call.
local WAIT_NS <const> = 3600 * 1000000000

--- Returns `name` with ` (n)` inserted before its extension (for example, `report (1).pdf`), matching
--- `tailscale file get --conflict=rename`.
local function numbered(name: string, n: integer): string
  local stem, extension = name:match("^(.+)(%.[^.]+)$")
  if stem == nil or extension == nil then return name .. " (" .. tostring(n) .. ")" end
  return stem .. " (" .. tostring(n) .. ")" .. extension
end

--- `file get <dir>`.
local function file_get(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                        parsed: Flags.Parsed): integer
  if #parsed.words ~= 1 then
    return refuse(complain, ("file get takes one directory, not %d"):format(#parsed.words), "file", "get")
  end
  local dir = assert(parsed.words[1]):gsub("/+$", "")
  if dir == "" then dir = "/" end
  if not to.is_dir(dir) then
    complain(dir .. ": not a directory")
    return bare.refused
  end
  -- One of the option's choices, which Flags.parse holds it to.
  local conflict = parsed.values["--conflict"] or "skip"
  local files: {Tailscale.WaitingFile}
  while true do
    local asked = Clock.monotonic_ns()
    local got, why = ts:waiting_files({ wait_ns = if parsed.set["--wait"] == true then WAIT_NS else nil end })
    if got == nil then
      complain((tostring(why):gsub("^tailscale: ", "")))
      return bare.undone
    end
    files = got
    if #files > 0 or parsed.set["--wait"] ~= true then break end
    -- If the daemon responds at once, as one that holds no call does, wait a second before asking again.
    if Clock.monotonic_ns() - asked < 1000000000 then
      local _, _ = Clock.sleep(1000000000)
    end
  end
  local code = bare.ok
  local prefix = if dir == "/" then "" else dir end
  for _, file in ipairs(files) do
    local path = prefix .. "/" .. file.name
    local there, unknown = to.exists(path)
    local skip = false
    if there == nil then
      complain(unknown)
      code = bare.undone
      skip = true
    elseif there and conflict == "skip" then
      complain(path .. ": there already, so " .. file.name .. " waits on (--conflict overwrite or rename takes it)")
      code = bare.failed
      skip = true
    elseif there and conflict == "rename" then
      local n = 1
      while true do
        path = prefix .. "/" .. numbered(file.name, n)
        local taken, _ = to.exists(path)
        if taken ~= true then break end
        n = n + 1
      end
    end
    if not skip then
      local reader, why = ts:open_file(file.name)
      local writer: Stream.Writer? = nil
      local trouble = if reader == nil then tostring(why) else "" end
      if reader ~= nil then writer, trouble = to.create(path) end
      local copied: integer? = nil
      if reader ~= nil and reader.size ~= file.size then
        trouble = "the daemon sends " .. plural.count(reader.size, "byte") .. ", not the " .. tostring(file.size) ..
          " it listed"
      elseif reader ~= nil and writer ~= nil then
        local copied_got, trouble_failure = Stream.copy(reader, writer)
        copied, trouble = copied_got, if copied_got == nil then tostring(trouble_failure) else "" end
        if copied ~= nil then
          local closed, lost = writer:close()
          if not closed then copied, trouble = nil, tostring(lost) end
        else
          local _, _ = writer:abort()
        end
      end
      if reader ~= nil then local _, _ = reader:close() end
      if writer ~= nil and copied == nil then local _, _ = writer:abort() end
      if copied == nil then
        complain(file.name .. ": " .. (tostring(trouble):gsub("^tailscale: ", "")))
        code = bare.undone
      else
        if parsed.set["--keep"] ~= true then
          local deleted, lost = ts:delete_file(file.name)
          if not deleted then
            complain(file.name .. ": written to " .. path .. ", but " .. (tostring(lost):gsub("^tailscale: ", "")))
            code = bare.undone
          end
        end
        if not bare.delivered(complain, to.out(prefix .. "/" .. safe(path:sub(#prefix + 2)) .. "\n")) then
          return bare.undone
        end
      end
    end
  end
  return code
end

--- A command line parsed for its subcommand, including the `file` action when the subcommand is `file`.
local record Line
  flags: Flags.Parsed
  command: string
  action: string
end

local FILE_ACTIONS <const>: {string: function(verb.Io, function(string), Tailscale.Client, Flags.Parsed): integer} = {
  targets = file_targets, send = file_send, list = file_list, get = file_get,
}

--- `cosmic tailscale file <targets|send|list|get> ...`: Taildrop.
local function file_action(to: verb.Io, complain: function(line: string), ts: Tailscale.Client,
                           parsed: Line): integer
  return assert(FILE_ACTIONS[parsed.action])(to, complain, ts, parsed.flags)
end

--- Returns the line Flags.dispatch read (`read`), with the subcommand and `file` action from its path.
local function line_of(read: verb_spec.Read): Line
  return { flags = read.line, command = read.path[1] or "", action = read.path[2] or "" }
end

local SUBCOMMANDS <const>: {string: function(verb.Io, function(string), Tailscale.Client, Flags.Parsed): integer} = {
  status = show_status, whois = show_whois, cert = write_cert, ping = show_ping,
}

--- The commands that join a tailnet as a node of their own.
local JOINING <const>: {string: boolean} = {
  proxy = true, browse = true, run = true, connect = true, forward = true, exec = true, machine = true,
}

--- Runs the subcommand Flags.dispatch read (`read`). It asks the daemon, or joins the tailnet for a command in
--- `JOINING`. Returns the exit code as the module's header says: 0 ok, 1 a fault in what it asked about, 2 a refused
--- command line, 5 a daemon that could not be asked or refused, or a failed read or write.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  if JOINING[read.path[1] or ""] == true then return to.join(read) end
  local said = bare.complainer("tailscale", to.err)
  -- A complaint can name a peer or a file it sent.
  local function complain(line: string) said(safe(line)) end
  local line = line_of(read)
  local elsewhere = PageOnly.refused("tailscale", line.command, complain)
  if elsewhere ~= nil then return elsewhere end
  local parsed = line.flags
  local socket = parsed.values["--socket"]
  if socket == "" then
    return refuse(complain, bare.empty_file, line.command, line.action)
  end
  local ts, why = to.connect({ socket = socket })
  if ts == nil then
    complain((tostring(why):gsub("^tailscale: ", "")))
    return bare.undone
  end
  if line.action ~= "" then return file_action(to, complain, ts, line) end
  return assert(SUBCOMMANDS[line.command])(to, complain, ts, parsed)
end

--- `cosmic tailscale <status|whois|cert|ping|file|proxy|...> ...`: returns the exit code, as [`run_read`] says.
--- `argv` is the command line with `tailscale` at slot 1. `io` sets where output goes and which daemon is asked, or
--- uses the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("tailscale", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The slot of the program of a `run` or an `exec` in `argv`; nil for none, and for
--- any other subcommand.
function verb.program_slot(argv: {string}): integer?
  local sub = argv[2]
  if sub ~= "run" and sub ~= "exec" then return nil end
  return assert(assert(assert(Verb.subcommands)[sub]).rest)(argv, 3)
end

--- The `tailscale` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no
--- tree, so it is never stale-checked.
verb.spec = {
  name = "tailscale",
  guide = "more quick tools",
  tests = { "cmd.cosmic.tailscale_test", "cmd.cosmic.tailnet_test", "cmd.cosmic.tailnet_run_test", "cmd.cosmic.tailnet_tool_test",
    "cmd.cosmic.tailnet_launch_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  program_slot = verb.program_slot,
  exits = "`tailscale` prints what the daemon answered, and nothing after; it exits 0 when it answered, 1 when the node is not running, no node has the address or name, the node has no name for a certificate, or a file waits on a name already there, 2 when it refuses its command line, 5 when the daemon could not be asked or refused, or a read or a write failed. Its up, down, logout and serve run only in a terminal of the desktop, and exit 5 elsewhere. Its proxy, browse, forward and machine run until stopped: they exit 0 on a stop, 2 when they refuse the command line, 5 when the node could not join, the port could not be listened at, or the password file could not be read or its group or others may read it, and for browse when no browser is found or a managed policy sets its proxy. Its run exits with the program's status (126 where it cannot be run, 127 where it is not there), its exec with the status of the program of the other machine, 5 where that machine could not be reached or was lost, and connect 0 once the connection ended, 5 where it failed or no node runs.",
  passthrough = "its output is the daemon's answer, or it serves until stopped, so its exit status is the verdict (cmd/cosmic/tailscale_test.tl, cmd/cosmic/tailnet_test.tl)",
}

return verb
