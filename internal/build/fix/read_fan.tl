--- Reads Teal files in copies of the process ([`internal.build.fix.memo_fan`]) for `cosmic fix`: what
--- [`internal.build.fix.read`] reads off each, kept in the check memo ([`internal.build.check_memo`]) under the key the run
--- looks it up by. A cold run over the tree otherwise parses and reads its 1800 files one after another in one process,
--- some 22 s on four cores, which the copies cut to some 7 s.
local FixRead = require("internal.build.fix.read")
local MemoFan = require("internal.build.fix.memo_fan")
local ReadMemo = require("internal.build.fix.read_memo")
local Sqlite = require("cosmic.sqlite")
local SyntaxNode = require("internal.build.syntax_node")
local check_memo = require("internal.build.check_memo")

local record ReadFan
  --- Reads each of `due`, triples of a file's name, its text and the key of its read, in copies of this process, as a run
  --- over the whole tree reads it, and keeps each read in `memo` under `kind` and its key, so the run's
  --- own look-up of it is a hit. A copy leaves its reads in a file of its own, and nothing else of a copy reaches the
  --- run: a file a copy did not read, or could not parse, the run reads itself. Returns how many reads it kept.
  fan: function(memo: Sqlite.Handle, kind: string, due: {{string}}): integer
end

function ReadFan.fan(memo: Sqlite.Handle, kind: string, due: {{string}}): integer
  return MemoFan.fan(#due, function(pieces: {integer}, keep: function(key: string, value: string))
    for _, index in ipairs(pieces) do
      local one = assert(due[index], "an index within the list is a file")
      local file, source, key = one[1] or "", one[2] or "", one[3] or ""
      -- A file that does not parse, or that a read raises on, is the run's to tell, and costs the copy none of its others.
      local done, value = pcall(function(): string?
        local chunk, _ = SyntaxNode.parse(source, file)
        if chunk == nil then return nil end
        return ReadMemo.encode(FixRead.off(file, chunk, source, {}, {}, true))
      end)
      if done and value ~= nil then keep(key, value) end
    end
  end, function(key: string, value: string)
    check_memo.put(memo, kind, key, value)
  end)
end

return ReadFan
