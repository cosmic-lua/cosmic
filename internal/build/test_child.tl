--- A child process of a test that runs the test module's own code. When a test must start this program to run code
--- that only a test module can hold (such as C bindings reached by a cast or a hand-made table), the module registers
--- the code as a child at top level and starts this program again to run it:
---
---     local test_child = require("internal.build.test_child")
---     test_child.register("sleeper", function(args: {string}): integer
---       -- runs in the child, as part of the module's own checked code
---       return 0
---     end)
---     ...
---     local started = Test.cosmic(test_child.words(tmp, "build.thing_test", "sleeper", { "arg" }))
---
--- The child loads the module, so its top level runs again in the child and registers the same names. It then calls
--- the named child with the words after the chunk. `cosmic -e` checks its chunk as Teal, so a child written as a Lua
--- string cannot reach what the module reaches. This keeps that code in the module that the build checks. A test
--- module is not in the store its child runs on, so the test writes the module's row into a store of its own under
--- `dir`. The chunk attaches that store before it loads the module.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Store = require("cosmic.store")
local bind = require("internal.build.bind")
local schema = require("internal.build.schema")

local record test_child
  --- Registers `body` as the child `name` of the module that requires this module. Raises if `name` is already
  --- registered.
  register: function(name: string, body: function(args: {string}): integer)

  --- Returns the words after `cosmic` that run the child `name` of the test module `module` (its import path),
  --- passing `args` to the child. The returned list is `-e`, the chunk, the store written for the module in `dir`,
  --- and `args`. Raises if the store cannot be written.
  words: function(dir: string, module: string, name: string, args?: {string}): {string}

  --- Calls the child `name` registered by the module that the chunk loaded, passing `...` as its `args`, and returns
  --- its exit status. Raises if `name` is not registered.
  run: function(name: string, ...: string?): integer

  --- Returns the names of the modules this process has loaded, sorted and joined by spaces. A test's child prints
  --- this to report what it loaded.
  loaded: function(): string
end

local bodies: mut {string: function(args: {string}): integer} = {}

function test_child.register(name: string, body: function(args: {string}): integer)
  if bodies[name] ~= nil then
    error("test_child: " .. name .. " is registered twice", 2)
  end
  bodies[name] = body
end

--- Writes a store containing only `module`, as the running process has it, to `path`.
local function store_of(module: string, path: string): boolean, string
  local bytecode, bytecode_trouble = Store.bytecode(module)
  if bytecode == nil then return false, module .. ": " .. tostring(bytecode_trouble) end
  local basis = Store.meta("runtime_basis")
  if basis == nil or basis == "" then return false, "the running binary has no runtime basis" end
  local _, _ = Fs.remove(path)
  local opened, open_trouble = Sqlite.open(path, { writable = true })
  if opened == nil then return false, tostring(open_trouble) end
  local db, hold_trouble = schema.hold(opened)
  if db == nil then
    local _, _ = opened:close()
    return false, path .. ": " .. tostring(hold_trouble)
  end
  local made, trouble = db:transact(function(): (true) | (nil, Failure)
    local row, row_trouble = db:run("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, " ..
        "source) VALUES (?1, '', 'module', x'', x'', ?2, '', x'')", { bind.text(module), bind.blob(bytecode) })
    if not row then return nil, row_trouble end
    local meta, meta_trouble = db:run("INSERT INTO meta (key, value) VALUES ('runtime_basis', ?1)",
      { bind.text(basis) })
    if not meta then return nil, meta_trouble end
    return true
  end)
  local _, _ = db:close()
  if not made then return false, tostring(trouble) end
  return true, ""
end

function test_child.words(dir: string, module: string, name: string, args?: {string}): {string}
  local path = dir .. "/" .. module .. ".child.db"
  local written, trouble = store_of(module, path)
  if not written then error("test_child: " .. trouble, 2) end
  local chunk = 'local Store = require("cosmic.store")\nlocal test_child = require("internal.build.test_child")\n' ..
    'local path = ...\nif path == nil then error("test_child: no store was handed") end\n' ..
    'assert(Store.attach(path, { unchecked_bytecode = true }))\n' ..
    'local ok, why = pcall(require, ' .. string.format("%q", module) .. ')\nif not ok then error(why) end\n' ..
    'return test_child.run(' .. string.format("%q", name) .. ', select(2, ...))'
  local words: mut {string} = { "-e", chunk, path }
  for _, word in ipairs(args or {}) do
    words[#words + 1] = word
  end
  return words
end

function test_child.loaded(): string
  local names: mut {string} = {}
  for name in pairs(package.loaded) do
    names[#names + 1] = tostring(name)
  end
  table.sort(names, function(a: string, b: string): boolean return a < b end)
  return table.concat(names, " ")
end

--- @entry the chunk [`test_child.words`] hands a child's `cosmic -e`
function test_child.run(name: string, ...: string?): integer
  local body = bodies[name]
  if body == nil then
    error("test_child: no child " .. name .. " is registered; the module that registers it is loaded by the chunk", 2)
  end
  local args: mut {string} = {}
  for slot = 1, select("#", ...) do
    local word = select(slot, ...)
    if word is string then args[#args + 1] = word end
  end
  return body(args)
end

return test_child
