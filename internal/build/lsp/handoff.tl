--- A session of `cosmic lsp` ([`internal.build.lsp.session`]) handed to the tool that
--- replaces its process, when the tree outdates the tool while the editor
--- is connected ([`reboot.recheck`]).
---
--- The new process is the process again (`exec` keeps the process id and
--- the standard descriptors), so the editor's stream is the same pipe, and
--- what is read of it already and not yet handled is the handoff's
--- `input`. What the new process needs besides is the session's: its
--- root, the encoding negotiated and the editor's capabilities that the
--- responses read (`watch`, `snippets`, `lazy`), whether the person was
--- told of a root that is none already, and the open documents, each by
--- URI and the text the editor holds. A document has no version here:
--- the session keeps none.
---
--- The file, of version 1, is `lsp-handoff-<pid>-<nonce>.json` in the
--- build directory of the checkout the tool was built from
--- ([`fresh_tool.checkout`]), which is there whatever project the session is
--- of. It is written only once the rebuild has succeeded, immediately before
--- the exec ([`reboot.recheck`]), under a nonce drawn afresh, and its path is
--- handed to the successor in its environment (`COSMIC_LSP_HANDOFF`). The
--- successor reads that one file and removes it as it reads it, so
--- nothing is entered by it twice, and refuses a file that is not there, one
--- of another version, pid or nonce, or whose `root` is not absolute. A file
--- left by a process that died before its exec holds an editor's unsaved
--- text, so every put, and every take that does not refuse the path, removes those of this pid that are
--- not the one named, those of a process that is gone and those a day
--- old; and the process that was not replaced removes its own again.
---
--- A process that listens hands no session on: its editors connect again to the tool that replaces it, which is told only
--- that it takes the place of a listener ([`handoff.listener`]).
---
--- The command line reads whether a process was handed a session ([`handoff.given`]) or a listener's place before it loads
--- the server.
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
    --- What binds the file to the exec it was written for: "" in a session not yet handed ([`handoff.put`] sets it).
    nonce: string
    root: string
    encoding: string
    watch: boolean
    snippets: boolean
    lazy: boolean
    told_outside: boolean
    documents: {Document}
    --- The messages read and not handled, framed, to be read before
    --- the stream goes on.
    input: string
  end
end

--- The version of the file's layout.
local VERSION <const> = 1

--- The version a session is written as.
function handoff.version(): integer
  return VERSION
end

local SESSION <const>: Shape.Typed<handoff.Session> = Shape.record_of("handoff.Session")

--- The directory the files of the checkout `home`, which the tool of both
--- processes was built from, are in, or nil and why it can have none.
local function directory_of(home: string): string?, string
  return build_paths.directory(home)
end

--- The name of the file of the process `pid` that `nonce` names.
local function name_of(pid: integer, nonce: string): string
  return "lsp-handoff-" .. tostring(pid) .. "-" .. nonce .. ".json"
end

--- The nonce in `path` where it is one [`handoff.put`] returned to this process or to the one this one replaced, which
--- had its pid.
local function nonce_of(path: string): string?
  local name = Fs.basename(path)
  local nonce = name:match("^lsp%-handoff%-%d+%-(%x+)%.json$")
  if path:sub(1, 1) ~= "/" or nonce == nil or name ~= name_of(sys.getpid(), nonce) then
    return nil
  end
  return nonce
end

--- The file of the session this process was entered with, as its environment names it (`COSMIC_LSP_HANDOFF`): nil where
--- it names none, or one of another process, which this one was started by.
function handoff.given(): string?
  local file = Env.read("COSMIC_LSP_HANDOFF")
  if file == nil or nonce_of(file) == nil then return nil end
  return file
end

--- What tells the tool that replaces this process that it takes the place of a listener, which was replaced for the files
--- of the digest `outdated` ([`reboot.outdated`]): entries of its environment.
function handoff.listening(outdated: string): {string:string}
  return { COSMIC_LSP_LISTENER = tostring(sys.getpid()) .. ":" .. outdated }
end

--- The files the listener was replaced for whose place this process took ([`handoff.listening`]): nil where it took none's,
--- though it may have inherited the environment of one that did.
function handoff.listener(): string?
  local pid, outdated = (Env.read("COSMIC_LSP_LISTENER") or ""):match("^(%d+):(.+)$")
  if pid ~= tostring(sys.getpid()) then return nil end
  return outdated
end

--- A day, in seconds: how long a file of a live process may lie before it is taken for one left behind.
local OLD_SECONDS <const> = 24 * 3600

--- A fresh nonce, which binds a file to the one exec it is written for: 16 hex digits of the system's entropy. Nil
--- and why where there is none.
function handoff.nonce(): string?, string
  local bytes, trouble = Rand.entropy(8)
  if bytes == nil then return nil, tostring(trouble) end
  local out: mut {string} = {}
  for i = 1, #bytes do
    out[#out + 1] = string.format("%02x", bytes:byte(i) or 0)
  end
  return table.concat(out), ""
end

--- Removes the files in `directory` that no process is to read: those of this process but `keep` (a predecessor of
--- this pid left them: the pid is this one's now), those of a process that is gone, and those a day old.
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

--- Writes `session` for the successor of this process, whose tool is of the checkout `home`, under `nonce`, which only that
--- successor is told ([`handoff.take`]), and returns the file's path; first it removes the files nothing is to read ([`sweep`]). Nil and why
--- where it cannot be written: the caller does not replace its process then.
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

--- The session this process was entered with, as the file `file`, the path [`handoff.put`] returned, holds it; nil and
--- "" where `file` is nil: nothing told the process of one. The files of this pid that `file` is not are removed unread,
--- as are the files nothing is to read ([`sweep`]): a process of this pid that died in the middle of a rebuild left one,
--- which a reused pid is not to take for its own. The directory swept is that of `file`, or without one that of the
--- checkout `home`. The file is removed as it is read. Nil and why where one was named and cannot be taken: the stream it
--- holds the start of is then lost, and the process ends.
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
