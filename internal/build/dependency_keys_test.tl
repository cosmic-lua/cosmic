--- What moves the keys [`plans.dependency_keys`] gives a module. The graph key moves with, and only with, the kind, the
--- source or the presence of a module it reaches, whatever the edit: a body or a comment, what a module requires (in a
--- cycle too), a module that becomes a declaration or a source, a module added, removed or renamed. The compile key moves
--- with what the module reads of those, its own file and place, and the compiler.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local plans = require("internal.build.plans")
local importer = require("internal.build.importer")
local work = require("internal.build.work")

-- Its walks over many generated trees passed 10 s on a loaded runner.
Test.policy{ grants = { { path = "core", letters = "r" } }, timeout = 30 }

--- How many modules the tree can have, and the bit of `edges` that is a module of
--- the standard library, which each may require beside the others.
local count <const> = 14
local library <const> = 15

--- A deterministic source of choices, so that a failure names the same edit
--- on every run: `choose(n)` is in 1 to `n`.
local record Chooser
  mut state: integer
end

local function choose(chooser: Chooser, limit: integer): integer
  chooser.state = (chooser.state * 1103515245 + 12345) % 2147483648
  return (chooser.state // 65536) % limit + 1
end

--- The source of module `index`: a require of each module whose bit `edges`
--- holds (any other, those after it too, so that the requires make cycles, and
--- itself), of the standard library's where the last bit is, and a comment
--- `salt` names, which an edit that moves no edge changes. A `declared` module is a declaration.
local function source_of(index: integer, edges: integer, salt: integer, declared: boolean): string
  local text = if declared then "--- @kind binding\n" else "" end
  for other = 1, library - 1 do
    if ((edges >> (other - 1)) & 1) == 1 then
      text = text .. "local r" .. tostring(other) .. " = require(\"m" .. tostring(other) .. "\")\n"
    end
  end
  if ((edges >> (library - 1)) & 1) == 1 then
    text = text .. "local fs = require(\"cosmic.fs\")\n"
  end
  local name = "m" .. tostring(index)
  local returned = if declared then name else "{} as " .. name end
  return text .. "local record " .. name .. "\n  value: integer\nend\n-- " .. tostring(salt) ..
    "\nreturn " .. returned .. "\n"
end

--- What the walk has seen: each graph key by the content it was made for, and each content by its key.
local record Seen
  keys: mut {string:string}
  contents: mut {string:string}
end

--- The keys of the tree at `root`, and what the module `name` reaches, as the kind and the hash of each source by its name:
--- found by walking the rows apart from the code under test.
local function keys_and_contents(root: string, tool: string): {string:plans.Keys}, function(name: string): string
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  assert(importer.derive(handle))
  local keys = assert(plans.dependency_keys(handle.db, assert(plans.collect(handle.db)), tool))
  local lines: mut {string:string} = {}
  local requires: mut {string:mut {string}} = {}
  for _, row in ipairs(assert(handle.db:rows("SELECT i.path, i.kind, i.source_hash, coalesce(r.name, '') FROM inputs i " ..
        "LEFT JOIN requires r ON r.source_hash = i.source_hash WHERE i.kind <> 'vendor'"))) do
    local name = row:text(1)
    lines[name] = name .. " " .. row:text(2) .. " " .. row:text(3)
    local list = requires[name] or {}
    requires[name] = list
    local required = row:text(4)
    list[#list + 1] = required
  end
  work.close(handle)
  return keys, function(name: string): string
    local reached: mut {string:boolean} = {}
    local out: mut {string} = {}
    local pending: mut {string} = { name }
    while #pending > 0 do
      local one = assert(table.remove(pending))
      if reached[one] ~= true then
        reached[one] = true
        local line = lines[one]
        -- A module of the standard library stands for itself: no edit of the walk changes one.
        if line ~= nil or one == "cosmic.fs" then out[#out + 1] = line or one end
        for _, required in ipairs(requires[one] or {}) do
          pending[#pending + 1] = required
        end
      end
    end
    table.sort(out)
    return table.concat(out, "\n")
  end
end

--- The modules of the tree at `root` whose graph key says other than what they reach: one content has one key and one key
--- one content, over every tree `seen` holds.
local function differing(root: string, tool: string, seen: Seen): string
  local keys, content_of = keys_and_contents(root, tool)
  local trouble = if next(keys) == nil then "no module " else "" end
  for name, one in pairs(keys) do
    local content = content_of(name)
    local key, held = seen.keys[content] or one.graph, seen.contents[one.graph] or content
    if key ~= one.graph or held ~= content then trouble = trouble .. name .. " " end
    seen.keys[content], seen.contents[one.graph] = one.graph, content
  end
  return trouble
end

--- What the walk keeps of module `m<index>`: its edges and comment, whether it
--- stands, whether it is a declaration (a `.d.tl`, with no source) and whether
--- it is in a directory of its own. An edit makes another ([`like`]).
local record Node
  edges: integer
  salt: integer
  present: boolean
  declared: boolean
  nested: boolean
end

--- What an edit changes of a [`Node`]: the fields it names.
local record Change
  edges?: integer
  salt?: integer
  present?: boolean
  declared?: boolean
  nested?: boolean
end

--- `node` with `change` made, as a node of its own.
local function like(node: Node, change: Change): Node
  local present, declared, nested = node.present, node.declared, node.nested
  if change.present ~= nil then present = change.present end
  if change.declared ~= nil then declared = change.declared end
  if change.nested ~= nil then nested = change.nested end
  return { edges = change.edges or node.edges, salt = change.salt or node.salt,
    present = present, declared = declared, nested = nested }
end

--- A tree of modules requiring some of the others, in cycles too, each
--- required by one that every module requires, edited in turn: a body or a
--- comment, an edge (a cycle's included), a declaration, the file a module is
--- in, a module added, removed or renamed, and the compiler. The graph keys
--- say what each module reaches at each step ([`differing`]).
local function walk(seed: integer, steps: integer)
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-"))
  local chooser: Chooser = { state = seed }
  local nodes: mut {integer: Node} = {}
  local function node_at(index: integer): Node
    return assert(nodes[index])
  end
  local function store(index: integer, node: Node)
    nodes[index] = node
  end
  for index = 1, count do
    -- Every module requires the first, which a comment there reaches them all through.
    local held = if index == 1 then 0 else 1 end
    for other = 1, count do
      if choose(chooser, 4) == 1 then held = held | (1 << (other - 1)) end
    end
    if choose(chooser, 4) == 1 then held = held | (1 << (library - 1)) end
    store(index, { edges = held, salt = 0, present = index <= count - 3, declared = false, nested = false })
  end
  local function path_of(index: integer): string
    local name = "m" .. tostring(index)
    local extension = if node_at(index).declared then ".d.tl" else ".tl" end
    if node_at(index).nested then return root .. "/" .. name .. "/init" .. extension end
    return root .. "/" .. name .. extension
  end
  --- Writes the module's source, with a comment of its own.
  local function write(index: integer)
    local node = node_at(index)
    assert(Fs.mkdirs(root .. "/m" .. tostring(index)))
    store(index, like(node, { salt = node.salt + 1 }))
    assert(Fs.write(path_of(index), source_of(index, node.edges, node.salt + 1, node.declared)))
  end
  for index = 1, count do
    if node_at(index).present then write(index) end
  end
  local seen: Seen = { keys = {}, contents = {} }
  assert(differing(root, "tool-one", seen) == "", "the first keys differ")

  for step = 1, steps do
    local index = choose(chooser, count)
    -- A fourth of the edits are the first module's, which every module reaches.
    if choose(chooser, 4) == 1 then index = 1 end
    local name = "m" .. tostring(index)
    local node = node_at(index)
    local edit = choose(chooser, 10)
    local what = "the compiler"
    if not node.present and (edit <= 5 or edit == 8) then edit = 7 end
    if edit == 1 or edit == 2 then
      what = "a comment in " .. name
      write(index)
    elseif edit == 3 or edit == 4 then
      what = "an edge of " .. name
      -- Another module, itself, or the standard library's.
      local bit = choose(chooser, library) - 1
      store(index, like(node, { edges = node.edges ~ (1 << bit) }))
      write(index)
    elseif edit == 5 then
      what = "the file of " .. name
      local from = path_of(index)
      local text = assert(Fs.read(from))
      assert(Fs.remove(from))
      store(index, like(node, { nested = not node.nested }))
      assert(Fs.mkdirs(root .. "/" .. name))
      assert(Fs.write(path_of(index), text))
    elseif edit == 6 then
      what = "a declaration of " .. name
      -- The module is written again as the other kind: a module is a declaration or a source, never both.
      if node.present then
        assert(Fs.remove(path_of(index)))
      end
      store(index, like(node, { declared = not node.declared }))
      if node.present then
        write(index)
      end
    elseif edit == 7 then
      -- Added, or removed, leaving what requires it with a name that is none.
      if node.present then
        what = "the removal of " .. name
        assert(Fs.remove(path_of(index)))
        store(index, like(node, { present = false }))
      else
        what = "the addition of " .. name
        store(index, like(node, { present = true }))
        write(index)
      end
    elseif edit == 8 then
      -- Moved to the name of one that is not there: what required the old
      -- one now requires none, and what required the new one requires this.
      local to = choose(chooser, count)
      local target = node_at(to)
      assert(Fs.remove(path_of(index)))
      store(index, like(node, { present = false }))
      if target.present then
        what = "the removal of " .. name
      else
        what = "the rename of " .. name .. " to m" .. tostring(to)
        store(to, like(target, { edges = node.edges, present = true }))
        write(to)
      end
    end
    local tool = "tool-one"
    if edit == 9 then tool = "tool-" .. tostring(step) end
    local trouble = differing(root, tool, seen)
    assert(trouble == "", "seed " .. tostring(seed) .. " step " .. tostring(step) .. ", " .. what ..
        ": the keys of " .. trouble .. "differ")
  end
end

local function test_a_graph_key_moves_with_what_the_module_reaches_and_nothing_else()
  walk(11, 60)
end

local function test_a_graph_key_moves_with_what_the_module_reaches_in_another_walk()
  walk(2024, 60)
end

--- A name may hold any byte a file's name may, one that ends a line of a node's text included.
local function test_a_name_with_a_byte_below_a_newline_is_keyed()
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-bytes-"))
  local seen: Seen = { keys = {}, contents = {} }
  assert(Fs.write(root .. "/c.tl", "local a = require(\"a\")\nlocal b = require(\"a\tb\")\nreturn {}\n"))
  assert(Fs.write(root .. "/a.tl", "return {}\n"))
  assert(Fs.write(root .. "/a\tb.tl", "return {}\n"))
  assert(differing(root, "tool-one", seen) == "", "the first keys differ")
  assert(Fs.write(root .. "/a\tb.tl", "return { value = 1 }\n"))
  assert(differing(root, "tool-one", seen) == "", "the keys after an edit differ")
  assert(Fs.write(root .. "/a.tl", "return { value = 2 }\n"))
  assert(differing(root, "tool-one", seen) == "", "the keys after another edit differ")
end

--- A compile key is of one compiler.
local function test_a_compile_key_moves_with_the_compiler()
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-tool-"))
  assert(Fs.write(root .. "/m1.tl", source_of(1, 0, 1, false)))
  assert(Fs.write(root .. "/m2.tl", source_of(2, 1, 1, false)))
  local function key_of(tool: string): string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    assert(importer.derive(handle))
    local modules = assert(plans.collect(handle.db))
    local keys = assert(plans.dependency_keys(handle.db, modules, tool))
    work.close(handle)
    return assert(keys["m2"]).key
  end
  local one = key_of("tool-one")
  local other = key_of("tool-other")
  assert(one ~= other, "the key of a module did not move with the compiler")
  assert(key_of("tool-one") == one, "the keys of a compiler came back other than they were")
end

--- Whether a module is private to its directory, which the `init.tl` there decides, is in its compile's key and in no other.
local function test_an_entry_of_a_directory_moves_the_compile_key_of_its_modules()
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-entry-"))
  for _, file in ipairs({ "foo/init.tl", "foo/bar.tl", "foo/deep/bar.tl", "bar.tl", "other/bar.tl" }) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. file)))
    assert(Fs.write(root .. "/" .. file, "return {}\n"))
  end
  local function keys_now(): {string: plans.Keys}
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    assert(importer.derive(handle))
    local keys = assert(plans.dependency_keys(handle.db, assert(plans.collect(handle.db)), "entry-test"))
    work.close(handle)
    return keys
  end
  local before = keys_now()
  assert(Fs.remove(root .. "/foo/init.tl"))
  local after = keys_now()
  assert(assert(after["foo.bar"]).key ~= assert(before["foo.bar"]).key, "the key of a module beside it did not move")
  assert(assert(after["foo.bar"]).graph == assert(before["foo.bar"]).graph, "a graph key moved")
  for _, name in ipairs({ "foo.deep.bar", "bar", "other.bar" }) do
    assert(assert(after[name]).key == assert(before[name]).key, "the key of " .. name .. " moved")
  end
end

--- A compile's key holds of a module it requires what it names ([`internal.build.compile_reads`]): an edit inside a body of `m1` leaves
--- the key of `m2`, which requires it, where it was, and moves its graph key, which a test's verdict is keyed by; an
--- edit to a signature moves both; the key of `m1` itself moves with any edit.
local function test_a_body_edit_moves_the_compile_key_of_its_module_alone()
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-shape-"))
  local function m1(body: string, ret: string): string
    return "local record M1\nend\nfunction M1.f(): " .. ret .. "\n  return " .. body .. "\nend\nreturn M1\n"
  end
  assert(Fs.write(root .. "/m2.tl", "local M1 = require(\"m1\")\nreturn { n = M1.f() }\n"))
  local function keys_with(text: string): plans.Keys, plans.Keys
    assert(Fs.write(root .. "/m1.tl", text))
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    assert(importer.derive(handle))
    local modules = assert(plans.collect(handle.db))
    local keys = assert(plans.dependency_keys(handle.db, modules, "shape-test"))
    work.close(handle)
    return assert(keys["m1"]), assert(keys["m2"])
  end
  local first1, first2 = keys_with(m1("1", "integer"))
  local body1, body2 = keys_with(m1("2", "integer"))
  assert(body1.key ~= first1.key, "the key of the module edited did not move")
  assert(body2.key == first2.key, "a body edit moved the compile key of a module that requires it")
  assert(body2.graph ~= first2.graph, "a body edit left the graph key of a module that requires it")
  local _, added2 = keys_with((m1("1", "integer"):gsub("return M1\n$", "function M1.g(): string return \"\" end\nreturn M1\n")))
  assert(added2.key == first2.key, "a function added moved the compile key of a module that does not name it")
  local _, typed2 = keys_with(m1("2", "number"))
  assert(typed2.key ~= first2.key, "a signature edit left the compile key of a module that requires it")
end

--- What moves the keys of the module at `file` of a tree of `texts` when `edit` changes the tree, by name.
local function moved(name: string, texts: {string: string}, edit: function(root: string)): boolean, boolean
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-moved-"))
  for path, text in pairs(texts) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, text))
  end
  local function keys_now(): plans.Keys
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    assert(importer.derive(handle))
    local modules = assert(plans.collect(handle.db))
    local keys = assert(assert(plans.dependency_keys(handle.db, modules, "moved-test"))[name])
    work.close(handle)
    return keys
  end
  local before = keys_now()
  edit(root)
  local after = keys_now()
  return after.key ~= before.key, after.graph ~= before.graph
end

--- A template's stage reads the function it names of a module its source requires: an edit of that module, one added and one gone move
--- the compile's key.
local function test_a_stage_of_a_template_moves_the_compile_key_with_the_module_it_names()
  local m = "local record M\nend\nfunction M.f(s: string): string\n  return s\nend\nreturn M\n"
  local user = "local Template = require(\"cosmic.template\")\nlocal _ = require(\"m\")\nlocal function f(b: string): string\n" ..
    "  return Template.text(\"{{.b | m.f}}\", { b = b })\nend\nreturn f\n"
  local function writes(text: string): function(root: string)
    return function(root: string) assert(Fs.write(root .. "/m.tl", text)) end
  end
  assert(moved("u", { ["m.tl"] = m, ["u.tl"] = user }, writes((m:gsub("s: string", "s: integer")))), "the function's type")
  assert(not moved("u", { ["m.tl"] = m, ["u.tl"] = user }, writes((m:gsub("return s\n", "return s .. s\n")))), "its body")
  assert(moved("u", { ["u.tl"] = user }, writes(m)), "the module added")
  -- A literal that is no template, whose words name a module the source does not require.
  local plain = "local function f(s: string): string\n  return s\nend\nreturn f(\"{{.b | m.f}}\")\n"
  assert(not moved("u", { ["m.tl"] = m, ["u.tl"] = plain }, writes((m:gsub("s: string", "s: integer")))), "no template")
  assert(moved("u", { ["m.tl"] = m, ["u.tl"] = user }, function(root: string)
    assert(Fs.remove(root .. "/m.tl"))
  end), "the module gone")
end

--- The compile of a module that says it only computes asks it of each module it requires, so its key moves when one of
--- them gains the line or loses it, and that of a module that does not say it stays.
local function test_a_computes_line_moves_the_compile_key_of_a_module_that_says_it_too()
  local m = "local record M\nend\nfunction M.f(): integer\n  return 1\nend\nreturn M\n"
  local plain = "local M = require(\"m\")\nreturn { n = M.f() }\n"
  local said, asking = "--- @computes\n" .. m, "--- @computes\n" .. plain
  local function writes(text: string): function(root: string)
    return function(root: string) assert(Fs.write(root .. "/m.tl", text)) end
  end
  assert(moved("u", { ["m.tl"] = m, ["u.tl"] = asking }, writes(said)), "the line gained")
  assert(moved("u", { ["m.tl"] = said, ["u.tl"] = asking }, writes(m)), "the line lost")
  assert(not moved("u", { ["m.tl"] = m, ["u.tl"] = plain }, writes(said)), "a module that does not ask it")
end

--- A module with a declaration beside its source: the keys of one that requires it hold both, and what each requires. A
--- build refuses the pair, so the declaration's row is written here.
local function test_the_keys_of_a_module_hold_the_declaration_beside_its_source()
  local root = assert(Fs.mkdtemp("cosmic-dependency-keys-pair-"))
  -- m2 requires m1, whose source requires m5; the declaration m4 requires m3.
  assert(Fs.write(root .. "/m1.tl", source_of(1, 1 << 4, 1, false)))
  assert(Fs.write(root .. "/m2.tl", source_of(2, 1, 1, false)))
  assert(Fs.write(root .. "/m3.tl", source_of(3, 0, 1, false)))
  assert(Fs.write(root .. "/m4.d.tl", source_of(4, 1 << 2, 1, true)))
  assert(Fs.write(root .. "/m5.tl", source_of(5, 0, 1, false)))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  assert(importer.derive(handle))
  local seen: mut {plans.Keys} = {}
  -- The keys of m2 now, each other than any before.
  local function fresh(what: string)
    local modules = assert(plans.collect(handle.db))
    local now = assert(assert(plans.dependency_keys(handle.db, modules, "pair-test"))["m2"])
    for _, before in ipairs(seen) do
      assert(now.key ~= before.key, what .. " moved no compile key")
      assert(now.graph ~= before.graph, what .. " moved no graph key")
    end
    seen[#seen + 1] = now
  end
  fresh("nothing")
  -- m4's declaration is m1's too.
  assert(handle.db:run("INSERT INTO derived (path, file, kind, origin, from_hash, source, source_hash) " ..
      "SELECT 'm1', 'm1.d.tl', kind, origin, from_hash, source, source_hash FROM inputs WHERE path = 'm4'"))
  fresh("the declaration")
  assert(handle.db:run("DELETE FROM requires WHERE source_hash = (SELECT source_hash FROM inputs WHERE path = 'm4')"))
  fresh("what the declaration requires")
  assert(handle.db:run("DELETE FROM requires WHERE source_hash = (SELECT source_hash FROM inputs WHERE file = 'm1.tl')"))
  fresh("what the source requires")
  -- Neither requires a module now, so the line of each is all that moves.
  assert(handle.db:run("UPDATE derived SET source_hash = 'other' WHERE file = 'm1.d.tl'"))
  fresh("the declaration's own text")
  assert(handle.db:run("UPDATE files SET sha256 = 'other' WHERE path = 'm1.tl'"))
  fresh("the source's own text")
  work.close(handle)
end
