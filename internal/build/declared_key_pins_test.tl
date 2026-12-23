--- What no key holds by its code, which internal/build/declared_key.tl's
--- `version` stands for: a module's graph key ([`internal.build.importer`]),
--- pinned over a small fixed tree. An edit that moves how it is
--- computed, and so what a key names, must bump `version` there, or
--- verdicts kept under the old keys stand for what the new ones name;
--- this fails until it is bumped and the digests here are taken again.
--- The store of a test's closure is not pinned: a key holds it by its
--- bytes ([`declared_key.store_digest`]), so an edit to the code that
--- writes it that moves them moves every key that holds one already.

local Fs = require("cosmic.fs")
local importer = require("internal.build.importer")
local work = require("internal.build.work")

--- What a failed pin says, beside what moved and where to.
local function bump(what: string): string
  return what .. " moved: an encoding that moves every key must bump `version` in " ..
    "internal/build/declared_key.tl, then take the digests here again"
end

--- A module's graph key -- the kinds, sources and requires of its
--- import graph -- over a fixed tree: a test module, the library it
--- requires, and a declaration that library reaches. The fixture requires no
--- module of the standard library, whose source a graph key holds too.
local function test_the_graph_key_is_pinned(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  local files: {string:string} = {
    ["greet.tl"] = 'local shape = require("shape")\nlocal record greet\nend\n' ..
      'function greet.hello(): string\n  return "hello, " .. shape.name()\nend\n' ..
      "return greet\n",
    ["shape.d.tl"] = "--- @kind binding\nlocal record shape\n  name: function(): string\nend\nreturn shape\n",
    ["greet_test.tl"] = 'local greet = require("greet")\nlocal function test_hello()\n' ..
      '  assert(greet.hello() ~= "")\nend\n',
  }
  for name, text in pairs(files) do
    assert(Fs.write(root .. "/" .. name, text))
  end
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "declared-key-pins-test"))
  assert(work.close(handle))
  local keys: mut {string:string} = {}
  for _, m in ipairs(result.modules) do
    keys[m.path] = assert(m.graph_key)
  end
  local pinned: {string:string} = {
    greet = "fdfe876de01d5525722379790a3ce67c5a9f0395b5f1a24b67ea1c4cdb59f9ff",
    greet_test = "de63f358969daf6f715410b42113c5b3ae00f76dc2ebad29e82ad45610d515dd",
  }
  local moved: mut {string} = {}
  for name, want in pairs(pinned) do
    local got = tostring(keys[name])
    if got ~= want then moved[#moved + 1] = name .. " = \"" .. got .. "\"" end
  end
  table.sort(moved)
  assert(#moved == 0, bump("the graph key of " .. table.concat(moved, ", ")))
end
