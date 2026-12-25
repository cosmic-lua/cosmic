--- Commands that pack and unpack.

local Archive = require("cosmic.archive")
local Codes = require("cosmic.compress")
local Commands = require("internal.shell.command")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Pattern = require("internal.shell.pattern")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tar = require("cosmic.tar")
local When = require("internal.shell.when")
local Zip = require("cosmic.zip")
local type sys = require("cosmic.sys")

local type Command = Commands.Command

--- A command's input as [`cosmic.stream`] reads one.
local record From is Stream.Reader
  input: Flow.Input
  read: function(From, max_bytes?: integer): (string | false) | (nil, Failure)
  close: function(From): (true) | (nil, Failure)
end

local function reader(input: Flow.Input): Stream.Reader
  local made: From = {
    input = input,
    read = function(self: From, max_bytes?: integer): (string | false) | (nil, Failure)
      local text = if max_bytes == nil then self.input:read() else self.input:take(math.min(max_bytes, 65536)) end
      return if text == "" then false else text end
    end,
    close = function(_: From): (true) | (nil, Failure) return true end,
  }
  return made
end

--- A command's output as [`cosmic.stream`] writes one.
local record To is Stream.Writer
  output: Flow.Output
  write: function(To, string): (true) | (nil, Failure)
  close: function(To): (true) | (nil, Failure)
  abort: function(To): (true) | (nil, Failure)
end

local function writer(output: Flow.Output): Stream.Writer
  local made: To = {
    output = output,
    write = function(self: To, text: string): (true) | (nil, Failure)
      self.output:write(text)
      return true
    end,
    close = function(self: To): (true) | (nil, Failure)
      self.output:flush()
      return true
    end,
    abort = function(_: To): (true) | (nil, Failure) return true end,
  }
  return made
end

--- Whether the terminal is what the command writes to.
local function at_terminal(command: Command): boolean
  return command:columns() ~= nil
end

--- What packs `format`, or unpacks it.
local function coder_of(command: Command, format: Codes.Format, back: boolean, level?: integer): Codes.Stream
  if back then
    local coder, why = Codes.decoder(format)
    if coder == nil then command:stop(why.message) end
    return coder
  end
  local coder, why = Codes.encoder(format, { level = level })
  if coder == nil then command:stop(why.message) end
  return coder
end

--- `gzip` and its like, for one format and the end of its names.
local function packer(format: Codes.Format, suffix: string, unpacks: boolean, prints: boolean): function(Command): integer
  return function(command: Command): integer
    local options = command:options("cdfkqtvnz0123456789S:T:e", { suffix = "S", threads = "T", stdout = "c", ["to-stdout"] = "c", decompress = "d", uncompress = "d", force = "f", keep = "k", quiet = "q", test = "t", verbose = "v",
      ["no-name"] = "n", fast = "1", best = "9", compress = "z", rm = "e" })
    local back = (unpacks or options:has("d") or options:has("t")) and not options:has("z")
    local show = prints or options:has("c") or options:has("t")
    local level: integer? = nil
    for _, word in ipairs(command.args) do
      if word == "--" then break end
      -- `-19` is a level of zstd's, and `-9k` one with another letter.
      local digits = word:match("^%-%a*(%d+)%a*$")
      if digits ~= nil and options:has(digits:sub(1, 1)) then
        level = math.tointeger(tonumber(digits))
      end
    end
    local ending = options.values["S"] or suffix
    if ending == "" or String.contains(ending, "/") then
      command:misused("`" .. ending .. "` is no ending of a name")
    end
    local function run(input: Flow.Input, output?: Flow.Output, name: string): boolean
      local text = input:read()
      if back and text == false then
        command:fail(name .. ": unexpected end of file")
        return false
      end
      local step: Stream.Transform = coder_of(command, format, back, level)
      local function put(made: string?, trouble: Failure?): boolean
        if made == nil then
          command:fail(name .. ": " .. (if trouble ~= nil then trouble.message else "it is broken" end))
          return false
        end
        if output ~= nil then output:write(made) end
        return true
      end
      while text ~= false do
        Flow.breathe()
        local out, trouble = step:update(text, 262144)
        if not put(out, trouble) then return false end
        while step:pending() do
          local more, late = step:update("", 262144)
          if not put(more, late) then return false end
        end
        text = input:read()
      end
      local out, trouble = step:finish()
      return put(out, trouble)
    end
    local names = if #options.words == 0 then { "-" } else options.words end
    for _, name in ipairs(names) do
      if name == "-" or show then
        if not back and at_terminal(command) and not options:has("f") then
          command:stop("compressed bytes are not written to a terminal; -f does so, and `" .. command.name .. " FILE` makes a file")
        end
        local open = command:begin(name)
        if open ~= nil and open.input ~= nil then
          run(open.input!, if options:has("t") then nil else command.out end, name)
          open:drop()
        end
        continue
      end
      local target = name .. ending
      if back then
        local bare: string? = nil
        for _, one in ipairs({ ending, suffix }) do
          if bare == nil and String.ends_with(name, one) and #name > #one then
            bare = name:sub(1, -#one - 1)
          end
        end
        bare = bare or name:match("^(.+)%.tgz$") or name:match("^(.+)%.tbz2?$") or name:match("^(.+)%.txz$")
        if bare == nil then
          command:fail(name .. ": its name does not end in " .. ending .. ", so it is left")
          continue
        end
        target = if String.ends_with(name, ending) or String.ends_with(name, suffix) then bare else bare .. ".tar" end
      elseif String.ends_with(name, ending) and not options:has("f") then
        command:fail(name .. ": it has the suffix " .. ending .. " already")
        continue
      end
      local at = command:stat(name)
      local entry = command:stat(name, true)
      if entry ~= nil and entry.kind == "link" and not options:has("f") then
        command:fail(name .. ": it is a link, and is left; -f takes what it leads to")
        continue
      end
      if at == nil or at.kind ~= "file" then
        command:fail(name .. ": " .. (if at == nil then "No such file or directory" else "it is no file" end))
        continue
      end
      if command:stat(target) ~= nil and not options:has("f") then
        command:fail(target .. ": there is one already; -f writes over it")
        continue
      end
      local open = command:begin(name)
      if open == nil or open.input == nil then continue end
      local made = command:create(target)
      local fine = run(open.input!, made.output, name)
      if made.output ~= nil then made.output:flush() end
      made:drop()
      open:drop()
      if not fine then
        local _, _ = Fs.remove(command:path(target))
        continue
      end
      command:give(target, at)
      local _, _ = Fs.chmod(command:path(target), at.mode & 0xfff)
      local _, _ = Fs.set_mtime(command:path(target), at.mtime)
      local after = command:stat(target)
      if options:has("v") and after ~= nil then
        command.err:write(string.format("%s: %d to %d bytes, in %s\n", name, at.size, after.size, target))
      end
      if (not options:has("k") and format ~= "zstd") or options:has("e") then
        local ok, why = Fs.remove(command:path(name))
        command:did(name, ok, why)
      end
    end
    return command.status
  end
end

--- How `ls` and `tar -tv` show a mode.
local function mode_text(kind: string, mode: integer): string
  local out: mut {string} = { if kind == "dir" then "d" elseif kind == "symlink" then "l" elseif kind == "hardlink" then "h" else "-" end }
  for shift = 6, 0, -3 do
    local bits = (mode >> shift) & 7
    out[#out + 1] = (if (bits & 4) ~= 0 then "r" else "-" end) .. (if (bits & 2) ~= 0 then "w" else "-" end) .. (if (bits & 1) ~= 0 then "x" else "-" end)
  end
  return table.concat(out)
end

--- Whether `path` is one of `names`, is under one, or matches one as a glob.
local function wanted(path: string, names: {string}): boolean
  if #names == 0 then return true end
  local bare = path:gsub("/$", ""):gsub("^%./", "")
  for _, name in ipairs(names) do
    local one = name:gsub("/$", ""):gsub("^%./", "")
    if bare == one or bare:sub(1, #one + 1) == one .. "/" or Pattern.matches(one, bare) then
      return true
    end
  end
  return false
end

--- Everything at and under `name`, itself first.
local function under(command: Command, name: string, skip: function(string): boolean, each: function(string, sys.Stat))
  local at = command:stat(name, true)
  if at == nil then
    command:fail(name .. ": No such file or directory")
    return
  end
  if skip(name) then return end
  each(name, at)
  if at.kind ~= "dir" then return end
  for _, one in ipairs(command:names(name) or {}) do
    under(command, command:join(name, one), skip, each)
  end
end

--- Adds a file to an archive, by the name `as`.
local function add(command: Command, to: Stream.ArchiveWriter, name: string, as: string, at: sys.Stat): boolean
  local options: Stream.EntryOptions = { mode = at.mode & 0xfff, mtime = at.mtime, size = if at.kind == "file" then at.size else nil end }
  -- A name in an archive starts from where it is unpacked, so what leads out of there is left away.
  local path = ("/" .. as):gsub("^.*/%.%./", "/"):gsub("/%.%.$", ""):gsub("^/+", ""):gsub("^%./", "")
  if path == "" or path == "." then return true end
  if at.kind == "dir" then
    local ok, why = to:add_dir(path, { mode = at.mode & 0xfff, mtime = at.mtime })
    return command:did(name, ok, why)
  elseif at.kind == "link" then
    local target, trouble = Fs.readlink(command:path(name))
    if target == nil then return command:did(name, nil, trouble) end
    local ok, why = to:add_symlink(path, target, { mtime = at.mtime })
    return command:did(name, ok, why)
  elseif at.kind ~= "file" then
    command:say(name .. ": it is no file, directory or link, and is left out")
    return true
  end
  local file, trouble = Stream.open(command:path(name))
  if file == nil then
    command:did(name, nil, trouble)
    return true
  end
  local ok, why = to:add_file(path, file, options)
  local _, _ = file:close()
  return command:did(name, ok, why)
end

local function tar(command: Command): integer
  local args: mut {string} = {}
  for i, word in ipairs(command.args) do
    -- The first word may leave out its "-", and then the values of its letters follow in turn.
    if i == 1 and word:sub(1, 1) ~= "-" then
      local plain = word:gsub("[fCTX]", "")
      local values = 0
      for letter in word:gmatch("[fCTX]") do
        values = values + 1
        local value = command.args[i + values]
        if value == nil then command:misused("-" .. letter .. " takes a value") end
        args[#args + 1] = "-" .. letter .. value
      end
      if plain ~= "" then args[#args + 1] = "-" .. plain end
      for at = i + values + 1, #command.args do
        local rest = command.args[at]
        if rest ~= nil then args[#args + 1] = rest end
      end
      break
    end
    args[#args + 1] = word
  end
  -- Each -C holds for the names after it, so the names are taken with their places.
  local options = Commands.with(command, args):options("cxtvzjJaf:C:T:X:\1:Okpmhos:Z", { create = "c", extract = "x", get = "x", list = "t", verbose = "v", gzip = "z", bzip2 = "j", xz = "J", zstd = "Z",
    ["auto-compress"] = "a", file = "f", directory = "C", ["files-from"] = "T", ["exclude-from"] = "X", ["to-stdout"] = "O", ["keep-old-files"] = "k", exclude = "\1", ["strip-components"] = "s" })
  local name = options.values["f"] or "-"
  --- The directory that the first `count` options lead to: each -C starts from the one before.
  local function led(count: integer): string?
    local at: string? = nil
    local n = 0
    for i, letter in ipairs(options.order) do
      if i > count then break end
      if letter ~= "C" then continue end
      n = n + 1
      local step = (options.every["C"] or {})[n] or "."
      at = if at == nil or step:sub(1, 1) == "/" then step else command:join(at, step) end
    end
    return at
  end
  local dir = led(#options.order)
  local names: mut {string} = Commands.after(options.words, 0)
  for line in (if options:has("T") then command:read(options.values["T"] or "-") or "" else "" end):gmatch("[^\n]+") do
    names[#names + 1] = line
  end
  local left_out: mut {string} = {}
  for _, one in ipairs(options.every["\1"] or {}) do
    left_out[#left_out + 1] = one
  end
  for line in (if options:has("X") then command:read(options.values["X"] or "-") or "" else "" end):gmatch("[^\n]+") do
    left_out[#left_out + 1] = line
  end
  local function skipped(path: string): boolean
    for _, glob in ipairs(left_out) do
      local bare = path:gsub("^%./", "")
      if Pattern.matches(glob, bare) or Pattern.matches(glob, command:base(path)) or wanted(bare, { glob }) then
        return true
      end
    end
    return false
  end
  local ways = 0
  for _, letter in ipairs({ "c", "x", "t" }) do
    if options:has(letter) then ways = ways + 1 end
  end
  if ways ~= 1 then command:misused("give one of -c (pack), -x (unpack) and -t (list)") end

  if options:has("c") then
    if #names == 0 then command:misused("give the files to pack") end
    if name == "-" and at_terminal(command) then
      command:stop("an archive is not written to a terminal; -f FILE makes a file")
    end
    local format: Codes.Format? = if options:has("z") then "gzip" elseif options:has("j") then "bz2" elseif options:has("J") then "xz" elseif options:has("Z") then "zstd" else nil end
    if format == nil and options:has("a") then
      format = if name:find("%.t?gz$") ~= nil then "gzip" elseif name:find("%.bz2$") ~= nil or name:find("%.tbz2?$") ~= nil then "bz2" elseif name:find("%.t?xz$") ~= nil then "xz" elseif name:find("%.t?zst$") ~= nil then "zstd" else nil end
    end
    local open = command:create(name)
    local to = writer(open.output or command.out)
    if format ~= nil then
      local coder, why = Codes.encoder(format)
      if coder == nil then command:stop(why.message) end
      to = Stream.transform_writer(to, coder)
    end
    local out = Tar.writer(to)
    local own = if name == "-" then nil else command:stat(name) end
    for i, one in ipairs(names) do
      local place = led(options.before[i] or #options.order)
      local base = if place ~= nil then command:path(place) else nil end
      local from = if base ~= nil then command:join(base, one) else one end
      under(command, from, skipped, function(path: string, at: sys.Stat)
        Flow.breathe()
        if own ~= nil and own.ino == at.ino and own.dev == at.dev and own.ino ~= 0 then return end
        local as = if base ~= nil then path:sub(#base + 2) else path end
        if options:has("v") then
          (if name == "-" then command.err else command.out end):write(as .. (if at.kind == "dir" then "/" else "" end) .. "\n")
        end
        if not add(command, out, path, as, at) then command:stop("the archive is not whole") end
      end)
    end
    local ok, why = out:close()
    open:drop()
    if ok == nil then command:stop(why.message) end
    return command.status
  end

  local open = command:begin(name)
  if open == nil or open.input == nil then return 2 end
  local archive, why = Archive.open(if name == "-" then reader(open.input!) else command:path(name) end)
  if archive == nil then command:stop(why.message, 2) end
  local met: mut {string: boolean} = {}
  local function take(path: string): boolean
    if skipped(path) then return false end
    for _, one in ipairs(names) do
      if wanted(path, { one }) then
        met[one] = true
        return true
      end
    end
    return #names == 0
  end
  if options:has("x") and not options:has("O") then
    local where = if dir ~= nil then command:path(dir) else command.host:directory() end
    if command:stat(where) == nil then
      command:stop((dir or where) .. ": No such file or directory", 2)
    end
    local keep = options:has("k")
    local written, trouble = Archive.extract(archive, where, {
      links = "create", strip_components = if options:has("s") then command:size(options.values["s"] or "0") else nil end,
      filter = function(path: string): boolean
        Flow.breathe()
        return take(path) and not (keep and command:stat(command:join(where, path)) ~= nil)
      end,
    })
    if written == nil then command:stop(trouble.message, 2) end
    if options:has("v") then
      for _, path in ipairs(written) do
        command.out:write(path .. "\n")
      end
    end
  else
    local zone = When.zone(command.host:get("TZ"))
    while true do
      Flow.breathe()
      local entry, trouble = archive:next()
      if entry == nil then command:stop(trouble.message, 2) end
      if entry == false then break end
      if not take(entry.path) then continue end
      if options:has("O") then
        if entry.kind == "file" then
          local body, broken = entry:open()
          if body == nil then command:stop(broken.message, 2) end
          while true do
            local text, late = body:read()
            if text == nil then command:stop(late.message, 2) end
            if text == false then break end
            command.out:write(text)
          end
        end
      elseif options:has("v") then
        command.out:write(string.format("%s %10d %s %s%s\n", mode_text(entry.kind, entry.mode), entry.size, When.format(entry.mtime * 1000000000, "%Y-%m-%d %H:%M", zone), entry.path,
          if entry.linkpath ~= "" then " -> " .. entry.linkpath else "" end))
      else
        command.out:write(entry.path .. "\n")
      end
    end
  end
  local _, _ = archive:close()
  for _, one in ipairs(names) do
    if met[one] == nil then command:fail(one .. ": not in the archive") end
  end
  return if command.status ~= 0 then 2 else 0 end
end

local function zip(command: Command): integer
  local options = command:options("rqjx:u0123456789y", { ["recurse-paths"] = "r", quiet = "q", ["junk-paths"] = "j", exclude = "x" })
  local target = options.words[1]
  if target == nil or #options.words < 2 then
    command:misused("give the archive and the files to pack")
  end
  if target ~= "-" and command:base(target):find(".", 1, true) == nil then
    target = target .. ".zip"
  end
  if target ~= "-" and command:stat(target) ~= nil then
    command:stop(target .. ": there is one already, and this zip adds to none; remove it first")
  end
  local open = command:create(target)
  local out = Zip.writer(writer(open.output or command.out))
  local left_out = options.every["x"] or {}
  local function skip(path: string): boolean
    for _, glob in ipairs(left_out) do
      if Pattern.matches(glob, path) then return true end
    end
    return false
  end
  for _, name in ipairs(Commands.after(options.words, 1)) do
    local function one(path: string, at: sys.Stat)
      Flow.breathe()
      if options:has("j") and at.kind == "dir" then return end
      if not options:has("q") and target ~= "-" then
        command.out:write("  adding: " .. path .. (if at.kind == "dir" then "/" else "" end) .. "\n")
      end
      if not add(command, out, path, if options:has("j") then command:base(path) else path end, at) then
        command:stop("the archive is not whole")
      end
    end
    if options:has("r") then
      under(command, name, skip, one)
    else
      local at = command:stat(name, true)
      if at == nil then
        command:fail(name .. ": No such file or directory")
      elseif not skip(name) then
        one(name, at)
      end
    end
  end
  local ok, why = out:close()
  open:drop()
  if ok == nil then command:stop(why.message) end
  return command.status
end

--- `unzip -j`: the files of the archive, all in one directory.
local function flat(command: Command, archive: Stream.ArchiveReader, options: Commands.Options, name: string, take: function(string): boolean): integer
  local dir = options.values["d"] or "."
  local ok, why = Fs.mkdirs(command:path(dir))
  if ok == nil then command:stop(dir .. ": " .. why.message) end
  if not options:has("q") then command.out:write("Archive:  " .. name .. "\n") end
  while true do
    local entry, trouble = archive:next()
    if entry == nil then command:stop(trouble.message, 3) end
    if entry == false then return command.status end
    if entry.kind ~= "file" or not take(entry.path) then continue end
    local base = command:base(entry.path)
    if base == "" or base == ".." or base == "." then continue end
    local to = command:join(dir, base)
    local there = command:stat(to, true)
    if there ~= nil and not options:has("o") then
      if not options:has("n") then
        command:fail(to .. ": there is one already, and it was left; -o writes over it")
      end
      continue
    end
    -- What is written over may be a link, which leads elsewhere.
    if there ~= nil then
      local gone, late = Fs.remove(command:path(to))
      if not command:did(to, gone, late) then continue end
    end
    local body, broken = entry:open()
    if body == nil then command:stop(broken.message, 3) end
    local open = command:create(to)
    while true do
      local text, late = body:read()
      if text == nil then command:stop(entry.path .. ": " .. late.message, 3) end
      if text == false then break end
      open.output!:write(text)
      Flow.breathe()
    end
    open.output!:flush()
    open:drop()
    if not options:has("q") then command.out:write("  inflating: " .. to .. "\n") end
  end
end

local function unzip(command: Command): integer
  local options = command:options("lopqnd:x:jt", { list = "l" })
  local name = options.words[1]
  if name == nil then command:misused("give an archive") end
  if command:stat(name) == nil and command:stat(name .. ".zip") ~= nil then
    name = name .. ".zip"
  end
  local names = Commands.after(options.words, 1)
  local left_out = options.every["x"] or {}
  local archive, why = Zip.open(command:path(name))
  if archive == nil then command:stop(why.message, 9) end
  local function take(path: string): boolean
    return wanted(path, names) and not (#left_out > 0 and wanted(path, left_out))
  end
  if options:has("j") and not options:has("l") and not options:has("p") and not options:has("t") then
    return flat(command, archive, options, name, take)
  end
  if not options:has("l") and not options:has("p") and not options:has("t") then
    local where = command:path(options.values["d"] or ".")
    if options:has("d") then
      local ok, trouble = Fs.mkdirs(where)
      if ok == nil then command:stop(trouble.message) end
    end
    local clash: string? = nil
    local written, trouble = Archive.extract(archive, where, {
      links = "create", filter = function(path: string): boolean
        Flow.breathe()
        if not take(path) then return false end
        local at = if path:sub(-1) == "/" then nil else command:stat(command:join(where, path)) end
        if at == nil or at.kind == "dir" or options:has("o") then return true end
        if not options:has("n") then clash = clash or path end
        return false
      end,
    })
    if written == nil then command:stop(trouble.message, 3) end
    if not options:has("q") then
      command.out:write("Archive:  " .. name .. "\n")
      for _, path in ipairs(written) do
        command.out:write("  inflating: " .. path .. "\n")
      end
    end
    if clash ~= nil then
      command:fail(clash! .. ": there is one already, and it was left; -o writes over what is there, -n leaves it and says nothing")
    end
    return command.status
  end
  local zone = When.zone(command.host:get("TZ"))
  local count, total = 0, 0
  if options:has("l") then
    command.out:write("Archive:  " .. name .. "\n  Length      Date    Time    Name\n---------  ---------- -----   ----\n")
  end
  while true do
    local entry, trouble = archive:next()
    if entry == nil then command:stop(trouble.message, 3) end
    if entry == false then break end
    if not take(entry.path) then continue end
    count = count + 1
    total = total + entry.size
    if options:has("l") then
      command.out:write(string.format("%9d  %s   %s\n", entry.size, When.format(entry.mtime * 1000000000, "%Y-%m-%d %H:%M", zone), entry.path))
    elseif entry.kind == "file" then
      local body, broken = entry:open()
      if body == nil then command:stop(broken.message, 3) end
      while true do
        local text, late = body:read()
        if text == nil then command:stop(entry.path .. ": " .. late.message, 3) end
        if text == false then break end
        if options:has("p") then command.out:write(text) end
        Flow.breathe()
      end
    end
  end
  if options:has("l") then
    command.out:write(string.format("---------                     -------\n%9d                     %d file%s\n", total, count, if count == 1 then "" else "s" end))
  elseif options:has("t") then
    command.out:write("No errors detected in compressed data of " .. name .. ".\n")
  end
  return command.status
end

local PACK <const> = "[-cdfkv] [-1 to -9] [FILE]..."
local UNPACK <const> = "[-cfkv] [FILE]..."
local PRINT <const> = "[FILE]..."

local Packs: Commands.Applets = {
  tar = { usage = "-c|-x|-t [-vzjJ] [-f ARCHIVE] [-C DIR] [--exclude GLOB] [--strip-components N] [FILE]...", about = "pack files in an archive, or unpack or list one of any compression", run = tar },
  zip = { usage = "[-rqj] [-x GLOB] ARCHIVE FILE...", about = "pack files in a zip archive", run = zip },
  unzip = { usage = "[-lpqont] [-d DIR] ARCHIVE [FILE]...", about = "unpack, list (-l) or print (-p) a zip archive", run = unzip },
  gzip = { usage = PACK, about = "compress files, each to FILE.gz", run = packer("gzip", ".gz", false, false) },
  gunzip = { usage = UNPACK, about = "expand files that gzip made", run = packer("gzip", ".gz", true, false) },
  zcat = { usage = PRINT, about = "print what gzip compressed", run = packer("gzip", ".gz", true, true) },
  bzip2 = { usage = PACK, about = "compress files, each to FILE.bz2", run = packer("bz2", ".bz2", false, false) },
  bunzip2 = { usage = UNPACK, about = "expand files that bzip2 made", run = packer("bz2", ".bz2", true, false) },
  bzcat = { usage = PRINT, about = "print what bzip2 compressed", run = packer("bz2", ".bz2", true, true) },
  xz = { usage = PACK, about = "compress files, each to FILE.xz", run = packer("xz", ".xz", false, false) },
  unxz = { usage = UNPACK, about = "expand files that xz made", run = packer("xz", ".xz", true, false) },
  xzcat = { usage = PRINT, about = "print what xz compressed", run = packer("xz", ".xz", true, true) },
  zstd = { usage = PACK, about = "compress files, each to FILE.zst, and keep them", run = packer("zstd", ".zst", false, false) },
  unzstd = { usage = UNPACK, about = "expand files that zstd made, and keep them", run = packer("zstd", ".zst", true, false) },
  zstdcat = { usage = PRINT, about = "print what zstd compressed", run = packer("zstd", ".zst", true, true) },
}

return Packs
