--- Reading clang's text dump: positions written only as far as they
--- differ, and only the tree's own declarations kept.

local Array = require("cosmic.array")
local tree = require("internal.build.c.tree")

local dump = table.concat({
  "TranslationUnitDecl 0x1 <<invalid sloc>> <invalid sloc>",
  "|-FunctionDecl 0x2 </usr/include/stdio.h:10:1, col:20> col:5 printf 'int (const char *, ...)' extern",
  "|-FunctionDecl 0x3 <core/a.c:4:1, line:7:1> line:4:12 used f 'int (lua_State *)' static",
  "| |-ParmVarDecl 0x4 <col:14, col:25> col:25 used L 'lua_State *'",
  "| `-CompoundStmt 0x5 <col:28, line:7:1>",
  "|   `-ReturnStmt 0x6 <line:6:3, vendor/lua/src/lua.h:9:9>",
  "|     `-CStyleCastExpr 0x7 <core/a.c:6:10, col:30> 'int' <IntegralCast>",
  "`-VarDecl 0x8 <line:9:1, col:9> col:5 x 'int'",
}, "\n")

local function test_only_the_trees_own_declarations_are_kept()
  local decls = tree.parse(dump)
  assert(#decls == 2, "kept " .. tostring(#decls))
  assert(decls[1].kind == "FunctionDecl" and decls[1].file == "core/a.c")
  assert(decls[2].kind == "VarDecl")
end

--- `col:` keeps the last line and `line:` the last file, even across a
--- position in another file: the cast is back in core/a.c, and the
--- declaration after it is on core/a.c's line 9, not lua.h's.
local function test_an_abbreviated_position_reads_against_the_last()
  local decls = tree.parse(dump)
  -- The dump above holds the function with its parameter and body, the
  -- body its return, the return its cast.
  local fn = Array.at(decls, 1)
  local param = Array.at(fn.children, 1)
  assert(param.file == "core/a.c" and param.line == 4 and param.col == 14)
  local ret = Array.at(Array.at(fn.children, 2).children, 1)
  assert(ret.line == 6 and ret.col == 3)
  local cast = Array.at(ret.children, 1)
  assert(cast.file == "core/a.c" and cast.line == 6 and cast.col == 10)
  assert(tree.type_of(cast) == "int")
  local var = Array.at(decls, 2)
  assert(var.file == "core/a.c" and var.line == 9)
end

local function test_a_sugared_type_reads_both_ways()
  local node: tree.Node = { kind = "CallExpr", id = "0x1", file = "core/a.c", line = 1, col = 1,
    text = "'lua_Integer':'long long'", children = {} }
  assert(tree.type_of(node) == "lua_Integer")
  assert(tree.canonical_type(node) == "long long")
end

local function test_a_macro_expansion_is_placed_where_it_was_used()
  local parent: tree.Node = { kind = "CallExpr", id = "0x1", file = "core/a.c", line = 3, col = 1,
    text = "", children = {} }
  local child: tree.Node = { kind = "CallExpr", id = "0x2", file = "vendor/lua/src/lua.h", line = 9,
    col = 1, text = "", children = {}, parent = parent }
  local at = assert(tree.placed(child))
  assert(at.file == "core/a.c" and at.line == 3)
end

--- A function whose type begins with a system header's macro, `bool`,
--- begins in that header; it is still this tree's own, placed at its
--- name.
local function test_a_declaration_beginning_in_a_macro_is_placed_at_its_name()
  local decls = tree.parse(table.concat({
    "TranslationUnitDecl 0x1 <<invalid sloc>> <invalid sloc>",
    "|-FunctionDecl 0x2 <core/a.c:2:1, col:9> col:5 g 'int (void)'",
    "`-FunctionDecl 0x3 </usr/lib/include/stdbool.h:24:14, core/a.c:9:1> " ..
      "line:5:6 f 'bool (void)'",
  }, "\n"))
  assert(#decls == 2, "kept " .. tostring(#decls))
  assert(decls[2].file == "core/a.c" and decls[2].line == 5 and decls[2].col == 6,
    tostring(decls[2].file) .. ":" .. tostring(decls[2].line))
end

--- A range nests a made-up position in brackets of its own, and every
--- part of it moves the cursor: the declaration after the expression
--- is read against core/a.c's line 3, the range's second part.
local function test_each_part_of_a_nested_range_is_read()
  local decls = tree.parse(table.concat({
    "TranslationUnitDecl 0x1 <<invalid sloc>> <invalid sloc>",
    "|-FunctionDecl 0x2 <core/a.c:2:1, line:4:1> line:2:5 f 'int (void)'",
    "| `-ParenExpr 0x3 <<scratch space>:1:1, core/a.c:3:9> 'int'",
    "`-VarDecl 0x4 <col:2, col:9> col:5 y 'int'",
  }, "\n"))
  assert(#decls == 2, "kept " .. tostring(#decls))
  local paren = Array.at(Array.at(decls, 1).children, 1)
  assert(paren.file == "<scratch space>" and paren.line == 1, tostring(paren.file))
  assert(paren.text == "'int'", paren.text)
  local var = Array.at(decls, 2)
  assert(var.file == "core/a.c" and var.line == 3 and var.col == 2,
    tostring(var.file) .. ":" .. tostring(var.line))
end

--- A dropped declaration's line whose name is placed in a file called
--- `col` (`col:1:14`, which `#line` can make) moves the cursor to that
--- file, so a declaration after it written as `line:` is read there.
local function test_a_file_named_col_moves_the_cursor_from_a_dropped_line()
  local decls = tree.parse(table.concat({
    "TranslationUnitDecl 0x1 <<invalid sloc>> <invalid sloc>",
    "|-RecordDecl 0x2 </abs/v2.h:10:1, col:25> col:8 struct S definition",
    "| `-FieldDecl 0x3 <col:12, col:22> col:1:14 a 'int[3]'",
    "`-VarDecl 0x4 <line:5:1, col:5> col:5 y 'int'",
  }, "\n"))
  assert(#decls == 1, "kept " .. tostring(#decls))
  assert(decls[1].kind == "VarDecl" and decls[1].file == "col" and decls[1].line == 5,
    tostring(decls[1].file) .. ":" .. tostring(decls[1].line))
end
