--- Reads Teal files in copies of the process ([`internal.build.compile_fanout`]) for `cosmic fix`: what
--- [`internal.build.fix.read`] reads off each, kept in the check memo ([`internal.build.check_memo`]) under the key the run
--- looks it up by. A cold run over the tree otherwise parses and reads its 1800 files one after another in one process,
--- some 22 s on four cores, which the copies cut to some 7 s.
local FixRead = require("internal.build.fix.read")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local ReadMemo = require("internal.build.fix.read_memo")
local Sqlite = require("cosmic.sqlite")
local SyntaxNode = require("internal.build.syntax_node")
local check_memo = require("internal.build.check_memo")
local fanout = require("internal.build.compile_fanout")

local record ReadFan
  --- Reads each of `due`, triples of a file's name, its text and the key of its read, in copies of this process, as a run
  --- over the whole tree reads it, and keeps each read in `memo` under `kind` and its key, so the run's
  --- own look-up of it is a hit. A copy leaves its reads in a file of its own, and nothing else of a copy reaches the
  --- run: a file a copy did not read, or could not parse, the run reads itself. Returns how many reads it kept.
  fan: function(memo: Sqlite.Handle, kind: string, due: {{string}}): integer
end

--- What one copy holds beyond the process it was forked from, as [`fanout.copies`] counts it: the tree of the file it
--- reads and what the read makes of it, counted as [`internal.build.fix.laid`]'s fan counts a copy.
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

function ReadFan.fan(memo: Sqlite.Handle, kind: string, due: {{string}}): integer
  local copies = fanout.copies(#due, Proc.cpu_count(), COPY_BYTES)
  if copies == 0 then return 0 end
  local dir, _ = Fs.mkdtemp("cosmic-reads-")
  if dir == nil then return 0 end
  local ran = fanout.run(copies, function(copy: integer)
    local out: mut {string} = {}
    for index = copy, #due, copies do
      local one = assert(due[index], "an index within the list is a file")
      local file, source, key = one[1] or "", one[2] or "", one[3] or ""
      -- A file that does not parse, or that a read raises on, is the run's to tell, and costs the copy none of its others.
      local done, value = pcall(function(): string?
        local chunk, _ = SyntaxNode.parse(source, file)
        if chunk == nil then return nil end
        return ReadMemo.encode(FixRead.off(file, chunk, source, {}, {}, true))
      end)
      if done and value ~= nil then
        out[#out + 1] = framed(key) .. framed(value)
      end
    end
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
        check_memo.put(memo, kind, key, value)
        kept = kept + 1
        at = after_value
      end
    end
  end
  local _, _ = Fs.remove_tree(dir)
  return kept
end

return ReadFan
