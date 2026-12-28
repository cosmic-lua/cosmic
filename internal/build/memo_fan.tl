--- Computes rows of the check memo ([`internal.build.check_memo`]) in copies of the process
--- ([`internal.build.compile_fanout`]) when `cosmic fix` runs on many files not in the memo, so the run has each
--- file's row without computing it itself. Each copy writes its rows to its own file, and nothing else from a copy
--- reaches the run. The run computes any row that a copy did not save.
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local fanout = require("internal.build.compile_fanout")

local record MemoFan
  --- Runs `count` pieces of work across copies of this process if there are enough pieces for copies
  --- ([`fanout.copies`]). Each copy runs `work` with its assigned pieces (numbered from 1) and calls `keep` with each
  --- row's key and value. This process then calls `put` with each row and returns the number of rows. When given,
  --- `least` is the minimum number of pieces a copy is made for, passed to [`fanout.copies`].
  fan: function(count: integer, work: function(pieces: {integer}, keep: function(key: string, value: string)),
                put: function(key: string, value: string), least?: integer): integer
end

--- What one copy holds beyond the process it was forked from, as [`fanout.copies`] counts it: the tree of the file it
--- reads and what the work makes of it, counted as [`internal.build.fix.laid`]'s fan counts a copy.
local COPY_BYTES <const> = 512 * 1024 * 1024

--- Returns `text` prefixed with its length, so any bytes can follow it.
local function framed(text: string): string
  return tostring(#text) .. ":" .. text
end

--- Returns the framed string ([`framed`]) starting at `at` in `text` and the index of the next entry, or `""` and 0
--- if past the last entry.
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
      -- Any rows from a copy that cannot be read are computed again when requested.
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
