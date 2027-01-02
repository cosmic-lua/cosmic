--- Git's smart HTTP, for [`cosmic.git`]: the lines both sides write, the refs a remote lists, and a push.

local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local GitNames = require("internal.cosmic.git_names")
local type GitTypes = require("internal.cosmic.git_types")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local record GitRemote
  --- What a remote's `git-receive-pack` or `git-upload-pack` advertises.
  record Advertisement
    --- Each ref's oid, by full name.
    refs: {string:string}
    --- Objects the remote holds through its alternates (`.have` lines).
    haves: {string}
    --- The capabilities, by name (`report-status`, `atomic`).
    caps: {string:boolean}
    --- What each symbolic ref the remote names (`symref=HEAD:refs/heads/main`) points at.
    symrefs: {string:string}
    --- The commits a shallow remote's history is cut at (`shallow` lines),
    --- which an upload-pack alone may send.
    shallow: {string}
  end

  --- One smart-HTTP conversation with a remote: what each request of
  --- `push`, [`Git.remote_refs`] and `fetch` shares.
  record Remote
    url: string
    --- `url` less trailing slashes.
    base: string
    headers: {string:string}
    timeout_ns: integer
    classical?: boolean
    --- The replies still to serve, as [`Http.Options.script`]: each
    --- request takes the first.
    mut script?: {string}
    sent?: mut {string}
    --- The clause that ends a redirect's refusal: "push to that URL".
    redirected: string
    carrier?: GitTypes.Carrier
  end

  --- A remote's reply to one request.
  record RemoteReply
    status: integer
    --- The reply, or "" where it was staged in `file`.
    body: string
    headers: {string:string}
    --- For a staged reply, the unnamed file holding its `size` bytes. The caller must close it.
    file?: integer
    size: integer
  end
end

--- The most bytes one pkt-line may hold, its 4 length digits too.
local MAX_PKT <const> = 65520
--- The most bytes of a reply `push` reads: a remote's refs can be many.
local MAX_REPLY <const> = 1 << 26

--- Returns `line` as a pkt-line, prefixed with its 4-digit hex length (including those 4 bytes).
function GitRemote.pkt(line: string): string
  return ("%04x"):format(#line + 4) .. line
end

--- Parses pkt-lines from `data`, stripping each trailing newline and representing a flush as "". `what` labels the
--- data in failures. Fails on an empty pkt-line ("0004"), which git never sends.
local function pkt_lines(data: string, what: string): ({string}) | (nil, Failure)
  local out: mut {string} = {}
  local at = 1
  while at <= #data do
    local digits = data:sub(at, at + 3)
    local n = if digits:find("^%x%x%x%x$") ~= nil then math.tointeger(tonumber(digits, 16)) else nil end
    if n == nil or (n ~= 0 and n <= 4) or n > MAX_PKT or at + math.max(n, 4) - 1 > #data then
      return refuse(what .. " is not pkt-lines at byte " .. tostring(at))
    end
    if n == 0 then
      out[#out + 1] = ""
      at = at + 4
    else
      out[#out + 1] = (data:sub(at + 4, at + n - 1):gsub("\n$", ""))
      at = at + n
    end
  end
  return out
end

local function parse_advertisement(body: string, url: string, service?: string): (GitRemote.Advertisement) | (nil, Failure)
  service = service or "git-receive-pack"
  local lines, trouble = pkt_lines(body, url .. "'s refs")
  if lines == nil then return nil, trouble end
  if lines[1] ~= "# service=" .. service or lines[2] ~= "" then
    return refuse(url .. " sent no " .. service .. " advertisement")
  end
  local refs: mut {string:string} = {}
  local haves: mut {string} = {}
  local caps: mut {string:boolean} = {}
  local symrefs: mut {string:string} = {}
  local shallow: mut {string} = {}
  for i = 3, #lines do
    local line = lines[i]!
    if line == "" then break end
    if i == 3 then
      local nul = line:find("\0", 1, true)
      if nul == nil then return refuse(url .. "'s first ref lists no capabilities") end
      for cap in line:sub(nul + 1):gmatch("%S+") do
        caps[(cap:gsub("=.*", ""))] = true
        local from, to = cap:match("^symref=([^:]+):(.+)$")
        if from ~= nil and to ~= nil then symrefs[from] = to end
      end
      line = line:sub(1, nul - 1)
    end
    local oid, name = line:match("^(%x+) (.+)$")
    local cut = line:match("^shallow (%x+)$")
    if line:find("^shallow ") ~= nil and service ~= "git-upload-pack" then
      -- A pushed pack is cut against the haves' full history, which a shallow remote lacks.
      return refuse(url .. " is a shallow repository")
    elseif cut ~= nil and GitNames.is_oid(cut) then
      shallow[#shallow + 1] = cut
    elseif oid == nil or name == nil or not GitNames.is_oid(oid) then
      return refuse(url .. " sent a malformed ref line: " .. line:sub(1, 100))
    elseif name == ".have" then
      haves[#haves + 1] = oid
    elseif name ~= "capabilities^{}" then
      refs[name] = oid
    end
  end
  return { refs = refs, haves = haves, caps = caps, symrefs = symrefs, shallow = shallow }
end

--- Formats `n` bytes in the largest unit that divides it evenly, such as "2 GiB" or "512 KiB".
function GitRemote.size_text(n: integer): string
  local units: {string} = { "KiB", "MiB", "GiB" }
  for i = #units, 1, -1 do
    local shift = 10 * i
    if n >= (1 << shift) and n % (1 << shift) == 0 then
      return tostring(n >> shift) .. " " .. units[i]!
    end
  end
  return String.counted(n, "byte")
end

--- Options shared by `push`, [`Git.remote_refs`] and `fetch`.
local interface RemoteOptions
  headers?: {string:string}
  timeout_ns: integer
  classical?: boolean
  script?: {string}
  sent?: mut {string}
  carrier?: GitTypes.Carrier
end

--- Creates a remote conversation for `url`. Fails if `url` contains credentials; pass them in `opts.headers` so no
--- error includes them.
function GitRemote.of(url: string, opts: RemoteOptions, redirected: string): (GitRemote.Remote) | (nil, Failure)
  local scheme, userinfo, rest = url:match("^(%a[%w+.-]*://)([^/@]*)@(.*)$")
  if scheme ~= nil and userinfo ~= nil and rest ~= nil then
    return refuse(scheme .. rest .. " has credentials in its URL; send them in opts.headers")
  end
  local headers: mut {string:string} = {}
  local named = false
  for k, v in pairs(opts.headers or {}) do
    headers[k] = v
    named = named or k:lower() == "user-agent"
  end
  if not named then headers["User-Agent"] = "git/cosmic" end
  return {
    url = url, base = (url:gsub("/+$", "")), headers = headers, timeout_ns = opts.timeout_ns,
    classical = opts.classical, script = opts.script, sent = opts.sent, redirected = redirected,
    carrier = opts.carrier,
  }
end

--- Creates and immediately unlinks a new file in `dir`, returning its file descriptor. Nothing remains on disk when
--- it closes, however the process stops. Its name starts with `tmp_` so `git gc` removes it from a pack directory if
--- the unlink fails.
local function unnamed_file(dir: string): (integer) | (nil, Failure)
  local token, rtrouble = Rand.entropy(8)
  if token == nil then return nil, Failure.new("git: " .. tostring(rtrouble)) end
  local path = dir .. "/tmp_reply_" .. Codec.hex(token)
  local fd, _, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x180)
  if fd == nil then return nil, Failure.system(errno, path) end
  local unlinked, _, uerrno = sys.unlink(path)
  if not unlinked then
    local _, _ = sys.close(fd)
    return nil, Failure.system(uerrno, path)
  end
  return fd
end

--- Sends one request to `path` under `r` and reads up to `most` bytes of the reply. Sends a POST of `body` with
--- `content_type` if given, or a GET otherwise, and records what it wrote in `r.sent`. Fails on redirects instead of
--- following them, because a redirect that turns a POST into a GET would not push. If `stage` is a directory, streams
--- the reply into an unnamed file there and returns it as `file`, without holding the reply in memory. Creates the
--- file before sending the request, so a failure to create it sends nothing.
function GitRemote.exchange(r: GitRemote.Remote, path: string, most: integer, body?: string, content_type?: string, accept?: string,
                            stage?: string): (GitRemote.RemoteReply) | (nil, Failure)
  local Http = require("cosmic.http")
  local target = r.base .. path
  local staged: integer? = nil
  if stage ~= nil then
    local fd, strouble = unnamed_file(stage)
    if fd == nil then return nil, strouble end
    staged = fd
  end
  -- Closes the file however the block ends, including on a raise (such as out of memory while reading back a large
  -- reply).
  local _ <close> = Defer.new(function()
    local fd = staged
    staged = nil
    if fd ~= nil then local _, _ = sys.close(fd) end
  end)
  local headers: mut {string:string} = {}
  for k, v in pairs(r.headers) do
    headers[k] = v
  end
  if content_type ~= nil then headers["Content-Type"] = content_type end
  if accept ~= nil then headers["Accept"] = accept end
  local script = r.script
  if script ~= nil then r.script = { table.unpack(script, 2) } end
  local response, trouble = Http.open(target, {
    method = if body ~= nil then "POST" else nil end, body = body, headers = headers,
    timeout_ns = r.timeout_ns, classical = r.classical, script = script, follow = false,
  })
  if response == nil then return nil, trouble end
  local open = true
  local _ <close> = Defer.new(function()
    if open then
      open = false
      local _, _ = response:close()
    end
  end)
  local parts: mut {string} = {}
  local got = 0
  while true do
    local chunk, rtrouble = response:read(1 << 16)
    if chunk == nil then return nil, rtrouble end
    if chunk == false then break end
    got = got + #chunk
    if got > most then return refuse(target .. " sent more than " .. GitRemote.size_text(most)) end
    local fd = staged
    if fd ~= nil then
      local wrote, wtrouble = Fs.from_fd(fd):write(chunk)
      if not wrote then return nil, Failure.within(wtrouble, "git: a fetch's reply") end
    else
      parts[#parts + 1] = chunk
    end
  end
  local record_to = r.sent
  if record_to ~= nil then
    local wrote = response:sent()
    record_to[#record_to + 1] = wrote
  end
  open = false
  local _, _ = response:close()
  if response.status // 100 == 3 then
    return refuse(target .. " redirects to " .. tostring(response.headers["location"]) .. "; " .. r.redirected)
  end
  -- One part is that part, not a copy of it.
  local whole_body = if #parts == 1 then parts[1]! else table.concat(parts) end
  -- The staged file is the caller's to close from here.
  local file = staged
  staged = nil
  return { status = response.status, body = whole_body, headers = response.headers, file = file, size = got }
end

--- Fetches the remote's refs for `service` (git-receive-pack or git-upload-pack) in its first request. Fails on 401,
--- 403 or 404 (which GitHub returns for a repository the credentials cannot see), on any other non-200 status, or if
--- the server does not speak smart-HTTP.
function GitRemote.advertisement(r: GitRemote.Remote, service: string): (GitRemote.Advertisement) | (nil, Failure)
  local carrier = r.carrier
  if carrier ~= nil then
    local told, why = carrier:refs()
    if told == nil then return nil, why end
    for name, oid in pairs(told.refs) do
      if not GitNames.is_oid(oid) then return refuse(r.url .. " names no commit for " .. name) end
    end
    local refs: mut {string:string} = {}
    for name, oid in pairs(told.refs) do
      refs[name] = oid
    end
    local symrefs: mut {string:string} = {}
    local head = told.head
    local at_head = if head ~= nil then refs[head] else nil end
    if head ~= nil and at_head ~= nil then
      symrefs["HEAD"] = head
      refs["HEAD"] = at_head
    end
    return { refs = refs, haves = {}, caps = { ["report-status"] = true, shallow = true, ["allow-any-sha1-in-want"] = true },
      symrefs = symrefs, shallow = {} }
  end
  local got, trouble = GitRemote.exchange(r, "/info/refs?service=" .. service, MAX_REPLY)
  if got == nil then return nil, trouble end
  local status = got.status
  if status == 401 or status == 403 or status == 404 then
    return refuse(r.url .. " refused the credentials, or there is no such repository (status " ..
        tostring(status) .. ")")
  end
  if status ~= 200 then return refuse(r.url .. " answered status " .. tostring(status)) end
  local want = "application/x-" .. service .. "-advertisement"
  local content_type = got.headers["content-type"]
  if (content_type or ""):sub(1, #want) ~= want then
    return refuse(r.url .. " is not a git smart-HTTP server (content-type " .. tostring(content_type) .. ")")
  end
  return parse_advertisement(got.body, r.url, service)
end

--- A push ready to send: the commands to tell the remote and the commits to send.
local record Settled
  remote: GitRemote.Remote
  --- One line for each ref that moves: `<old> <new> <ref>`.
  commands: {string}
  --- The updates of `commands`, with the oid each ref has now.
  moved: {GitTypes.Update}
  --- The commits of `commands`.
  tips: {string}
  --- What the remote holds: the object of each of its refs, and of its alternates.
  there: {string}
end

--- Fetches the refs from the repository at `url` and validates each update in `updates` (with `new` as an oid)
--- against them.
function GitRemote.settle_push(url: string, updates: {GitTypes.Update}, opts: GitTypes.PushOptions): (Settled) | (nil, Failure)
  local r, why_not = GitRemote.of(url, opts, "push to that URL")
  if r == nil then return nil, why_not end
  local ad, atrouble = GitRemote.advertisement(r, "git-receive-pack")
  if ad == nil then return nil, atrouble end
  if ad.caps["report-status"] == nil then
    return refuse(url .. " does not offer report-status")
  end
  if #updates > 1 and ad.caps["atomic"] == nil then
    return refuse(url .. " does not offer atomic, so it could set some refs and not others; push one at a time")
  end
  local commands: mut {string} = {}
  local moved: mut {GitTypes.Update} = {}
  local tips: mut {string} = {}
  local named: mut {string:boolean} = {}
  for _, u in ipairs(updates) do
    if u.ref:find("^refs/") == nil or not GitNames.valid_ref(u.ref) then
      return refuse("not a full ref name: " .. u.ref)
    end
    if named[u.ref] ~= nil then return refuse(u.ref .. " is in the updates twice") end
    named[u.ref] = true
    local there = ad.refs[u.ref]
    if there ~= u.old and there ~= u.new then
      if there == nil then
        return refuse(u.ref .. " is not on " .. url .. ", and the update expects " .. u.old!)
      elseif u.old == nil then
        return refuse(u.ref .. " is on " .. url .. " already, at " .. there)
      end
      return refuse(u.ref .. " is at " .. there .. " on " .. url .. ", not " .. u.old)
    end
    if there ~= u.new then
      commands[#commands + 1] = (there or GitNames.ZERO_OID) .. " " .. u.new .. " " .. u.ref
      moved[#moved + 1] = { ref = u.ref, new = u.new, old = there }
      tips[#tips + 1] = u.new
    end
  end
  local held: mut {string} = {}
  for _, oid in pairs(ad.refs) do
    held[#held + 1] = oid
  end
  table.move(ad.haves, 1, #ad.haves, #held + 1, held)
  return { remote = r, commands = commands, moved = moved, tips = tips, there = held }
end

--- Sends the push `settled` to the repository at `url` with the pack parts `data`.
function GitRemote.send_push(url: string, settled: Settled, data: {string}): (true) | (nil, Failure)
  local commands = settled.commands
  local caps = "report-status agent=git/cosmic"
  if #commands > 1 then
    caps = "report-status atomic agent=git/cosmic"
  end
  local request: mut {string} = { GitRemote.pkt(commands[1]! .. "\0" .. caps) }
  for i = 2, #commands do
    request[#request + 1] = GitRemote.pkt(commands[i]!)
  end
  request[#request + 1] = "0000"
  table.move(data, 1, #data, #request + 1, request)
  local sent, strouble = GitRemote.exchange(settled.remote, "/git-receive-pack", MAX_REPLY, table.concat(request),
    "application/x-git-receive-pack-request", "application/x-git-receive-pack-result")
  if sent == nil then return nil, strouble end
  if sent.status ~= 200 then
    return refuse(url .. " answered the push with status " .. tostring(sent.status))
  end
  local report, rtrouble = pkt_lines(sent.body, url .. "'s report")
  if report == nil then return nil, rtrouble end
  if report[1] ~= "unpack ok" then
    return refuse(url .. " could not unpack the push: " .. (report[1] or "no report"))
  end
  local done: mut {string:boolean} = {}
  local refused: mut {string} = {}
  for i = 2, #report do
    local line = report[i]!
    if line == "" then break end
    local ok_ref = line:match("^ok (.+)$")
    local ng_ref, why = line:match("^ng (%S+) ?(.*)$")
    if ok_ref ~= nil then
      done[ok_ref] = true
    elseif ng_ref ~= nil then
      refused[#refused + 1] = ng_ref .. " (" .. (if why ~= nil and why ~= "" then why else "no reason given" end) .. ")"
    end
  end
  for _, command in ipairs(commands) do
    local ref = command:sub(83)
    if done[ref] == nil and #refused == 0 then refused[#refused + 1] = ref .. " (no report)" end
  end
  if #refused > 0 then return refuse(url .. " refused " .. table.concat(refused, ", ")) end
  return true
end

return GitRemote
