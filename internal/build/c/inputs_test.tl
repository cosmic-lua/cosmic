--- The key of a C file's inputs ([`internal.build.c.inputs`]): it changes with anything a compile reads, so that a memo kept under
--- it never serves what an older input made, and it is nil where the includes cannot be read from text.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local inputs = require("internal.build.c.inputs")
local files_fixture = require("internal.build.files_fixture")

Test.policy{ grants = { { path = "core", letters = "r" }, { path = "vendor/wuffs", letters = "r" } } }

--- The key of `dir`/main.c searching `include` and then `later` (directories of `dir`), with the command's `extra` words.
local function key_of(dir: string, extra?: {string}, dirs?: {string}): string?
  local searched: mut {string} = {}
  for _, d in ipairs(dirs or { "inc" }) do
    searched[#searched + 1] = dir .. "/" .. d
  end
  local words: mut {string} = { "cc", "-c", "main.c" }
  for _, w in ipairs(extra or {}) do
    words[#words + 1] = w
  end
  return (inputs.key(inputs.reader(dir, searched, words), dir .. "/main.c", words, "zig-1"))
end

local function test_a_key_is_the_same_for_the_same_inputs(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = '#include "a.h"\nint main(void) { return 0; }\n', ["a.h"] = "int a;\n" })
  local first = key_of(tmp)
  assert(first ~= nil)
  assert(first == key_of(tmp))
end

--- Two checkouts of one tree make one key, a header found through a macro and one asked for among them, so what one keeps the
--- other takes; a header outside the root is held by its whole path.
local function test_a_tree_at_another_path_has_the_same_key(tmp: string)
  local files: {string: string} = { ["main.c"] = '#include "a.h"\n#define H "m.h"\n#include H\n#if __has_include(<b.h>)\n#endif\n',
    ["a.h"] = "int a;\n", ["m.h"] = "int m;\n", ["inc/b.h"] = "int b;\n" }
  files_fixture.write(tmp .. "/one", files)
  files_fixture.write(tmp .. "/two", files)
  local first = key_of(tmp .. "/one")
  assert(first ~= nil)
  assert(key_of(tmp .. "/two") == first, "the key holds the root")
  files_fixture.write(tmp .. "/two", { ["m.h"] = "int m2;\n" })
  assert(key_of(tmp .. "/two") ~= first)
  files_fixture.write(tmp, { ["outer/x/b.h"] = "int b;\n", ["outer/y/b.h"] = "int b;\n", ["three/main.c"] = "#include <b.h>\n" })
  assert(key_of(tmp .. "/three", nil, { "../outer/x" }) ~= key_of(tmp .. "/three", nil, { "../outer/y" }))
end

local function test_a_changed_header_changes_the_key_however_deep(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = '#include "a.h"\n', ["a.h"] = '#include <b.h>\n', ["inc/b.h"] = '#include "c.h"\n',
    ["inc/c.h"] = "int c;\n" })
  local before = key_of(tmp)
  assert(before ~= nil)
  files_fixture.write(tmp, { ["inc/c.h"] = "int c2;\n" })
  assert(key_of(tmp) ~= before, "a header three includes down did not change the key")
  files_fixture.write(tmp, { ["inc/c.h"] = "int c;\n" })
  assert(key_of(tmp) == before)
  files_fixture.write(tmp, { ["main.c"] = '#include "a.h"\nint x;\n' })
  assert(key_of(tmp) ~= before, "the file's own text did not change the key")
end

local function test_a_file_nothing_includes_does_not_change_the_key(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = '#include "a.h"\n', ["a.h"] = "int a;\n", ["other.h"] = "int other;\n" })
  local before = key_of(tmp)
  assert(before ~= nil)
  files_fixture.write(tmp, { ["other.h"] = "int other2;\n" })
  assert(key_of(tmp) == before)
end

local function test_a_header_found_earlier_in_the_search_changes_the_key(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "#include <h.h>\n", ["late/h.h"] = "int late;\n" })
  local before = key_of(tmp, nil, { "early", "late" })
  assert(before ~= nil)
  files_fixture.write(tmp, { ["early/h.h"] = "int early;\n" })
  assert(key_of(tmp, nil, { "early", "late" }) ~= before, "a header that now shadows another did not change the key")
end

local function test_a_copy_of_a_header_found_earlier_changes_the_key_though_its_bytes_are_the_same(tmp: string)
  -- The tree a compile prints names the file each declaration is in, so a header found at another path is another result.
  files_fixture.write(tmp, { ["main.c"] = "#include <h.h>\n", ["late/h.h"] = "int h;\n" })
  local before = key_of(tmp, nil, { "early", "late" })
  assert(before ~= nil)
  files_fixture.write(tmp, { ["early/h.h"] = "int h;\n" })
  assert(key_of(tmp, nil, { "early", "late" }) ~= before, "a copy that now shadows the header did not change the key")
end

local function test_a_header_beside_the_includer_shadows_a_searched_one(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = '#include "sub/a.h"\n', ["sub/a.h"] = '#include "h.h"\n', ["inc/h.h"] = "int far;\n" })
  local before = key_of(tmp)
  assert(before ~= nil)
  files_fixture.write(tmp, { ["sub/h.h"] = "int near;\n" })
  assert(key_of(tmp) ~= before, "a header beside the includer did not change the key")
end

local function test_a_name_found_nowhere_is_the_compilers_and_held_by_name(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "#include <stdint.h>\n" })
  local a = key_of(tmp)
  assert(a ~= nil)
  files_fixture.write(tmp, { ["main.c"] = "#include <stddef.h>\n" })
  assert(key_of(tmp) ~= a)
  files_fixture.write(tmp, { ["main.c"] = "#include <stdint.h>\n" })
  assert(inputs.key(inputs.reader(tmp, { tmp .. "/inc" }, { "cc" }), tmp .. "/main.c", { "cc" }, "zig-2") ~=
      inputs.key(inputs.reader(tmp, { tmp .. "/inc" }, { "cc" }), tmp .. "/main.c", { "cc" }, "zig-1"),
    "the compiler's install is not in the key")
end

local function test_the_command_is_in_the_key(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "int a;\n" })
  assert(key_of(tmp, { "-DA=1" }) ~= key_of(tmp, { "-DA=2" }))
end

local function test_a_macro_include_reads_the_string_the_command_defines(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "#include CONFIG\n", ["inc/one.h"] = "int one;\n", ["inc/two.h"] = "int two;\n" })
  local one = key_of(tmp, { '-DCONFIG="one.h"' })
  local two = key_of(tmp, { '-DCONFIG="two.h"' })
  assert(one ~= nil and two ~= nil and one ~= two)
  files_fixture.write(tmp, { ["inc/one.h"] = "int one2;\n" })
  assert(key_of(tmp, { '-DCONFIG="one.h"' }) ~= one, "a header named by a macro did not change the key")
end

local function test_a_macro_include_reads_a_string_a_header_defines(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = '#include "cfg.h"\n#include PICKED\n', ["cfg.h"] = '#define PICKED "p.h"\n',
    ["p.h"] = "int p;\n" })
  local before = key_of(tmp, nil, { "." })
  assert(before ~= nil)
  files_fixture.write(tmp, { ["p.h"] = "int p2;\n" })
  assert(key_of(tmp, nil, { "." }) ~= before, "a header named by a macro a header defines did not change the key")
end

local function test_a_macro_defined_nowhere_names_no_header(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "#include MISSING\n" })
  assert(key_of(tmp) ~= nil)
  -- Defining it later, in the command, changes what is read.
  files_fixture.write(tmp, { ["inc/m.h"] = "int m;\n" })
  assert(key_of(tmp, { '-DMISSING="m.h"' }) ~= key_of(tmp))
end

local function test_a_macro_defined_as_more_than_a_name_is_not_keyed(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "#include PICKED\n" })
  assert(key_of(tmp, { "-DPICKED=1+1" }) == nil)
end

local function test_where_the_includes_cannot_be_read_there_is_no_key(tmp: string)
  for _, text in ipairs({ "#include_next <a.h>\n", "#import <a.h>\n", "#include FN(x)\n", "%:include <a.h>\n",
      "??=include <a.h>\n", "#/**/include <a.h>\n", "const char *d = __DATE__;\n", "int x = __has_include(FOO);\n" }) do
    files_fixture.write(tmp, { ["main.c"] = text })
    assert(key_of(tmp) == nil, "a key was made over " .. text)
  end
  files_fixture.write(tmp, { ["main.c"] = '#include "gone.h"\n#include "a.h"\n', ["a.h"] = '#include_next <x.h>\n' })
  assert(key_of(tmp) == nil, "an include_next in a header did not stop the key")
end

local function test_a_has_include_of_a_name_is_held_by_where_it_is_found(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "#if __has_include(<opt.h>)\nint have;\n#endif\n" })
  local without = key_of(tmp)
  assert(without ~= nil)
  files_fixture.write(tmp, { ["inc/opt.h"] = "int opt;\n" })
  assert(key_of(tmp) ~= without, "a header that now exists did not change a has_include's key")
  local words = { "zig", "cc" }
  local _, read = inputs.key(inputs.reader(tmp, { tmp .. "/inc" }, words), tmp .. "/main.c", words, "zig-1")
  local names = " " .. table.concat(read, " ") .. " "
  assert(#read == 2 and names:find(" inc/opt.h ", 1, true) ~= nil and names:find(" main.c ", 1, true) ~= nil,
    "a header a probe finds is not among the files read")
end

local function test_a_backslash_continued_directive_is_one_line(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = '#  \\\ninclude "a.h"\n', ["a.h"] = "int a;\n" })
  local before = key_of(tmp)
  assert(before ~= nil)
  files_fixture.write(tmp, { ["a.h"] = "int b;\n" })
  assert(key_of(tmp) ~= before)
end

--- Words of a `//` line name no header and define no macro: the source of Wuffs says "those who #include the" and "unless you
--- #define the" in comments, which left each file that includes it with no key.
local function test_a_directive_in_a_line_comment_is_not_read(tmp: string)
  files_fixture.write(tmp, { ["main.c"] = "// #include the \"x\" file\n  // unless you #define the\n// macro\nint x;\n// #include_next <a.h>\n" })
  assert(key_of(tmp) ~= nil)
  -- Each of these lines has a directive the compiler reads.
  for _, text in ipairs({ '/*\n// */ #include "a.h"\n', '// c\r#include "a.h"\n', '// c\n#include "a.h"\n', '#include "a.h" // c\n' }) do
    files_fixture.write(tmp, { ["main.c"] = text, ["a.h"] = "int a;\n" })
    local before = key_of(tmp)
    assert(before ~= nil)
    files_fixture.write(tmp, { ["a.h"] = "int b;\n" })
    assert(key_of(tmp) ~= before, "a header was not read: " .. text)
  end
end

--- A file with no key is compiled again by each check of the tree, with nothing said of it.
local function test_each_c_file_of_the_core_has_a_key()
  local root = assert(Fs.absolute("."))
  local words = { "zig", "cc" }
  local reader = inputs.reader(root, { root .. "/core", root .. "/vendor/wuffs/release/c" }, words)
  local count = 0
  for _, name in ipairs(assert(Fs.list("core"))) do
    if name:find("%.c$") ~= nil then
      count = count + 1
      local key, _ = inputs.key(reader, root .. "/core/" .. name, words, "zig-1")
      assert(key ~= nil, "core/" .. name .. " has no key")
    end
  end
  assert(count > 0, "core/ holds no C file")
end
