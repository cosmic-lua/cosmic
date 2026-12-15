--- [`internal.build.code_hash`]'s `identity`, the one way each identity of the code that reads names its modules: by name and
--- code text, so that a comment or layout moves no key and an edit to the code does.
local CodeHash = require("internal.build.code_hash")

local function named_of(sources: {string:string}): function(name: string): string?, string
  return function(name: string): string?, string
    return sources[name], ""
  end
end

local function hash_of(sources: {string:string}, names: {string}): string
  local hash, trouble = CodeHash.identity({ names = names, source = named_of(sources) })
  assert(hash ~= nil, trouble)
  return hash
end

local function test_a_comment_or_layout_moves_no_identity()
  local names = { "internal.build.a", "internal.build.b" }
  local plain = hash_of({ ["internal.build.a"] = "local x = 1\nreturn x\n", ["internal.build.b"] = "return 2\n" }, names)
  local commented = hash_of({ ["internal.build.a"] = "-- a note\nlocal x =   1\nreturn x -- why\n", ["internal.build.b"] = "return 2\n" }, names)
  assert(plain == commented, "a comment and spaces moved the identity")
  local edited = hash_of({ ["internal.build.a"] = "local x = 2\nreturn x\n", ["internal.build.b"] = "return 2\n" }, names)
  assert(plain ~= edited, "an edit to the code left the identity where it was")
end

local function test_the_order_of_the_names_moves_no_identity()
  local sources = { ["internal.build.a"] = "return 1\n", ["internal.build.b"] = "return 2\n" }
  assert(hash_of(sources, { "internal.build.a", "internal.build.b" }) == hash_of(sources, { "internal.build.b", "internal.build.a" }),
    "the order of the names moved the identity")
end

local function test_a_module_moved_to_another_name_moves_the_identity()
  assert(hash_of({ ["internal.build.a"] = "return 1\n" }, { "internal.build.a" }) ~= hash_of({ ["internal.build.b"] = "return 1\n" }, { "internal.build.b" }),
    "the identity names the code alone, not the module that holds it")
end

local function test_the_head_is_held()
  local sources = { ["internal.build.a"] = "return 1\n" }
  local one, _ = CodeHash.identity({ names = { "internal.build.a" }, source = named_of(sources), head = "basis 1" })
  local two, _ = CodeHash.identity({ names = { "internal.build.a" }, source = named_of(sources), head = "basis 2" })
  assert(one ~= nil and two ~= nil and one ~= two, "the head is not in the identity")
end

local function test_a_module_with_no_source_is_left_out_or_names_the_binary()
  local sources = { ["internal.build.a"] = "return 1\n" }
  assert(hash_of(sources, { "internal.build.a", "cosmic.native" }) == hash_of(sources, { "internal.build.a" }),
    "a module with no source moved the identity")
  local whole, _ = CodeHash.identity({ names = { "internal.build.a", "cosmic.native" }, source = named_of(sources), whole = true })
  assert(whole == CodeHash.whole(), "a module with no source did not name the binary whole: " .. tostring(whole))
end

local function test_a_refused_module_refuses_the_identity()
  local hash, trouble = CodeHash.identity({ names = { "internal.build.a" }, source = function(_: string): string?, string
    return nil, "internal.build.a is held without its source"
  end, whole = true })
  assert(hash == nil, "a refused module was named")
  assert(trouble == "internal.build.a is held without its source", trouble)
end

local function test_text_hash_is_of_the_code_text()
  assert(CodeHash.text_hash("return 1 -- one\n", "internal/build/a.tl") == CodeHash.text_hash("return   1\n", "internal/build/a.tl"),
    "a comment moved a module's code hash")
end
