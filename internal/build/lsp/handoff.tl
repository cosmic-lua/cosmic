--- Hands off a `cosmic lsp` session ([`internal.build.lsp.session`]) to the tool that replaces its process when the
--- tree outdates the tool while the editor is connected ([`reboot.recheck`]).
---
--- Because `exec` keeps the process id and standard descriptors, the editor's stream stays on the same pipe. Any
--- bytes already read from it and not yet handled are passed in the handoff's `input`. The handoff also carries the
--- session state: its root, the negotiated encoding, the editor capabilities that responses read (`watch`,
--- `snippets`, `lazy`), whether the user was already told there is no root, and the open documents (each by URI and
--- the text the editor holds). Documents have no version here, because the session keeps none.
---
--- The handoff file (version 1) is `lsp-handoff-<pid>-<nonce>.json` in the build directory of the checkout the tool
--- was built from ([`fresh_tool.checkout`]), which exists regardless of which project the session serves. The file is
--- written with a fresh nonce only after the rebuild succeeds, immediately before `exec` ([`reboot.recheck`]). Its
--- path is passed to the successor in `COSMIC_LSP_HANDOFF`.
---
--- The successor reads that file and removes it as it reads it, so the session is not entered twice. It refuses a
--- file that is missing, has a different version, pid, or nonce, or has a `root` that is not absolute. A file left by
--- a process that died before `exec` holds an editor's unsaved text, so every put, and every take that does not
--- refuse the path, removes stale files: files for this pid other than the named one, files for a process that is
--- gone, and files a day old. A process that was not replaced removes its own file.
---
--- A listening process does not hand off a session. Its editors reconnect to the replacement tool, which is told only
--- that it replaces a listener ([`handoff.listener`]).
---
--- Before loading the server, the command line checks whether the process was handed a session ([`handoff.given`]) or
--- a listener's place.
---
--- @public

local Json = require("cosmic.json")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local Shape = require("cosmic.shape")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")

local record handoff
  --- One open document: the text the editor holds of it.
  record Document
    uri: string
    text: string
  end

  --- What a session leaves its successor.
  record Session
    version: integer
    --- The process id, which the successor shares.
    pid: integer
    --- Binds the file to the exec it was written for; "" in a session not yet handed off ([`handoff.put`] sets it).
    nonce: string
    root: string
    encoding: string
    watch: boolean
    snippets: boolean
    lazy: boolean
    told_outside: boolean
    documents: {Document}
    --- Framed messages already read and not yet handled, to be read before continuing with the stream.
    input: string
  end
end

--- The version of the file's layout.
local VERSION <const> = 1

--- Returns the version a session is written as.
function handoff.version(): integer
  return VERSION
end

local SESSION <const>: Shape.Typed<handoff.Session> = Shape.record_of("handoff.Session")

--- Returns the directory holding handoff files for checkout `home` (which both processes were built from), or nil and
--- an error message if none is available.
local function directory_of(home: string): string?, string
  return build_paths.directory(home)
end

--- Returns the handoff filename for `pid` and `nonce`.
local function name_of(pid: integer, nonce: string): string
  return "lsp-handoff-" .. tostring(pid) .. "-" .. nonce .. ".json"
end

--- Returns the nonce from `path` if `path` is a file that [`handoff.put`] returned to this process or the process it
--- replaced (which shared its pid), or nil otherwise.
local function nonce_of(path: string): string?
  local name = Fs.basename(path)
  local nonce = name:match("^lsp%-handoff%-%d+%-(%x+)%.json$")
  if path:sub(1, 1) ~= "/" or nonce == nil or name ~= name_of(sys.getpid(), nonce) then
    return nil
  end
  return nonce
end

--- Returns the session file path from `COSMIC_LSP_HANDOFF` if it belongs to this process. Returns nil if the variable
--- is unset or names a file from another process that started this one.
function handoff.given(): string?
  local file = Env.read("COSMIC_LSP_HANDOFF")
  if file == nil or nonce_of(file) == nil then return nil end
  return file
end

--- Returns environment entries that tell the replacement tool it is taking the place of a listener replaced for the
--- files of digest `outdated` ([`reboot.outdated`]).
function handoff.listening(outdated: string): {string:string}
  return { COSMIC_LSP_LISTENER = tostring(sys.getpid()) .. ":" .. outdated }
end

--- Returns the digest of the files the listener was replaced for if this process took its place
--- ([`handoff.listening`]), or nil otherwise (even if it inherited the environment of a process that did).
function handoff.listener(): string?
  local pid, outdated = (Env.read("COSMIC_LSP_LISTENER") or ""):match("^(%d+):(.+)$")
  if pid ~= tostring(sys.getpid()) then return nil end
  return outdated
end

--- A day, in seconds: how long a file of a live process may lie before it is taken for one left behind.
local OLD_SECONDS <const> = 24 * 3600

--- Returns a fresh nonce of 16 hex digits from system entropy to bind a file to the single exec it is written for.
--- Returns nil and an error message if system entropy is unavailable.
function handoff.nonce(): string?, string
  local bytes, trouble = Rand.entropy(8)
  if bytes == nil then return nil, tostring(trouble) end
  local out: mut {string} = {}
  for i = 1, #bytes do
    out[#out + 1] = string.format("%02x", bytes:byte(i) or 0)
  end
  return table.concat(out), ""
end

--- Removes stale handoff files in `directory`: files for this pid except `keep` (left by a predecessor that held this
--- pid), files for a process that is gone, and files a day old.
local function sweep(directory: string, keep: string)
  local names, _ = Fs.list(directory)
  if names == nil then return end
  local now = Clock.now_ns() // 1000000000
  for _, name in ipairs(names) do
    local pid_text = name:match("^lsp%-handoff%-(%d+)%-%x+%.json$")
    if pid_text ~= nil and name ~= keep then
      local pid = math.tointeger(tonumber(pid_text)) or 0
      local path = directory .. "/" .. name
      local old = false
      local st, _ = Fs.stat(path)
      if st ~= nil and now - st.mtime > OLD_SECONDS then old = true end
      local gone, _ = Proc.gone(pid)
      if pid == sys.getpid() or old or gone == true then
        local _, _ = Fs.remove(path)
      end
    end
  end
end

--- Writes `session` for this process's successor (built from checkout `home`) under `nonce`, which only that
--- successor is told ([`handoff.take`]), and returns the file's path. Removes stale handoff files first ([`sweep`]).
--- Returns nil and an error message if the file cannot be written; the caller does not replace its process then.
function handoff.put(home: string, nonce: string, session: handoff.Session): string?, string
  local directory, trouble = directory_of(home)
  if directory == nil then return nil, trouble end
  local name = name_of(session.pid, nonce)
  sweep(directory, name)
  local bound: handoff.Session = { version = session.version, pid = session.pid, nonce = nonce, root = session.root,
    encoding = session.encoding, watch = session.watch, snippets = session.snippets, lazy = session.lazy,
    told_outside = session.told_outside, documents = session.documents, input = session.input }
  local text, encode_trouble = Json.encode_any(bound)
  if text == nil then return nil, tostring(encode_trouble) end
  local wrote, why = Fs.write(directory .. "/" .. name, text, 0x180)
  if not wrote then return nil, tostring(why) end
  return directory .. "/" .. name, ""
end

--- Reads and returns the session handed to this process from `file` (the path returned by [`handoff.put`]), removing
--- `file` as it is read. Returns nil and "" if `file` is nil. Removes stale files and any other files for this pid
--- unread ([`sweep`]), so a reused pid does not claim a file left by a process that died during a rebuild. Sweeps the
--- directory of `file`, or the directory of checkout `home` if `file` is nil. If `file` is given and cannot be taken,
--- returns nil and an error message; the start of the stream it holds is lost and the process ends.
function handoff.take(home: string, file?: string): handoff.Session?, string
  if file == nil then
    local directory, _ = directory_of(home)
    if directory ~= nil then sweep(directory, "") end
    return nil, ""
  end
  local path: string = file
  local name = Fs.basename(path)
  local nonce = nonce_of(path)
  if nonce == nil then return nil, path .. ": no session handed to this process" end
  sweep(Fs.dirname(path), name)
  local text, read_trouble = Fs.read(path)
  if text == nil then return nil, "the session handed over: " .. tostring(read_trouble) end
  local _, _ = Fs.remove(path)
  local session, trouble = SESSION:decode_into(text)
  if session == nil then return nil, path .. ": " .. tostring(trouble) end
  if session.version ~= VERSION then
    return nil, path .. ": version " .. tostring(session.version) .. ", not " .. tostring(VERSION)
  end
  if session.pid ~= sys.getpid() or session.nonce ~= nonce then
    return nil, path .. ": left by process " .. tostring(session.pid)
  end
  if session.root:sub(1, 1) ~= "/" then return nil, path .. ": the root is not absolute" end
  return session, ""
end

return handoff
