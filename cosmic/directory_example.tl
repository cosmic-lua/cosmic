--- Worked examples for [`cosmic.directory`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test -- see doc/design.md's `examples` table.

local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A note that the program holds, as a file: a read gives what it is now, and a write replaces it.
function Example.serve()
  local dir = assert(Fs.mkdtemp("directory-"))
  Poll.run(function()
    local note = "hello\n"
    local files <close> = assert(Directory.serve(dir .. "/notes", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "today" } end }
      elseif path == "today" then
        return {
          read = function(): string return note end,
          write = function(data: string): true
            note = data
            return true
          end,
        }
      end
      return nil
    end))
    assert(Fs.read(dir .. "/notes/today") == "hello\n")
    assert(Fs.write(dir .. "/notes/today", "bye\n"))
    assert(note == "bye\n")
    files:close()
  end)
  assert(Fs.remove_tree(dir))
end

return Example
