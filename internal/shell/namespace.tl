--- The names of directories that each `cosmic sh` begins with, from a file of `bind`, `mount` and `unmount` lines, as
--- Inferno's namespace(6) has them. So a mount is there for the next shell too, not only for the one that made it. Before them it
--- has the files of this computer ([`internal.cosmic.computer_files`]).

local configuration = require("internal.cosmic.configuration")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
local private_socket = require("internal.cosmic.private_socket")
local programs = require("internal.cosmic.programs")
local sys = require("cosmic.sys")
local type Shells = require("internal.shell.shell")
local Wasm = require("internal.cosmic.wasm")

local record Namespace
  --- What a shell has from its start.
  record Start
    --- The files that it serves, for the caller to close.
    files: {Directory.Served}
    --- Whether it is to read the file of names ([`Namespace.begin`]).
    reads: boolean
  end
end

--- The commands that a line can be.
local LINES <const>: {string: boolean} = { bind = true, mount = true, unmount = true }

--- Returns the words of `line`, none if it is empty or a comment. A word with a blank or a `#` in it stands in quotes, `'a b'`, and `''`
--- is a quote there. Returns nil and the reason if a quote has no end.
local function words_of(line: string): ({string}) | (nil, string)
  local words: mut {string} = {}
  local at = 1
  while true do
    at = line:match("^%s*()", at)!
    if at > #line or line:sub(at, at) == "#" then return words end
    local word = ""
    while at <= #line and line:find("^%s", at) == nil do
      if line:sub(at, at) == "'" then
        local text, after = line:match("^([^']*)'()", at + 1)
        if text == nil or after == nil then return nil, "a quote has no end" end
        -- A quote right after one that ended is a quote itself.
        word = word .. text .. (if line:sub(after, after) == "'" then "'" else "" end)
        at = after
      else
        local text, after = line:match("^([^'%s]+)()", at)
        word, at = word .. text!, after!
      end
    end
    words[#words + 1] = word
  end
end

--- Runs `line` in `shell`. Returns the reason if it is refused, and "" if the command has said why itself.
local function run(shell: Shells.Shell, line: string): string?
  local words, why = words_of(line)
  if words == nil then return why end
  local name = words[1]
  if name == nil then return nil end
  if LINES[name] ~= true then
    return "a line begins with bind, mount or unmount, not `" .. name .. "`"
  end
  for i = 2, #words do
    local word = words[i]!
    local option = name == "bind" and word:sub(1, 1) == "-"
    local whole = option or word:sub(1, 1) == "/" or (name == "mount" and (i == 4 or (i == 2 and word:find("://", 1, true) ~= nil)))
    if not whole then return "`" .. word .. "` is not an absolute path: begin it with /" end
  end
  return if shell:invoke(words, true) ~= 0 then "" else nil end
end

--- Returns whether what this program was given at `path` is from a program that served it to those that it started
--- ([`Directory.serve`]) and has ended, which takes its socket away. This asks no server. What a person mounted there is theirs,
--- also while nobody answers: it can be another computer's. So this is false too if there is another mount at `path` or in it, which
--- would go with the one that is left.
local function is_left(path: string): boolean
  local about, _ = programs.about(sys.getpid())
  if about == nil then return false end
  local left = false
  for _, one in ipairs(programs.mounts(about.env)) do
    if one.path:sub(1, #path + 1) == path .. "/" then
      return false
    elseif one.path == path then
      -- A union has something of the person's.
      if left then return false end
      left = private_socket.is_one(one.from) and Fs.stat(Mounts.first(one.from)) == nil
      if not left then return false end
    end
  end
  return left
end

--- Gives this program the files of this computer, in a task of [`Poll.run`]. A shell that has names from the program that started it
--- ([`Mounts`]) keeps to those and reads no file of names, so that one started with fewer has no more. It then serves only the files
--- whose program has ended, as in a daemon that a shell left behind. A path that the computer has already is kept. What the shell
--- cannot serve, such as under a policy, is missing, and the shell goes on.
function Namespace.start(): Namespace.Start
  local given = Mounts.now ~= nil
  local out: mut {Directory.Served} = {}
  -- In a page or an app, `cosmic machine` has them.
  if Wasm.here then return { files = out, reads = not given } end
  -- A service can make the folder later.
  local state, _ = Fs.state_dir("cosmic", { make = false })
  for _, one in ipairs(require("internal.cosmic.computer_files").all(if state ~= nil then state .. "/srv" else nil end)) do
    if given then
      if not is_left(one.path) then continue end
      -- To mount over it would ask the program that has ended.
      local _, _ = Directory.unmount(one.path)
    elseif Fs.stat(one.path) ~= nil then
      continue
    end
    local served, _ = one.make()
    if served ~= nil then out[#out + 1] = served end
  end
  return { files = out, reads = not given }
end

--- Gives `shell` the names of the file, if there is one. The shell reports each line that fails and runs the rest.
function Namespace.begin(shell: Shells.Shell)
  local path = configuration.path(Env.get, "namespace")
  if path == nil then return end
  local text, why = Fs.read(path)
  if text == nil then
    if why.errno ~= sys.ENOENT and why.errno ~= sys.ENOTDIR then
      shell:say(path .. ": " .. why.message)
    end
    return
  end
  local number = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    number = number + 1
    local refused = run(shell, line)
    if refused ~= nil then
      shell:say(path .. ":" .. tostring(number) .. ": " .. (if refused == "" then "this line failed" else refused end))
    end
  end
  shell.status = 0
end

return Namespace
