--- Worked examples for [`cosmic.shell`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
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

--- `sed -i` on one file. A Lua pattern names a capture `%1`, a regular
--- expression names a group `$1`, and plain text names none.
function Example.sed()
  local tmp = assert(Fs.mkdtemp("cosmic-shell-example-"))
  local path = tmp .. "/config"
  assert(Fs.write(path, "port = 80\nhost = a.b\n"))
  assert(Shell.sed(path, "(%a+) = ", "%1: ") == 2)
  assert(Shell.sed(path, "\\b(\\d+)$", "${1}80", { syntax = "regex" }) == 1)
  assert(Shell.sed(path, "a.b", "c.d", { syntax = "plain" }) == 1)
  local text = assert(Fs.read(path))
  print(text)
  assert(text == "port: 8080\nhost: c.d\n", text)
  assert(Shell.sed(path, "absent", "x") == 0)
  assert(Fs.remove_tree(tmp))
end

--- The most common words of a text, as `sort | uniq -c | sort -rn | head -2`
--- finds them, but of equal counts the first by its bytes comes first.
function Example.top()
  local words: mut {string} = {}
  for word in ("the cat and the dog and the bird"):gmatch("%a+") do
    words[#words + 1] = word
  end
  local common = Shell.top(Shell.uniq(words), 2)
  for _, count in ipairs(common) do
    print(count.count, count.key) -- 3  the, then 2  and
  end
  assert(#common == 2 and assert(common[1]).key == "the" and assert(common[1]).count == 3)
  assert(assert(common[2]).key == "and" and assert(common[2]).count == 2)
end

--- Lines ordered by their bytes, by one field, and by the numbers they hold.
function Example.sort()
  local lines = { "b.tl:9", "a.tl:10", "a.tl:9" }
  assert(table.concat(Shell.sort(lines), " ") == "a.tl:10 a.tl:9 b.tl:9")
  local by_extension = Shell.sort({ "a.tl", "b.c", "c.md" }, function(name: string): string
    return name:match("[^.]*$") or name
  end)
  assert(table.concat(by_extension, " ") == "b.c c.md a.tl")
  local version = Shell.version_sort(lines)
  print(table.concat(version, " ")) -- a.tl:9 a.tl:10 b.tl:9
  assert(table.concat(version, " ") == "a.tl:9 a.tl:10 b.tl:9")
end

--- One SQL statement on a database file. Values are bound, never pasted into the
--- statement, so a quote in one is only a quote.
function Example.sqlite()
  local tmp = assert(Fs.mkdtemp("cosmic-shell-example-"))
  local db = tmp .. "/people.db"
  assert(Shell.sqlite(db, "create table people(name text, born integer)"))
  assert(Shell.sqlite(db, "insert into people values (?1, ?2)", { "O'Hara", 1928 }))
  assert(Shell.sqlite(db, "insert into people values (?1, ?2)", { "Ada", Json.null }))
  local rows = assert(Shell.sqlite(db, "select name, born from people order by name"))
  for _, row in ipairs(rows) do
    print(row["name"], if row["born"] == Json.null then "unknown" else row["born"] end)
  end
  assert(#rows == 2 and assert(rows[1])["name"] == "Ada" and assert(rows[1])["born"] == Json.null)
  assert(assert(rows[2])["name"] == "O'Hara" and assert(rows[2])["born"] == 1928)
  assert(Fs.remove_tree(tmp))
end

return Example
