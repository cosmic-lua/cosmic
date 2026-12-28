--- Reads Teal files in copies of the process ([`internal.build.memo_fan`]) for `cosmic fix`. Each copy runs
--- [`internal.build.fix.read`] and stores the result in [`internal.build.check_memo`] under the key the run looks up.
--- Without this, a cold run parses and reads all 1800 files sequentially in one process (about 22 s on four cores);
--- the copies cut that to about 7 s.
local FixRead = require("internal.build.fix.read")
local MemoFan = require("internal.build.memo_fan")
local ReadMemo = require("internal.build.fix.read_memo")
local Sqlite = require("cosmic.sqlite")
local SyntaxNode = require("lang.syntax_node")
local check_memo = require("internal.build.check_memo")

local record ReadFan
  --- Reads each entry of `due` (a triple of file name, text and read key) in copies of this process, as a whole-tree
  --- run would, and stores each read in `memo` under `kind` and its key so the run's own lookup hits. Each copy
  --- writes its reads to its own file and shares nothing else with the run. The run itself reads any file a copy did
  --- not read or could not parse. Returns the number of reads stored.
  fan: function(memo: Sqlite.Handle, kind: string, due: {{string}}): integer
end

function ReadFan.fan(memo: Sqlite.Handle, kind: string, due: {{string}}): integer
  return MemoFan.fan(#due, function(pieces: {integer}, keep: function(key: string, value: string))
    for _, index in ipairs(pieces) do
      local one = assert(due[index], "an index within the list is a file")
      local file, source, key = one[1] or "", one[2] or "", one[3] or ""
      -- Leave parse failures and read errors for the main run to report, without failing the copy's other files.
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
