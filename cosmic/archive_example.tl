--- Worked examples for [`cosmic.archive`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See the `examples` table in doc/design.md.

local Archive = require("cosmic.archive")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")

local record Example
end

--- Walks an archive entry by entry, regardless of format. Here it is a gzipped tar, which `open` detects from its
--- first bytes, not its name.
function Example.open()
  local dir = assert(Fs.mkdtemp("cosmic-archive-example-"))
  local path = dir .. "/release"
  local file = assert(Stream.create(path))
  local w = Tar.writer(Stream.transform_writer(file, (assert(Compress.encoder("gzip")))))
  assert(w:add_file("README", "read me first"))
  assert(w:close())

  local r = assert(Archive.open(path))
  local entry, why = r:next()
  assert(entry ~= nil, why)
  assert(entry ~= false, "the archive is empty")
  local body = assert(entry:open())
  local text = assert(Stream.read_all(body))
  print(entry.path, text)
  assert(entry.path == "README" and text == "read me first")
  assert(r:close())
  assert(Fs.remove_tree(dir))
end

--- Writes an archive in the format its name asks for, then reads it back. Here it is a zip, which stays out of `path`
--- until `close` commits it.
function Example.create()
  local dir = assert(Fs.mkdtemp("cosmic-archive-example-"))
  local path = dir .. "/site.zip"
  local w = assert(Archive.create(path))
  assert(w:add_dir("site"))
  assert(w:add_file("site/index.html", "<h1>hello</h1>"))
  assert(w:close())

  local entries = assert(Archive.list(path))
  for _, entry in ipairs(entries) do
    print(entry.path, entry.kind, entry.size)
  end
  local page = assert(entries[2])
  assert(#entries == 2 and page.path == "site/index.html" and page.size == 14)
  assert(Fs.remove_tree(dir))
end

--- Lists all entries from an archive reader at once. Reads the reader to its end and closes it, so the entries'
--- bodies are not available.
function Example.list()
  local out = Stream.collect()
  local w = Tar.writer(out)
  assert(w:add_file("README", "read me first"))
  assert(w:add_dir("docs"))
  assert(w:close())

  local reader = assert(Archive.open(Stream.from_string(out:result())))
  local entries = assert(Archive.list(reader))
  for _, entry in ipairs(entries) do
    print(entry.path, entry.kind, entry.size)
  end
  local readme, docs = assert(entries[1]), assert(entries[2])
  assert(#entries == 2 and readme.path == "README" and docs.kind == "dir")
end

return Example
