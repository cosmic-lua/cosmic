--- Works out rows of the check memo ([`internal.build.check_memo`]) in copies of the process
--- ([`internal.build.compile_fanout`]), for a run of `cosmic fix` with many files the memo does not hold: the run then has
--- each file's row and does not work it out. A copy leaves its rows in a file of its own, and nothing else of a copy reaches the run.
--- So what a copy did not keep, the run works out itself.
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local fanout = require("internal.build.compile_fanout")

local record MemoFan
  --- Has copies of this process do `count` pieces of work, where there are enough of them for copies
  --- ([`fanout.copies`]). `work` runs in each copy, with the pieces that are its own, by number from 1, and calls `keep`
  --- with the key and the value of each row. `put` is then called in this process with each row, and the number of rows
  --- is returned. `least`, when given, is the fewest pieces a copy is made for, as [`fanout.copies`] takes it.
  fan: function(count: integer, work: function(pieces: {integer}, keep: function(key: string, value: string)),
                put: function(key: string, value: string), least?: integer): integer
end

--- What one copy holds beyond the process it was forked from, as [`fanout.copies`] counts it: the tree of the file it
--- reads and what the work makes of it, counted as [`internal.build.fix.laid`]'s fan counts a copy.
local COPY_BYTES <const> = 512 * 1024 * 1024

--- `text` with its length before it, so that any bytes can follow it.
local function framed(text: string): string
  return tostring(#text) .. ":" .. text
end

--- The text framed at `at` in `text` ([`framed`]) and where the next one starts; 0 for where past the last.
local function unframed(text: string, at: integer): string, integer
  local digits = text:match("^(%d+):", at)
  if digits == nil then return "", 0 end
  local from = at + #digits + 1
  local size = math.tointeger(tonumber(digits)) or 0
  if from + size - 1 > #text then return "", 0 end
  return text:sub(from, from + size - 1), from + size
end

function MemoFan.fan(count: integer, work: function(pieces: {integer}, keep: function(key: string, value: string)),
                     put: function(key: string, value: string), least?: integer): integer
  local copies = fanout.copies(count, Proc.cpu_count(), COPY_BYTES, nil, least)
  if copies == 0 then return 0 end
  local dir, _ = Fs.mkdtemp("cosmic-memo-")
  if dir == nil then return 0 end
  local ran = fanout.run(copies, function(copy: integer)
    local pieces: mut {integer} = {}
    for index = copy, count, copies do
      pieces[#pieces + 1] = index
    end
    local out: mut {string} = {}
    work(pieces, function(key: string, value: string)
      local row = framed(key) .. framed(value)
      out[#out + 1] = row
    end)
    assert(Fs.write(dir .. "/" .. tostring(copy), table.concat(out)))
  end)
  local kept = 0
  for copy = 1, copies do
    if ran.ended[copy] == true then
      -- A copy's answers not read are worked out again where they are asked for.
      local written, _ = Fs.read(dir .. "/" .. tostring(copy))
      local text = written or ""
      local at = 1
      while true do
        local key, after_key = unframed(text, at)
        if after_key == 0 then break end
        local value, after_value = unframed(text, after_key)
        if after_value == 0 then break end
        put(key, value)
        kept = kept + 1
        at = after_value
      end
    end
  end
  local _, _ = Fs.remove_tree(dir)
  return kept
end

return MemoFan
