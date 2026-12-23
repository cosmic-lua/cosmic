--- Worked examples for [`cosmic.errors`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Errors = require("cosmic.errors")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

--- The whole projection: the guidance shown is a catalog row of
--- cosmic.coverage, outside this module's closure, which only the
--- whole projection holds by a key.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local Example = {} -- checked: literal_needs_type

--- The call stack as text, under the message, for a failure a person
--- will read.
function Example.trace()
  local text = Errors.trace("could not load the config")
  print(text)
  assert(text:find("could not load the config", 1, true) == 1, text)
  assert(text:find("traceback", 1, true) ~= nil, text)
end

--- Where a coroutine stopped when it raised: `coroutine.resume` returns
--- the error alone, and the stack it was raised from is read before the
--- coroutine is closed.
function Example.trace_of()
  local function fail_deep()
    error("disk full")
  end
  local worker = coroutine.create(function() fail_deep() end)
  local ok, err = coroutine.resume(worker)
  assert(not ok)
  local text = Errors.trace_of(worker, tostring(err))
  print(text)
  assert(text:find("disk full", 1, true) ~= nil, text)
  assert(text:find("fail_deep", 1, true) ~= nil, text)
end

--- What cosmic prints beneath an error nothing caught: a line naming
--- the function the message came from, found in the error catalog by
--- the words the two share.
function Example.guidance()
  local text = Errors.guidance("coverage: collection is already active")
  print(text)
  assert(text ~= nil and text:find("Coverage.start (cosmic/coverage.tl:", 1, true) ~= nil,
    tostring(text))
  assert(Errors.guidance("xyzzy plugh frobnicate quuxwiz") == nil)
end

--- What to do about an error Lua itself raised, read from its message:
--- here a method called on a value made as a table literal that no
--- class types, which gets no methods. An error nothing
--- caught prints this beneath it, and a failed test under its failure
--- line.
function Example.hint()
  local chunk = assert(load("local bare = { n = 0 }\nbare:bump()"))
  local ok, raised = pcall(function() chunk() end)
  assert(not ok)
  local err = tostring(raised)
  local text = assert(Errors.hint(err))
  print(text)
  assert(text == "'bump' is nil on that value: either it was made as a table literal that no class " ..
      "types, which gets no methods (declare a `class R` with them and write `local v: R = { ... }`), " ..
      "or R declares 'bump' and does not define it (`function bump(self, ...)` inside the class)", text)
  assert(Errors.guidance(err) == "cosmic: hint: " .. text .. "\n")
  assert(Errors.hint("nothing whatever like any message") == nil)
  assert(Errors.hint("wrapped: x.tl:3: attempt to call a nil value (method 'bump'): retried") == nil)
end

--- What one database's error catalog says of a message, asked of that
--- database alone: here a project's own catalog, one row whose words a
--- failure shares, indexed as a projection's is.
function Example.guidance_in()
  local db = assert(Sqlite.memory())
  assert(db:exec([[
    CREATE TABLE catalog (id INTEGER PRIMARY KEY, kind TEXT NOT NULL,
      module TEXT NOT NULL, symbol TEXT, message TEXT, text TEXT,
      file TEXT NOT NULL, line INTEGER NOT NULL);
    CREATE TABLE docs (id INTEGER PRIMARY KEY, module TEXT NOT NULL,
      source_symbol TEXT NOT NULL, text TEXT NOT NULL);
    CREATE VIRTUAL TABLE catalog_fts USING fts5(message, text,
      content=catalog, content_rowid=id);
    INSERT INTO catalog (kind, module, symbol, message, text, file, line)
      VALUES ('extracted', 'app.config', 'Config.load', 'config file is missing',
        'Run `app init` to write a config file.', 'app/config.tl', 42);
    INSERT INTO catalog_fts(catalog_fts) VALUES ('rebuild');
  ]]))
  local text = Errors.guidance_in(db, "app: config file is missing: ./app.toml")
  print(text)
  assert(text == "cosmic: Config.load (app/config.tl:42): " ..
      "Run `app init` to write a config file.\n", tostring(text))
  assert(Errors.guidance_in(db, "the network is unreachable") == nil)
  assert(db:close())
end

return Example -- checked: export_not_declared
