--- Worked examples for [`cosmic.shell`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Fs = require("cosmic.fs")
local Shell = require("cosmic.shell")

local record Example
end

--- `grep -rn -C1 TODO` over the `.tl` files of a directory.
function Example.grep()
  local tmp = assert(Fs.mkdtemp("cosmic-shell-example-"))
  assert(Fs.mkdirs(tmp .. "/src/sub"))
  assert(Fs.write(tmp .. "/src/a.tl", "one\n-- TODO: two\nthree\n"))
  assert(Fs.write(tmp .. "/src/sub/b.tl", "nothing here\n"))
  assert(Fs.write(tmp .. "/src/notes.md", "TODO: not code\n"))
  local files = assert(Shell.find(tmp .. "/src", ".tl"))
  assert(#files == 2 and files[1] == tmp .. "/src/a.tl")
  local hits = assert(Shell.grep("TODO", files, { syntax = "plain", context = 1 }))
  for _, hit in ipairs(hits) do
    print(hit.line, hit.text) -- 2  -- TODO: two
  end
  local hit = assert(hits[1])
  assert(#hits == 1 and hit.path == files[1] and hit.line == 2)
  assert(hit.before[1] == "one" and hit.after[1] == "three")
  assert(Fs.remove_tree(tmp))
end

--- Lines ordered by the numbers they hold.
function Example.version_sort()
  local sorted = Shell.version_sort({ "b.tl:9", "a.tl:10", "a.tl:9" })
  print(table.concat(sorted, " ")) -- a.tl:9 a.tl:10 b.tl:9
  assert(table.concat(sorted, " ") == "a.tl:9 a.tl:10 b.tl:9")
end

return Example
