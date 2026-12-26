--- Commands that compare files, sum them up, and show their bytes.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Commands = require("internal.shell.command")
local Diff = require("cosmic.diff")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Rand = require("cosmic.rand")
local RelativeName = require("internal.cosmic.relative_name")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local When = require("internal.shell.when")

local type Command = Commands.Command

--- Digests.

local function digest_of(command: Command, algorithm: Hash.Algorithm, name: string): string?
  local open = command:begin(name)
  local input = if open ~= nil then open.input else nil end
  if open == nil or input == nil then return nil end
  local hasher <close> = Hash.hasher(algorithm)!
  while true do
    local text = input:read()
    if text == false then break end
    hasher:update(text)
    Flow.breathe()
  end
  open:drop()
  return Codec.hex(hasher:digest()!)
end

--- `sha256sum` and its like.
local function sums(algorithm: Hash.Algorithm): function(Command): integer
  return function(command: Command): integer
    local options = command:options("csbtw\1", { check = "c", status = "s", quiet = "\1", binary = "b", text = "t", warn = "w" })
    local names = if #options.words == 0 then { "-" } else options.words end
    if not options:has("c") then
      for _, name in ipairs(names) do
        local hex = digest_of(command, algorithm, name)
        if hex ~= nil then command.out:write(hex .. "  " .. name .. "\n") end
      end
      return command.status
    end
    local wrong, lines = 0, 0
    for _, list in ipairs(names) do
      for line in (command:read(list) or ""):gmatch("[^\n]+") do
        local hex, name = line:match("^(%x+) [ *](.+)$")
        if hex == nil or name == nil then continue end
        lines = lines + 1
        local right = digest_of(command, algorithm, name) == hex:lower()
        if not right then wrong = wrong + 1 end
        if not options:has("s") and (not options:has("\1") or not right) then
          command.out:write(name .. ": " .. (if right then "OK" else "FAILED" end) .. "\n")
        end
      end
    end
    if lines == 0 and command.status == 0 then
      command:stop("no line there has a digest and a name")
    end
    if wrong > 0 then
      command.status = 1
      if not options:has("s") then
        command:say(tostring(wrong) .. " of " .. tostring(lines) .. " computed checksums did NOT match")
      end
    end
    return command.status
  end
end

local function sha3sum(command: Command): integer
  local sizes: {string: Hash.Algorithm} = { ["224"] = "sha3-224", ["256"] = "sha3-256", ["384"] = "sha3-384", ["512"] = "sha3-512" }
  local options = command:options("a:csbtw\1", { check = "c", status = "s", quiet = "\1" })
  local algorithm = sizes[options.values["a"] or "224"]
  if algorithm == nil then command:stop("-a takes 224, 256, 384 or 512") end
  local args: mut {string} = {}
  for _, letter in ipairs(options.order) do
    if letter ~= "a" then args[#args + 1] = "-" .. letter end
  end
  args[#args + 1] = "--"
  for _, word in ipairs(options.words) do
    args[#args + 1] = word
  end
  return sums(algorithm)(Commands.with(command, args))
end

local crc_table: mut {integer: integer} = {}

--- The sum of POSIX `cksum`.
local function cksum(command: Command): integer
  if crc_table[0] == nil then
    for i = 0, 255 do
      local c = i << 24
      for _ = 1, 8 do
        c = if (c & 0x80000000) ~= 0 then ((c << 1) ~ 0x04c11db7) & 0xffffffff else (c << 1) & 0xffffffff end
      end
      crc_table[i] = c
    end
  end
  local options = command:options("")
  command:each(options.words, function(input: Commands.Input, name: string)
    local crc, size = 0, 0
    local function add(byte: integer)
      crc = ((crc << 8) & 0xffffffff) ~ (crc_table[(crc >> 24) ~ byte] or 0)
    end
    while true do
      local text = input:read()
      if text == false then break end
      size = size + #text
      for i = 1, #text do
        add(text:byte(i) or 0)
      end
      Flow.breathe()
    end
    local left = size
    while left > 0 do
      add(left & 255)
      left = left >> 8
    end
    command.out:write(tostring(~crc & 0xffffffff) .. " " .. tostring(size) .. (if name == "-" then "" else " " .. name end) .. "\n")
  end)
  return command.status
end

--- Bytes in rows.

--- What gives the bytes of the files `names` one after the other, so many as it is asked for, cut as `skip` and `most` say.
local function bytes_of(command: Command, names: {string}, skip: integer, most?: integer): function(integer): string
  local at = 0
  local open: Flow.Open? = nil
  local left = most
  local wanted: {string} = if #names == 0 then { "-" } else names end
  local function take(count: integer): string
    local parts: mut {string} = {}
    local size = 0
    while size < count do
      if open == nil then
        at = at + 1
        local name = wanted[at]
        if name == nil then break end
        open = command:begin(name)
        continue
      end
      local text = open!.input!:take(count - size)
      if text == "" then
        open!:drop()
        open = nil
      end
      parts[#parts + 1] = text
      size = size + #text
    end
    return table.concat(parts)
  end
  local to_skip = skip
  return function(count: integer): string
    while to_skip > 0 do
      local text = take(math.min(to_skip, 65536))
      if text == "" then return "" end
      to_skip = to_skip - #text
    end
    local size = if left ~= nil then math.min(left!, count) else count end
    local text = take(size)
    if left ~= nil then left = left! - #text end
    return text
  end
end

--- Goes through what `next_bytes` gives in rows of `width`, and returns its size. A row like the one before is given as
--- false, once, where `squeeze` is set.
local function rows(next_bytes: function(integer): string, width: integer, squeeze: boolean, each: function(integer, string | false)): integer
  local before: string? = nil
  local starred = false
  local size = 0
  while true do
    local part = next_bytes(width * math.max(1, 65536 // width))
    if part == "" then return size end
    for from = 1, #part, width do
      local at = size + from - 1
      local row = part:sub(from, from + width - 1)
      if squeeze and row == before and #row == width then
        if not starred then each(at, false) end
        starred = true
      else
        each(at, row)
        starred = false
      end
      before = row
    end
    size = size + #part
    Flow.breathe()
  end
end

local function shown(text: string): string
  return (text:gsub("[^ -~]", "."))
end

--- The number that `size` bytes from `at` make, the low byte first.
local function word(row: string, at: integer, size: integer): integer
  local value = 0
  for i = size - 1, 0, -1 do
    value = (value << 8) | (row:byte(at + i) or 0)
  end
  return value
end

--- The names of the bytes from 0 to 32.
local NAMED <const>: {string} = { "nul", "soh", "stx", "etx", "eot", "enq", "ack", "bel", "bs", "ht", "nl", "vt", "ff", "cr", "so", "si", "dle", "dc1", "dc2", "dc3", "dc4", "nak", "syn", "etb", "can", "em", "sub", "esc", "fs", "gs", "rs", "us", "sp" }
local ESCAPED <const>: {integer: string} = { [0] = "\\0", [7] = "\\a", [8] = "\\b", [9] = "\\t", [10] = "\\n", [11] = "\\v", [12] = "\\f", [13] = "\\r" }

--- How `od` shows a row, for one kind such as "x2" or "c".
local function od_kind(command: Command, kind: string): function(string): string
  local letter, digits = kind:match("^([acdoux])(%d*)z?$")
  if letter == nil then
    local sizes: {string: string} = { C = "1", S = "2", I = "4", L = "8" }
    local first, name = kind:match("^([doux])([CSIL])$")
    letter, digits = first, sizes[name or ""]
  end
  if letter == nil then
    command:stop("-t takes a, c, d, o, u or x with a size of 1, 2, 4 or 8, not `" .. kind .. "`")
  end
  if letter == "a" or letter == "c" then
    return function(row: string): string
      local out: mut {string} = {}
      for i = 1, #row do
        local byte = row:byte(i) or 0
        local text = if letter == "a" then (if (byte & 127) == 127 then "del" else NAMED[(byte & 127) + 1] end) else ESCAPED[byte] end
        if text == nil then
          text = if byte >= 32 and byte < 127 then string.char(byte) else string.format("%03o", byte) end
        end
        out[#out + 1] = (" "):rep(4 - #text) .. text
      end
      return table.concat(out)
    end
  end
  local size = math.tointeger(tonumber(digits)) or 4
  if size ~= 1 and size ~= 2 and size ~= 4 and size ~= 8 then
    command:stop("-t " .. kind .. ": a size is 1, 2, 4 or 8")
  end
  local widths: {string: {integer: integer}} = {
    x = { [1] = 2, [2] = 4, [4] = 8, [8] = 16 }, o = { [1] = 3, [2] = 6, [4] = 11, [8] = 22 },
    u = { [1] = 3, [2] = 5, [4] = 10, [8] = 20 }, d = { [1] = 4, [2] = 6, [4] = 11, [8] = 20 },
  }
  local width = (widths[letter] or {})[size] or 4
  return function(row: string): string
    local out: mut {string} = {}
    for at = 1, #row, size do
      local value = word(row, at, size)
      if letter == "d" and size < 8 and value >= (1 << (size * 8 - 1)) then
        value = value - (1 << (size * 8))
      end
      local text = if letter == "x" then string.format("%x", value) elseif letter == "o" then string.format("%o", value) elseif letter == "u" then string.format("%u", value) else tostring(value) end
      local fill = if letter == "x" or letter == "o" then "0" else " " end
      out[#out + 1] = " " .. fill:rep(width - #text) .. text
    end
    return table.concat(out)
  end
end

local function od(command: Command): integer
  local options = command:options("A:t:N:j:w:vbcdoxsi", { ["address-radix"] = "A", format = "t", ["read-bytes"] = "N", ["skip-bytes"] = "j", width = "w", ["output-duplicates"] = "v" })
  local names: {string: string} = { b = "o1", c = "c", d = "u2", o = "o2", x = "x2", s = "d2", i = "d4" }
  local kinds: mut {function(string): string} = {}
  local n = 0
  for _, letter in ipairs(options.order) do
    if names[letter] ~= nil then
      local kind = od_kind(command, names[letter]!)
      kinds[#kinds + 1] = kind
    elseif letter == "t" then
      n = n + 1
      for one in ((options.every["t"] or {})[n] or ""):gmatch("[acdoux][%dCSIL]*z?") do
        local kind = od_kind(command, one)
        kinds[#kinds + 1] = kind
      end
    end
  end
  if #kinds == 0 then kinds = { od_kind(command, "o2") } end
  local radix = options.values["A"] or "o"
  local address = if radix == "n" then nil elseif radix == "d" then "%07d" elseif radix == "x" then "%06x" else "%07o" end
  local skip = command:size(options.values["j"] or "0")
  local most: integer? = if options.values["N"] ~= nil then command:size(options.values["N"]!) else nil end
  local width = math.max(1, command:count(options, "w", 16))
  local function place(at: integer): string
    return if address == nil then "" else string.format(address, at + skip) end
  end
  local size = rows(bytes_of(command, options.words, skip, most), width, not options:has("v"), function(at: integer, row: string | false)
    if row == false then
      command.out:write("*\n")
      return
    end
    for i, kind in ipairs(kinds) do
      local head = place(at)
      command.out:write((if i == 1 then head else (" "):rep(#head) end) .. kind(row) .. "\n")
    end
  end)
  if address ~= nil then command.out:write(place(size) .. "\n") end
  return command.status
end

local function hexdump(command: Command): integer
  local options = command:options("Cn:s:vbcdox", { canonical = "C", length = "n", skip = "s", ["no-squeezing"] = "v" })
  local skip = command:size(options.values["s"] or "0")
  local most: integer? = if options.values["n"] ~= nil then command:size(options.values["n"]!) else nil end
  local canonical = options:has("C") or command.name == "hd"
  local kinds: {string: string} = { b = "o1", c = "c", d = "u2", o = "o2", x = "x2" }
  local kind = "x2"
  for _, letter in ipairs(options.order) do
    kind = kinds[letter] or kind
  end
  local give = od_kind(command, kind)
  local gap = if kind == "u2" or kind == "x2" then "   " elseif kind == "o2" then " " else "" end
  if kind == "x2" and not options:has("x") then gap = "" end
  local size = rows(bytes_of(command, options.words, skip, most), 16, not options:has("v"), function(at: integer, row: string | false)
    if row == false then
      command.out:write("*\n")
    elseif canonical then
      local parts: mut {string} = {}
      for i = 1, 16 do
        parts[#parts + 1] = (if i == 9 then "  " else " " end) .. (if i <= #row then string.format("%02x", row:byte(i) or 0) else "  " end)
      end
      command.out:write(string.format("%08x ", at + skip) .. table.concat(parts) .. "  |" .. shown(row) .. "|\n")
    else
      command.out:write(string.format("%07x", at + skip) .. (if gap == "" then give(row) else (give(row):gsub(" +", function(blanks: string): string return blanks .. gap end)) end) .. "\n")
    end
  end)
  if size > 0 then
    command.out:write(string.format(if canonical then "%08x\n" else "%07x\n" end, size + skip))
  end
  return command.status
end

local function xxd(command: Command): integer
  local options = command:options("rpl:s:c:g:ui", { len = "l", seek = "s", cols = "c", groupsize = "g", revert = "r", postscript = "p", include = "i" })
  if #options.words > 2 then command:misused("give one file, and one to write") end
  local from, to = options.words[1] or "-", options.words[2]
  local out = if to ~= nil then command:create(to).output or command.out else command.out end
  if options:has("r") then
    command:each({ from }, function(input: Commands.Input, _: string)
      while true do
        local line = input:line()
        if line == false then break end
        local hex = line
        if not options:has("p") then
          hex = line:gsub("^%s*%x+:%s?", "")
          hex = (hex:match("^(.-)  ") or hex)
        end
        out:write((hex:gsub("%s", ""):gsub("(%x%x)", function(pair: string): string
          return string.char(math.tointeger(tonumber(pair, 16)) or 0)
        end)))
        Flow.breathe()
      end
    end)
    out:flush()
    return command.status
  end
  local plain, listed = options:has("p"), options:has("i")
  local width = math.max(1, command:count(options, "c", if plain then 30 elseif listed then 12 else 16 end))
  local group = math.max(1, command:count(options, "g", 2))
  local form = if options:has("u") then "%02X" else "%02x" end
  local skip = command:size(options.values["s"] or "0")
  local most: integer? = if options.values["l"] ~= nil then command:size(options.values["l"]!) else nil end
  local size = rows(bytes_of(command, { from }, skip, most), width, false, function(at: integer, row: string | false)
    if row == false then return end
    local parts: mut {string} = {}
    if listed then
      for i = 1, #row do
        parts[#parts + 1] = "0x" .. string.format(form, row:byte(i) or 0)
      end
      out:write((if at > 0 then ",\n  " else "  " end) .. table.concat(parts, ", "))
      return
    end
    for i = 1, if plain then #row else width end do
      parts[#parts + 1] = if i <= #row then string.format(form, row:byte(i) or 0) else "  " end
      if not plain and (i % group == 0 or i == width) then parts[#parts + 1] = " " end
    end
    out:write(if plain then table.concat(parts) .. "\n" else string.format("%08x: ", at + skip) .. table.concat(parts) .. " " .. shown(row) .. "\n" end)
  end)
  if listed and size > 0 then out:write("\n") end
  out:flush()
  return command.status
end

--- Comparing.

local function cmp(command: Command): integer
  local options = command:options("sln:", { silent = "s", quiet = "s", verbose = "l", bytes = "n" })
  local first, second = options.words[1], options.words[2] or "-"
  if first == nil then command:misused("give two files") end
  local one, two = command:begin(first), command:begin(second)
  if one == nil or two == nil or one.input == nil or two.input == nil then return 2 end
  local a, b = one.input!, two.input!
  local left: integer? = if options.values["n"] ~= nil then command:size(options.values["n"]!) else nil end
  local at, line = 0, 1
  local status = 0
  while left == nil or left > 0 do
    Flow.breathe()
    local size = if left ~= nil then math.min(left, 65536) else 65536 end
    local x, y = a:take(size), b:take(size)
    if x == y then
      if x == "" then break end
      local _, count = x:gsub("\n", "")
      line = line + count
      at = at + #x
      if left ~= nil then left = left - #x end
      continue
    end
    for i = 1, math.min(#x, #y) do
      local p, q = x:byte(i) or 0, y:byte(i) or 0
      if p ~= q then
        status = 1
        if options:has("s") then return 1 end
        if not options:has("l") then
          command.out:write(first .. " " .. second .. " differ: byte " .. tostring(at + i) .. ", line " .. tostring(line) .. "\n")
          return 1
        end
        command.out:write(string.format("%d %3o %3o\n", at + i, p, q))
      elseif p == 10 then
        line = line + 1
      end
    end
    at = at + math.min(#x, #y)
    if #x ~= #y then
      if not options:has("s") then
        command:say("EOF on " .. (if #x < #y then first else second end))
      end
      return 1
    end
    if left ~= nil then left = left - #x end
  end
  return status
end

--- `text` cut into lines, each with its end.
local function lines_of(text: string): {string}
  local out: mut {string} = {}
  for line in text:gmatch("[^\n]*\n?") do
    if line ~= "" then out[#out + 1] = line end
  end
  return out
end

local function span(start: integer, count: integer): string
  if count == 0 then return tostring(start) end
  return if count == 1 then tostring(start) else tostring(start) .. "," .. tostring(start + count - 1) end
end

local function diff(command: Command): integer
  local options = command:options("uU:qrNsiwbBaTtL:p", { unified = "u", brief = "q", recursive = "r", ["new-file"] = "N", ["report-identical-files"] = "s", ["ignore-case"] = "i",
    ["ignore-all-space"] = "w", ["ignore-space-change"] = "b", ["ignore-blank-lines"] = "B", text = "a", label = "L" })
  if #options.words ~= 2 then command:misused("give two files or two directories") end
  local context = if options:has("U") then command:size(options.values["U"] or "3") elseif options:has("u") then 3 else 0 end
  local unified = options:has("u") or options:has("U")
  local status = 0

  local function alike(text: string): string
    local out = text
    if options:has("i") then out = out:lower() end
    if options:has("w") then
      out = out:gsub("[ \t\r]+", "")
    elseif options:has("b") then
      out = out:gsub("[ \t\r]+", " "):gsub(" \n", "\n")
    end
    return out
  end
  local function files(first: string, second: string, title: string?)
    local none_first, none_second = command:stat(first) == nil and first ~= "-", command:stat(second) == nil and second ~= "-"
    local a = if none_first and options:has("N") then "" else command:read(first) end
    local b = if none_second and options:has("N") then "" else command:read(second) end
    if a == nil or b == nil then
      status = 2
      return
    end
    if a == b then
      if options:has("s") then
        command.out:write("Files " .. first .. " and " .. second .. " are identical\n")
      end
      return
    end
    local hunks = Diff.lines(alike(a), alike(b), { context = context })
    if #hunks == 0 then return end
    if options:has("B") then
      local real = false
      for _, hunk in ipairs(hunks) do
        for _, line in ipairs(hunk.lines) do
          real = real or (line.op ~= "context" and line.text:find("%S") ~= nil)
        end
      end
      if not real then return end
    end
    status = math.max(status, 1)
    if options:has("q") or ((String.contains(a, "\0") or String.contains(b, "\0")) and not options:has("a")) then
      command.out:write((if options:has("q") then "Files " else "Binary files " end) .. first .. " and " .. second .. " differ\n")
      return
    end
    if title ~= nil then command.out:write(title) end
    -- The lines as they are, which `alike` may have changed.
    local old, new = lines_of(a), lines_of(b)
    local function put(mark: string, line: string)
      command.out:write(mark .. line .. (if line:sub(-1) == "\n" then "" else "\n\\ No newline at end of file\n" end))
    end
    if unified then
      local labels = options.every["L"] or {}
      local function head(mark: string, name: string, label: string?): string
        if label ~= nil then return mark .. " " .. label .. "\n" end
        local at = command:stat(name)
        local time = if at == nil then "1970-01-01 00:00:00.000000000 +0000" else When.format(When.of(at, "m"), "%Y-%m-%d %H:%M:%S.%N %z", When.zone(command.host:get("TZ"))) end
        return mark .. " " .. name .. "\t" .. time .. "\n"
      end
      command.out:write(head("---", first, labels[1]) .. head("+++", second, labels[2]))
    end
    for _, hunk in ipairs(hunks) do
      local i, j = hunk.old_start, hunk.new_start
      if hunk.old_count == 0 then i = i + 1 end
      if hunk.new_count == 0 then j = j + 1 end
      if unified then
        local function range(start: integer, count: integer): string
          return tostring(start) .. (if count == 1 then "" else "," .. tostring(count) end)
        end
        command.out:write("@@ -" .. range(hunk.old_start, hunk.old_count) .. " +" .. range(hunk.new_start, hunk.new_count) .. " @@\n")
      else
        local kind = if hunk.old_count == 0 then "a" elseif hunk.new_count == 0 then "d" else "c" end
        command.out:write(span(hunk.old_start, hunk.old_count) .. kind .. span(hunk.new_start, hunk.new_count) .. "\n")
      end
      local parted = false
      for _, line in ipairs(hunk.lines) do
        if line.op == "add" then
          if not unified and hunk.old_count > 0 and not parted then
            command.out:write("---\n")
            parted = true
          end
          put(if unified then "+" else "> " end, new[j] or "")
          j = j + 1
        elseif line.op == "del" then
          put(if unified then "-" else "< " end, old[i] or "")
          i = i + 1
        else
          put(" ", new[j] or "")
          i, j = i + 1, j + 1
        end
      end
    end
  end
  local function names_of(name: string, there: boolean): {string}
    local none: {string} = {}
    return if there then command:names(name) or none else none end
  end
  local function either(first: string, second: string, below: boolean)
    local a, b = command:stat(first), command:stat(second)
    local one, two = a ~= nil and a.kind == "dir", b ~= nil and b.kind == "dir"
    -- With -N a directory that one side has stands beside an empty one.
    if (one and two) or (below and ((one and b == nil) or (two and a == nil))) then
      if below and not options:has("r") then
        command.out:write("Common subdirectories: " .. first .. " and " .. second .. "\n")
        return
      end
      local all: mut {string: boolean} = {}
      for _, name in ipairs(names_of(first, a ~= nil)) do
        all[name] = true
      end
      for _, name in ipairs(names_of(second, b ~= nil)) do
        all[name] = true
      end
      local sorted: mut {string} = {}
      for name in pairs(all) do
        sorted[#sorted + 1] = name
      end
      table.sort(sorted)
      for _, name in ipairs(sorted) do
        local x, y = command:join(first, name), command:join(second, name)
        local p, q = command:stat(x), command:stat(y)
        if (p == nil or q == nil) and not options:has("N") then
          command.out:write("Only in " .. (if p == nil then second else first end) .. ": " .. name .. "\n")
          status = math.max(status, 1)
        elseif (p ~= nil and p.kind == "dir") or (q ~= nil and q.kind == "dir") then
          if p ~= nil and q ~= nil and p.kind ~= q.kind then
            local function is(kind: string): string
              return if kind == "dir" then "directory" elseif kind == "file" then "regular file" else kind end
            end
            command.out:write("File " .. x .. " is a " .. is(p.kind) .. " while file " .. y .. " is a " .. is(q.kind) .. "\n")
            status = math.max(status, 1)
          else
            either(x, y, true)
          end
        else
          files(x, y, "diff " .. (if #options.order > 0 then "-" .. table.concat(options.order) .. " " else "" end) .. x .. " " .. y .. "\n")
        end
      end
    elseif one and second ~= "-" then
      files(command:join(first, command:base(second)), second, nil)
    elseif two and first ~= "-" then
      files(first, command:join(second, command:base(first)), nil)
    else
      files(first, second, nil)
    end
  end
  either(options.words[1] or "", options.words[2] or "", false)
  return math.max(status, if command.status ~= 0 then 2 else 0 end)
end

--- Where a file that a patch names is, with `above` before it: a name from a patch stays in the directory the command works
--- in, no link takes it out of there, and it is not in `.git`, where a hook would run later. Any other name stops the command.
local function patched(command: Command, above: string, name: string): string
  local parts, trouble = RelativeName.parts(name)
  if parts == nil or #parts == 0 then
    local why = if trouble == "foreign" then "which holds a backslash or a drive letter" else "which is outside of this directory" end
    command:stop("the patch names `" .. name .. "`, " .. why, 2)
  end
  local step = above
  for _, part in ipairs(parts) do
    if RelativeName.is_git(part) then
      command:stop("the patch names `" .. name .. "`, which is git's own; name the file to patch it all the same", 2)
    end
    step = command:join(step, part)
    local one = command:stat(step, true)
    if one ~= nil and one.kind == "link" then
      command:stop("the patch names `" .. name .. "`, and `" .. step .. "` is a link; name the file to patch it all the same", 2)
    end
  end
  return step
end

--- A file as a patch finds it or leaves it: its text, its mode where one is to be set, and what it was on the disk, where
--- its owner is to stay.
local record Patched
  text: string
  mode?: integer
  at?: sys.Stat
end

--- The files a patch works on, held until the whole of it is read: a name that is refused then leaves every file as it was,
--- and a copy is of a file as it was before the patch, as git means it (so of a series that copies what an earlier patch of
--- it changed, each patch is to be applied by itself). False is a file that is not there.
local record Patching
  command: Command
  first: mut {string: Patched | false}
  now: mut {string: Patched | false}
  order: mut {string}
end

--- A copy that `-R` is to remove: where it is, the file there, what it is a copy of, and the text that makes it one.
local record Uncopied
  path: string
  file: Patched
  source: string
  text: string
end

--- The file at `path` as the patch has it so far. Nil, having said why, where it cannot be read or is no file.
local function held(run: Patching, path: string): (Patched | false)?
  local known = run.now[path]
  if known ~= nil then return known end
  local command = run.command
  local at = command:stat(path)
  local found: Patched | false = false
  if at ~= nil then
    if at.kind ~= "file" then
      command:say(path .. ": it is a " .. at.kind .. ", and only files are patched")
      return nil
    end
    local text = command:read(path)
    if text == nil then return nil end
    found = { text = text, mode = at.mode & 0xfff, at = at }
  end
  run.first[path], run.now[path] = found, found
  run.order[#run.order + 1] = path
  return found
end

--- Writes `file` to `path`. New bytes get a set-user bit only once they belong to the user it is of.
local function write_patched(command: Command, path: string, file: Patched): boolean
  local mode = file.mode
  local ok, trouble = Fs.write(command:path(path), file.text, if mode ~= nil then mode & 0x1ff else nil end)
  if not command:did(path, ok, trouble) then return false end
  local at = file.at
  if at ~= nil and mode ~= nil then
    command:give(path, { ...at, mode = mode })
    local now = command:stat(path)
    if now ~= nil and now.uid == at.uid and now.gid == at.gid and (now.mode & 0xfff) ~= mode then
      local _, _, _ = sys.chmod(command:path(path), mode)
    end
  end
  return true
end

--- Makes the directories above `path`, and adds each to `made`.
local function make_above(command: Command, path: string, made: mut {string}): boolean
  local dir = path:match("^(.*)/[^/]*$")
  if dir == nil or dir == "" then return true end
  local above = ""
  for part in (dir .. "/"):gmatch("([^/]*)/") do
    above = above .. part
    if above ~= "" and command:stat(above) == nil then made[#made + 1] = above end
    above = above .. "/"
  end
  local ok, trouble = Fs.mkdirs(command:path(dir))
  return command:did(dir, ok, trouble)
end

--- A file set aside under another name.
local record Aside
  path: string
  kept: string
end

--- Writes what the patch made of the files, and removes those it moved or deleted. Where the patch changes more than one,
--- each is set aside under a name beside it until all are written, and gets its own name back where one is not: the text
--- that is on its way to a file may be nowhere else, and a rename needs no room on the disk.
local function put_patched(run: Patching)
  local command = run.command
  local changed: mut {string} = {}
  for _, path in ipairs(run.order) do
    if run.now[path] ~= run.first[path] then changed[#changed + 1] = path end
  end
  local aside: mut {Aside} = {}
  local whole = true
  local mark = "/.patch-" .. Rand.uuid()! .. "-"
  if #changed > 1 then
    for i, path in ipairs(changed) do
      if whole and run.first[path] ~= false then
        local kept = (path:match("^(.*)/[^/]*$") or ".") .. mark .. tostring(i)
        local ok, trouble = Fs.rename(command:path(path), command:path(kept))
        whole = command:did(path, ok, trouble)
        if whole then aside[#aside + 1] = { path = path, kept = kept } end
      end
    end
  end
  local dirs: mut {string} = {}
  local files: mut {string} = {}
  for _, path in ipairs(changed) do
    local made = run.now[path]
    if whole and made is Patched then
      whole = make_above(command, path, dirs) and write_patched(command, path, made)
      if whole then files[#files + 1] = path end
    elseif whole and #aside == 0 then
      local ok, trouble = Fs.remove(command:path(path))
      whole = command:did(path, ok, trouble)
    end
  end
  if whole then
    for _, one in ipairs(aside) do
      local ok, trouble = Fs.remove(command:path(one.kept))
      command:did(one.kept, ok, trouble)
    end
    return
  end
  for _, path in ipairs(files) do
    local ok, trouble = Fs.remove(command:path(path))
    command:did(path, ok, trouble)
  end
  for i = #dirs, 1, -1 do
    -- One that was not made, or holds what another program put there, stays.
    local _, _, _ = sys.rmdir(command:path(dirs[i]!))
  end
  local back = true
  for _, one in ipairs(aside) do
    local ok, trouble = Fs.rename(command:path(one.kept), command:path(one.path))
    if ok == nil then
      command:say(one.path .. " is now `" .. one.kept .. "`: " .. trouble.message)
      back = false
    end
  end
  if back then command:say("no file is changed") end
end

local function patch(command: Command): integer
  local options = command:options("p:Ri:Nfd:EsF:n", { strip = "p", reverse = "R", input = "i", forward = "N", ["dry-run"] = "n", directory = "d", ["remove-empty-files"] = "E", quiet = "s", fuzz = "F" })
  local text = command:read(options.values["i"] or options.words[2] or "-")
  if text == nil then return 2 end
  local strip = if options:has("p") then command:size(options.values["p"] or "0") else nil end
  local entries, why = Diff.parse(text, { strip = strip or 0 })
  if entries == nil then command:stop(why.message, 2) end
  if #entries == 0 then command:stop("the input holds no patch", 2) end
  local reverse = options:has("R")
  local fuzz = if options:has("F") then command:size(options.values["F"] or "2") else 2 end
  local above = options.values["d"] or ""
  local given = options.words[1]
  local run: Patching = { command = command, first = {}, now = {}, order = {} }
  local status = 0

  -- The name of an entry before it, or after it, where `-R` makes one the other.
  local function named(entry: Diff.Entry, after: boolean): string?
    local name = if after == reverse then entry.old_name else entry.new_name end
    if name == nil then return nil end
    -- With no count, nothing says what of the names to drop.
    local bare = entry.kind == "rename" or entry.kind == "copy" or name:sub(1, 1) == "/"
    return if strip == nil and bare then command:base(name) else name end
  end
  local function is_there(name: string): boolean
    local path = command:join(above, name)
    local known = run.now[path]
    return if known ~= nil then known ~= false else command:stat(path) ~= nil end
  end

  -- What a rename of the patch takes away, which another entry may write over; and what was written over so far.
  local leaves: mut {string: boolean} = {}
  local owed: mut {string: boolean} = {}
  for _, entry in ipairs(entries) do
    local old = named(entry, false)
    if given == nil and entry.kind == "rename" and old ~= nil then
      leaves[patched(command, above, old)] = true
    end
  end
  -- The copies that `-R` removes, each with what it is a copy of and the text that makes it one.
  local copies: mut {Uncopied} = {}

  for _, entry in ipairs(entries) do
    local old, new = named(entry, false), named(entry, true)
    local written = if reverse then entry.old_mode else entry.new_mode end
    local moves = given == nil and (entry.kind == "rename" or entry.kind == "copy")
    local uncopies = moves and entry.kind == "copy" and reverse
    local target = given or old or new
    if given == nil and not moves then
      if old == nil or not is_there(old) then target = new or old end
      if strip == nil and target ~= nil and not is_there(target) and is_there(command:base(target)) then
        target = command:base(target)
      end
    end
    if target == nil or (moves and (old == nil or new == nil)) then
      command:stop("the patch names no file", 2)
    end
    local path = if given ~= nil then command:join(above, given) else patched(command, above, target) end
    local result = if moves then patched(command, above, new or "") else path end
    if moves and result == path then
      command:stop("the patch moves or copies `" .. path .. "` to itself", 2)
    end
    if written ~= nil and (written:sub(1, 2) == "12" or written:sub(1, 2) == "16") then
      command:say(result .. ": the patch makes a link or a submodule, and only files are patched")
      status = 1
      continue
    end
    local now = held(run, path)
    local there: (Patched | false)? = false
    if result ~= path and not uncopies then there = held(run, result) end
    if now == nil or there == nil then
      status = 1
      continue
    end
    -- What moved here since, or what the patch made of it, is not what it copies.
    local before = now
    if moves and (owed[path] == true or (entry.kind == "copy" and not reverse)) then
      local original = run.first[path]
      if original is Patched then before = original end
    end
    local first = entry.hunks[1]
    local covers = if first == nil then 1 elseif reverse then first.new_count + first.new_start else first.old_count + first.old_start end
    -- Lines put into nothing make a file, whatever names the patch gives it.
    local makes = not moves and (old == nil or (#entry.hunks == 1 and covers == 0))
    if (old == nil and before is Patched and before.text ~= "") or (there ~= false and (leaves[result] ~= true or there ~= run.first[result])) then
      command:say(result .. ": the patch makes this file, and it is there already")
      status = 1
      continue
    end
    if before == false and not makes then
      command:say("no file `" .. path .. "` to patch")
      status = 1
      continue
    end
    if not options:has("s") then
      local from = if not moves or uncopies then "" elseif entry.kind == "copy" then " (copied from " .. path .. ")" else " (renamed from " .. path .. ")" end
      command.out:write((if options:has("n") then "checking file " else "patching file " end) .. (if uncopies then path else result end) .. from .. "\n")
    end
    local was = if before is Patched then before.text else "" end
    local done = Diff.apply(was, entry.hunks, { fuzz = fuzz, reverse = reverse })
    for _, reject in ipairs(done.rejects) do
      command:say(path .. ": " .. reject.message)
      status = 1
    end
    local after = done.text
    if after == nil then
      if #done.rejects > 0 then command:say(path .. " is as it was") end
      continue
    end
    if uncopies then
      if now is Patched then
        copies[#copies + 1] = { path = path, file = now, source = result, text = after }
      end
      continue
    end
    if after ~= "" and new == nil then
      command:say(path .. " has more in it than the patch deletes, and is kept")
      status = 1
    end
    if after == "" and (new == nil or (options:has("E") and not moves)) then
      run.now[result] = false
    else
      -- A mode from a patch says who may read, write and run the file, and nothing more; and new text runs as no other user.
      local mode: integer? = nil
      if written ~= nil then
        mode = (math.tointeger(tonumber(written, 8)) or 0x1a4) & 0x1ff
      elseif before is Patched and before.mode ~= nil then
        mode = before.mode! & (if after == was and entry.kind ~= "copy" then 0xfff else 0x1ff end)
      end
      if there ~= false then owed[result] = true end
      run.now[result] = { text = after, mode = mode, at = if before is Patched and entry.kind ~= "copy" then before.at else nil end }
    end
    if entry.kind == "rename" and result ~= path then
      if owed[path] == true then owed[path] = nil else run.now[path] = false end
    end
  end
  for _, copy in ipairs(copies) do
    local of = held(run, copy.source)
    if of is Patched and of.text == copy.text and run.now[copy.path] == copy.file then
      run.now[copy.path] = false
    else
      command:say(copy.path .. " is no longer a copy of " .. copy.source .. ", and is kept")
      status = 1
    end
  end
  local lost = next(owed)
  if lost ~= nil then
    command:stop("the patch writes over `" .. lost .. "` and did not move it; no file is changed", 1)
  end
  if not options:has("n") then put_patched(run) end
  return math.max(status, command.status)
end

--- Copying by blocks, cutting in parts, and what a file is.

local function dd(command: Command): integer
  local values: mut {string: string} = {}
  local known: {string: boolean} = { ["if"] = true, of = true, bs = true, ibs = true, obs = true, count = true, skip = true, seek = true, conv = true, status = true, iflag = true, oflag = true }
  for _, text in ipairs(command.args) do
    local name, value = text:match("^(%w+)=(.*)$")
    if name == nil or value == nil or known[name] == nil then
      command:misused("no operand `" .. text .. "`")
    end
    values[name] = value
  end
  local function size(name: string, otherwise: integer): integer
    local text = values[name]
    return if text == nil then otherwise else command:size(text) end
  end
  local block = size("bs", size("ibs", 512))
  if block < 1 then command:stop("a block has at least 1 byte") end
  local conv: mut {string: boolean} = {}
  for one in (values["conv"] or ""):gmatch("[^,]+") do
    if one ~= "notrunc" and one ~= "sync" and one ~= "ucase" and one ~= "lcase" and one ~= "noerror" and one ~= "fsync" and one ~= "swab" then
      command:stop("no conversion `" .. one .. "`")
    end
    conv[one] = true
  end
  local began = Clock.monotonic_ns()
  local open = command:begin(values["if"] or "-")
  if open == nil or open.input == nil then return 1 end
  local input = open.input!
  for _ = 1, size("skip", 0) do
    if input:take(block) == "" then break end
  end
  local most: integer? = if values["count"] ~= nil then size("count", 0) else nil end
  local target = values["of"]
  local seek = size("seek", 0) * size("bs", size("obs", 512))
  local out: Flow.Open
  if target == nil then
    out = Flow.writer(command.out)
  elseif seek == 0 and conv["notrunc"] == nil then
    out = command:create(target)
  else
    out = command:amend(target, seek, conv["notrunc"] == true)
  end
  local full, partial, total = 0, 0, 0
  while most == nil or full + partial < most do
    local text = input:take(block)
    if text == "" then break end
    if #text == block then full = full + 1 else partial = partial + 1 end
    if conv["sync"] == true then text = text .. ("\0"):rep(block - #text) end
    if conv["ucase"] == true then
      text = text:upper()
    elseif conv["lcase"] == true then
      text = text:lower()
    end
    if conv["swab"] == true then text = text:gsub("(.)(.)", "%2%1") end
    total = total + #text
    out.output!:write(text)
    Flow.breathe()
  end
  out.output!:flush()
  if target ~= nil then out:drop() end
  if values["status"] ~= "none" then
    local count = tostring(full) .. "+" .. tostring(partial)
    command.err:write(count .. " records in\n" .. count .. " records out\n")
    if values["status"] ~= "noxfer" then
      command.err:write(string.format("%d bytes copied, %.3f seconds\n", total, (Clock.monotonic_ns() - began) / 1e9))
    end
  end
  return command.status
end

local function split(command: Command): integer
  local args: mut {string} = {}
  for _, one in ipairs(command.args) do
    local lines = one:match("^%-(%d+)$")
    args[#args + 1] = if lines ~= nil then "-l" .. lines else one end
  end
  local options = Commands.with(command, args):options("l:b:a:d", { lines = "l", bytes = "b", ["suffix-length"] = "a", ["numeric-suffixes"] = "d" })
  local prefix = options.words[2] or "x"
  local width = math.max(1, command:count(options, "a", 2))
  local open = command:begin(options.words[1] or "-")
  if open == nil or open.input == nil then return 1 end
  local input = open.input!
  local n = 0
  local letters = if options:has("d") then "0123456789" else "abcdefghijklmnopqrstuvwxyz" end
  local function create(): Flow.Open
    local left = n
    local suffix = ""
    for _ = 1, width do
      local at = left % #letters + 1
      suffix = letters:sub(at, at) .. suffix
      left = left // #letters
    end
    if left > 0 then command:stop("the names that -a allows are all used") end
    n = n + 1
    return command:create(prefix .. suffix)
  end
  local bytes: integer? = if options:has("b") then command:size(options.values["b"] or "1") else nil end
  local lines = command:count(options, "l", 1000)
  if (bytes or 1) < 1 or lines < 1 then command:stop("a part has at least 1 line or byte") end
  while true do
    local first: string | false = false
    local whole = true
    if bytes ~= nil then
      local text = input:take(bytes)
      first = if text == "" then false else text end
    else
      first, whole = input:line()
    end
    if first == false then break end
    local to = create()
    local output = to.output!
    output:write(first .. (if bytes == nil and whole then "\n" else "" end))
    if bytes == nil then
      for _ = 2, lines do
        local line, ended = input:line()
        if line == false then break end
        output:write(line .. (if ended then "\n" else "" end))
      end
    end
    output:flush()
    to:drop()
    Flow.breathe()
  end
  return command.status
end

--- What begins a file of a kind: `{ where, bytes, what it is }`.
local MAGIC <const>: {{at: integer, bytes: string, what: string}} = {
  { at = 1, bytes = "\127ELF", what = "ELF" }, { at = 1, bytes = "\137PNG\r\n\26\n", what = "PNG image data" }, { at = 1, bytes = "\255\216\255", what = "JPEG image data" },
  { at = 1, bytes = "GIF8", what = "GIF image data" }, { at = 9, bytes = "WEBP", what = "WebP image data" }, { at = 1, bytes = "%PDF-", what = "PDF document" },
  { at = 1, bytes = "PK\3\4", what = "Zip archive data" }, { at = 1, bytes = "PK\5\6", what = "Zip archive data (empty)" }, { at = 1, bytes = "\31\139", what = "gzip compressed data" },
  { at = 1, bytes = "BZh", what = "bzip2 compressed data" }, { at = 1, bytes = "\2537zXZ\0", what = "XZ compressed data" }, { at = 1, bytes = "(\181/\253", what = "Zstandard compressed data" },
  { at = 258, bytes = "ustar", what = "POSIX tar archive" }, { at = 1, bytes = "SQLite format 3\0", what = "SQLite 3.x database" }, { at = 1, bytes = "\0asm", what = "WebAssembly (wasm) binary module" },
  { at = 1, bytes = "\207\250\237\254", what = "Mach-O 64-bit executable" }, { at = 1, bytes = "\202\254\186\190", what = "Mach-O universal binary" }, { at = 1, bytes = "\27Lua", what = "Lua bytecode" },
  { at = 1, bytes = "MZ", what = "PE/MS-DOS executable" }, { at = 1, bytes = "wOF2", what = "Web Open Font Format (Version 2)" }, { at = 1, bytes = "\0\1\0\0", what = "TrueType font data" },
  { at = 1, bytes = "OggS", what = "Ogg data" }, { at = 1, bytes = "ID3", what = "MP3 audio" }, { at = 1, bytes = "RIFF", what = "RIFF data" }, { at = 5, bytes = "ftyp", what = "ISO Media (MP4)" },
}

local function file(command: Command): integer
  local options = command:options("bLi", { brief = "b", dereference = "L" })
  if #options.words == 0 then command:misused("give a file") end
  for _, name in ipairs(options.words) do
    local at = command:stat(name, not options:has("L"))
    local what: string
    if at == nil then
      what = "cannot open: No such file or directory"
      command.status = 1
    elseif at.kind == "dir" then
      what = "directory"
    elseif at.kind == "link" then
      local to, _ = Fs.readlink(command:path(name))
      what = "symbolic link to " .. (to or "?")
    elseif at.kind == "fifo" then
      what = "fifo (named pipe)"
    elseif at.kind == "socket" then
      what = "socket"
    elseif at.kind ~= "file" then
      what = "special file"
    elseif at.size == 0 then
      what = "empty"
    else
      local open = command:begin(name)
      if open == nil or open.input == nil then continue end
      local head = open.input!:take(4096)
      open:drop()
      what = "data"
      local found: string? = nil
      for _, one in ipairs(MAGIC) do
        if found == nil and head:sub(one.at, one.at + #one.bytes - 1) == one.bytes then
          found = one.what
        end
      end
      local program = head:match("^#!%s*([^\n]+)")
      -- A character may be cut where the head ends.
      local text = head:gsub("[\xc0-\xff][\x80-\xbf]*$", "")
      if found ~= nil then
        what = found
      elseif program ~= nil then
        what = program .. " script text executable"
      elseif not String.contains(head, "\0") and utf8.len(text) ~= nil then
        local kind = if text:find("^%s*<[!hH][dDtT][oOmM]") ~= nil then "HTML document, " elseif text:find("^%s*<%?xml") ~= nil then "XML document, " elseif text:find('^%s*[{%[]%s*["%[{%d]') ~= nil then "JSON text data, " else "" end
        what = kind .. (if text:find("[\x80-\xff]") ~= nil then "UTF-8 Unicode text" else "ASCII text" end)
        if text:find("\r\n", 1, true) ~= nil then what = what .. ", with CRLF line terminators" end
      end
    end
    command.out:write((if options:has("b") then "" else name .. ": " end) .. what .. "\n")
  end
  return command.status
end

local DIGEST <const> = "[-c] [FILE]..."

local Data: Commands.Applets = {
  md5sum = { usage = DIGEST, about = "MD5 digests of files, or with -c check a list of them (not safe against forgery)", run = sums("unsafe-md5") },
  sha1sum = { usage = DIGEST, about = "SHA-1 digests of files, or with -c check a list of them (not safe against forgery)", run = sums("unsafe-sha1") },
  sha256sum = { usage = DIGEST, about = "SHA-256 digests of files, or with -c check a list of them", run = sums("sha256") },
  sha384sum = { usage = DIGEST, about = "SHA-384 digests of files, or with -c check a list of them", run = sums("sha384") },
  sha512sum = { usage = DIGEST, about = "SHA-512 digests of files, or with -c check a list of them", run = sums("sha512") },
  sha3sum = { usage = "[-a 224|256|384|512] " .. DIGEST, about = "SHA-3 digests of files, or with -c check a list of them", run = sha3sum },
  cksum = { usage = "[FILE]...", about = "the POSIX checksum and size of files", run = cksum },
  od = { usage = "[-A d|o|x|n] [-t x1|c|...] [-j SKIP] [-N COUNT] [-v] [FILE]...", about = "show bytes in octal or another form", run = od },
  hexdump = { usage = "[-C] [-n COUNT] [-s SKIP] [-v] [FILE]...", about = "show bytes in hexadecimal; -C with their text", run = hexdump },
  hd = { usage = "[-n COUNT] [-s SKIP] [-v] [FILE]...", about = "show bytes in hexadecimal with their text", run = hexdump },
  xxd = { usage = "[-r] [-p] [-i] [-l COUNT] [-s SKIP] [-c WIDTH] [FILE [OUTPUT]]", about = "show bytes in hexadecimal, or with -r turn that back", run = xxd },
  cmp = { usage = "[-l] [-s] [-n COUNT] FILE [FILE]", about = "compare two files byte by byte", run = cmp },
  diff = { usage = "[-u] [-U LINES] [-qrNsiwbB] OLD NEW", about = "the lines in which two files or directories differ", run = diff },
  patch = { usage = "[-p COUNT] [-R] [-i PATCH] [--dry-run] [FILE]", about = "change files as a diff says", run = patch },
  dd = { usage = "[if=FILE] [of=FILE] [bs=SIZE] [count=N] [skip=N] [seek=N] [conv=notrunc,sync,...]", about = "copy by blocks", run = dd },
  split = { usage = "[-l LINES] [-b SIZE] [-a LENGTH] [-d] [FILE [PREFIX]]", about = "cut a file in parts", run = split },
  file = { usage = "[-bL] FILE...", about = "tell what files are by what they hold", run = file },
}

return Data
