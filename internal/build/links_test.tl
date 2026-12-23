local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local fixture = require("internal.build.docs_fixture")
local link_resolve = require("internal.build.link_resolve")
local link_text = require("internal.cosmic.link_text")
local links = require("internal.build.links")
local Node = require("internal.build.syntax_node")
local SyntaxLinks = require("internal.build.syntax_links")
local SyntaxLinkText = require("internal.build.syntax_link_text")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local StringListFixture = require("internal.build.string_list_fixture")

--- The docs fixture builds its database with the tree's own code.
Test.policy{ grants = { { path = "core", letters = "r" } } }

--- Lines as one text.
local function lines(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The links `text` holds, each as `line form target`.
local function parsed(text: string): {string}
  local out: mut {string} = {}
  for _, link in ipairs(link_text.parse(text)) do
    out[#out + 1] = tostring(link.line) .. " " .. link.form .. " " .. link.target
  end
  return out
end

local same = StringListFixture.check_same

local function test_each_form_is_a_link()
  same(parsed(lines(
    "A [`Fs.read`] shortcut,",
    "an [inline](doc/a.md) one, an [`Fs.write`](cosmic/fs.tl#L3) one,",
    "a [reference][ref], a [collapsed][] one and a bare [defined].",
    "",
    "[ref]: internal/build/links.tl",
    "[Collapsed]: <doc/b.md>",
    "[defined]: https://example.com")), {
      "1 shortcut Fs.read",
      "2 inline doc/a.md",
      "2 inline cosmic/fs.tl#L3",
      "3 reference internal/build/links.tl",
      "3 reference doc/b.md",
      "3 reference https://example.com",
      "5 definition internal/build/links.tl",
      "6 definition doc/b.md",
      "7 definition https://example.com",
    })
end

--- CommonMark shows a reference whose label nothing defines as it is
--- written, so it is prose: an index, a pattern's sets.
local function test_a_reference_with_no_definition_is_prose()
  same(parsed(lines(
    "see [the guide][guide], [i][j], [row][col], [a-z][0-9] and [x][]",
    "a name matches %f[%w_] and [%a_][%w_]*")), {})
end

--- A definition's label may be a code span, and a shortcut that is the
--- same code span is a reference to it, not a name.
local function test_a_code_span_label_reads_its_definition()
  same(parsed(lines("See [`widget`].", "", "[`widget`]: https://example.com/widget")), {
    "1 reference https://example.com/widget",
    "3 definition https://example.com/widget",
  })
end

--- A line that opens with brackets and a colon is prose where what follows is a number, or goes on in words that are
--- no title: a list of numbers and its value, an index and what it holds. Read as a definition, each would fail as a
--- link to a file named by the number or the first word.
local function test_brackets_before_a_number_or_a_sentence_define_no_link()
  same(parsed(lines("Corners of the simplex:", "[1,0,0,0]: -25.0", "[0,1,0,0]: -50.0", "[2]: 3", "[mask]: 0x10",
    "[angle]: <1e5>")), {})
  same(parsed(lines("[0]: the first slot", "[k]: see below, and so on")), {})
  same(parsed(lines('[ref]: doc/a.md "the title"', "[paren]: doc/b.md (a title)", "[three]: ./3", "[`x`]: a.tl")), {
    "1 definition doc/a.md", "2 definition doc/b.md", "3 definition ./3", "4 definition a.tl",
  })
end

local function test_a_footnote_is_no_link()
  same(parsed(lines("A claim.[^1] And [^note].", "", "[^1]: A note.", "[^note]: Another.")), {})
end

--- An inline link's destination is a URL or a path, with at most a
--- title after it; what cannot be one is prose.
local function test_an_inline_link_needs_a_destination()
  same(parsed(lines(
    "captures [%a](%d+), [a](b c), [p]((x)), [q](a*b), [r](%zz)",
    "[titled](a.md \"The title\") [angled](<my file.md>) [escaped](my%20file.md)")), {
      "2 inline a.md",
      "2 inline my file.md",
      "2 inline my%20file.md",
    })
end

--- A code span ends with its paragraph: a stray backtick hides no link
--- past a blank line.
local function test_a_code_span_does_not_cross_a_paragraph()
  same(parsed(lines("a stray ` here", "", "then [`y`] and `z`")), { "3 shortcut y" })
end

local function test_brackets_that_are_no_link_are_prose()
  same(parsed(lines(
    "Takes [options] and a zone like [America/New_York].",
    "An index t[k] or rows[1][2], a call f[x](y), a pattern %f[%w] or %[.",
    "A long bracket --[[ and [=[ open no link.",
    "An unclosed [bracket, and ]one closed alone.")), {})
end

local function test_code_spans_and_fences_hide_links()
  same(parsed(lines(
    "A span `[`x`]` and ``[a](b)`` is code, but [`y`] is a link.",
    "```teal",
    "local t = [`z`]",
    "-- [c](d)",
    "```",
    "~~~",
    "[e](f)",
    "~~~",
    "[g](h)")), { "1 shortcut y", "9 inline h" })
end

local function test_a_link_may_wrap_but_not_cross_a_paragraph()
  same(parsed(lines("the [long", "text](a.md) and [cut", "", "off](b.md)")), { "1 inline a.md" })
end

local function test_an_escaped_bracket_is_text()
  same(parsed("not \\[`x`] a link\n"), {})
end

--- A line indented four columns past its container is code, unless it
--- goes on with a paragraph: after a blank line or a heading, a tab as
--- four; a list item's content is its container, so its indented
--- paragraph is text and only a line four past that is code.
local function test_an_indented_code_block_hides_links()
  same(parsed(lines(
    "Text.",
    "",
    "    [`a`] and [b](c.md)",
    "",
    "# Heading",
    "    [d](e.md)",
    "A paragraph",
    "    [f](g.md) goes on with it.",
    "",
    "- an item",
    "",
    "  [h](i.md) is the item's, as is",
    "  - a nested [j](k.md)",
    "",
    "        [l](m.md) is the nested item's code, and",
    "",
    "      [n](o.md) its paragraph.",
    "",
    "1.  counted",
    "",
    "    [p](q.md) is the item's,",
    "",
    "        [r](s.md) its code.",
    "",
    "Out of the list,",
    "",
    "\t[t](u.md) is code again.")), {
      "8 inline g.md", "12 inline i.md", "13 inline k.md", "17 inline o.md", "21 inline q.md",
    })
end

--- A fence closes only on a run of its own character; a run of
--- backticks with a backtick after it opens none.
local function test_a_fence_closes_on_its_own_run()
  same(parsed(lines("```", "`~~~", "[a](b.md)", "```", "``` [c](d.md) `x`")), { "5 inline d.md" })
end

--- An ordered item that is a sibling of an open one starts, whatever
--- it counts from: the paragraph before it is its sibling's, not one it
--- would go on with. So the line after the blank is its paragraph. In
--- an item's own paragraph, one not counting from 1 goes on with it,
--- and the line after the blank is that item's code.
local function test_a_sibling_item_starts_whatever_it_counts_from()
  same(parsed(lines("9. a", "10. b", "", "       [a](b.md)")), { "4 inline b.md" })
  same(parsed(lines("1. a", "2.    b", "", "       [c](d.md)")), { "4 inline d.md" })
  same(parsed(lines("- x", "  9. a", "  10. b", "", "         [e](f.md)")), {})
end

--- A tab after a list marker goes to the next stop from where the
--- marker ends, not from the start of the line.
local function test_a_tab_after_a_marker_counts_from_the_marker()
  same(parsed(lines("-\titem", "", "\t[a](b.md)")), { "3 inline b.md" })
  same(parsed(lines("1.\titem", "", "\t[c](d.md)")), { "3 inline d.md" })
end

--- An inline HTML comment ends with its paragraph, which a heading or
--- a list item ends as a blank line does.
local function test_an_inline_comment_ends_with_its_paragraph()
  same(parsed(lines("text <!-- note", "# Heading [a](b.md) -->")), { "2 inline b.md" })
  same(parsed(lines("text <!-- note", "- [c](d.md) -->")), { "2 inline d.md" })
  same(parsed(lines("text <!-- note", "goes on [e](f.md) -->")), {})
end

--- A code span ends with its paragraph, which a heading ends as a
--- blank line does; an underline out of a list item's paragraph makes
--- no heading of it, and the paragraph goes on.
local function test_a_code_span_ends_with_its_paragraph()
  same(parsed(lines("a `x", "# h [a](b.md) `")), { "2 inline b.md" })
  same(parsed(lines("a `x", "===", "[c](d.md) `")), { "3 inline d.md" })
  same(parsed(lines("9. a `x", "===", "[e](f.md) `")), {})
end

--- In a quote, a tab counts its stops from the line's start, a line
--- indented as code goes on with the quote's paragraph, and a fence's
--- `>` past the fence's quote is its code.
local function test_a_quote_is_read_past_its_marker()
  same(parsed(lines(">\t- a", "> \t- [a](b.md)")), { "2 inline b.md" })
  same(parsed(lines("> a", "\t> [c](d.md)")), { "2 inline d.md" })
  same(parsed(lines("```", "> ```", "[e](f.md)", "```")), {})
end

--- An HTML comment block no `-->` closes ends with its list item.
local function test_an_html_comment_ends_with_its_list_item()
  same(parsed(lines("- <!--", "", "  [a](b.md)", "", "[c](d.md)")), { "5 inline d.md" })
end

--- A comment's text is read past the space its lines start with.
local function test_a_comments_indented_code_hides_links()
  same(parsed(lines(" Text.", "", "     [a](b.md) is code;", "", "    [c](d.md) is not.")),
    { "5 inline d.md" })
end

--- An HTML comment hides a link, as a block or within a paragraph; a
--- code span or an escape that comes first holds `<!--` as text, and one
--- that no `-->` closes in its paragraph is text too.
local function test_an_html_comment_hides_links()
  same(parsed(lines(
    "<!-- [a](b.md)",
    "[c](d.md) -->",
    "[e](f.md) <!-- [g](h.md)",
    "[i](j.md) --> [k](l.md) <!----> [m](n.md)",
    "`<!--` [o](p.md) \\<!-- [q](r.md) `-->` -->",
    "",
    "text <!-- [s](t.md)",
    "",
    "[u](v.md) -->")), {
      "3 inline f.md", "4 inline l.md", "4 inline n.md", "5 inline p.md", "5 inline r.md",
      "7 inline t.md", "9 inline v.md",
    })
end

--- Symbols spelled in full, each split at its first `.`: the module a
--- message names is the whole spelling either way. A spelling may end
--- in `@` and the file that declares the symbol.
local function symbols_of(spelled: {string}): {link_resolve.Symbol}
  local out: mut {link_resolve.Symbol} = {}
  for _, written in ipairs(spelled) do
    local name, file = written:match("^(.-)@(.+)$")
    name = name or written
    local module, symbol = name:match("^([^.]+)%.(.+)$")
    out[#out + 1] = { module = module or name, symbol = symbol or "", file = file }
  end
  return out
end

--- A world for [`links.check`]: the files at their absolute paths under
--- `/p`, every directory above them, and what each query names.
local function world(files: {string: string}, symbols?: {string: {string}},
                     members?: {string: {string}}, links_to?: {string: string},
                     unbuilt?: string): link_resolve.Context
  local dirs: mut {string: boolean} = { ["/p"] = true }
  for path in pairs(files) do
    local dir = Fs.dirname(path)
    while dir ~= "/" and dir ~= "" do
      dirs[dir] = true
      dir = Fs.dirname(dir)
    end
  end
  return {
    root = "/p",
    kind = function(path: string): string?
      if files[path] ~= nil then return "file" end
      if dirs[path] == true then return "dir" end
      return nil
    end,
    read = function(path: string): string? return files[path] end,
    real = function(path: string): string?
      for from, to in pairs(links_to or {}) do
        if path == from or String.starts_with(path, from .. "/") then
          return to .. path:sub(#from + 1)
        end
      end
      return path
    end,
    unbuilt = function(): string? return unbuilt end,
    symbols = function(query: string): {link_resolve.Symbol}?, string
      return symbols_of((symbols or {})[query] or {}), ""
    end,
    member = function(module: string, member: string): {link_resolve.Symbol}?, string
      return symbols_of((members or {})[module .. "." .. member] or {}), ""
    end,
  }
end

--- What [`links.check`] finds in `source`, a file of `kind` at `path`.
local function checked(context: link_resolve.Context, path: string, kind: string, source: string): {string}
  return SyntaxLinks.check(link_resolve.resolver(context), path, path, kind, source)
end

--- A definition that does not resolve and that no link of its block reads may be prose: the failure says what the line
--- was read as and how to write brackets that are text, each way it names being prose. A definition a link reads fails
--- as any link does, and a list of numbers before a number is no definition at all.
local function test_an_unused_definition_that_fails_says_what_it_was_read_as()
  local corners = lines(
    "-- Corners of the simplex:",
    "-- [1,0,0,0]: -25.0",
    "-- [0,1,0,0]: -50.0",
    "local corner <const> = -25.0",
    "return corner")
  same(checked(world({}), "/p/m.tl", "teal", corners), {})
  local no_name = "does not resolve (a name alone links only to a declaration of its own file; write another " ..
    "module's symbol in full (`module.member`))"
  same(checked(world({}), "/p/m.tl", "teal", lines("-- Slots:", "-- [0]: first", "return 1")), {
    "/p/m.tl:2: link: `[0]: first` reads as a link definition (`[label]: target`) that no link uses, and first " ..
      no_name .. "; to write the brackets as text, put them in a code span or put a word before them",
  })
  same(checked(world({}), "/p/m.tl", "teal", lines("-- Slots:", "-- `[0]`: first", "-- slot [0]: first", "return 1")),
    {})
  same(checked(world({}), "/p/a.md", "markdown", lines("See [the guide].", "", "[the guide]: gone.md")), {
    "/p/a.md:3: link: gone.md does not resolve (no declaration, symbol or file by that name)",
  })
end

local function test_a_name_the_file_declares_resolves_and_shadows_a_symbol()
  local source = lines(
    "local record Box",
    "  width: integer",
    "end",
    "",
    "--- Grows [`Box.width`]; see [`helper`] and [`Box.grow`].",
    "function Box.grow(step: integer)",
    "  -- By [`step`].",
    "end",
    "",
    "local function helper()",
    "end",
    "",
    "return Box")
  local context = world({}, { helper = { "a.helper", "b.helper" } })
  same(checked(context, "/p/box.tl", "teal", source), {})
end

local function test_a_required_alias_names_its_modules_members()
  local source = lines(
    "local Fs = require(\"cosmic.fs\")",
    "-- [`Fs.read`] reads, [`Fs.nope`] does not.",
    "return Fs.read")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read" } })
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: Fs.nope does not resolve (cosmic.fs has no nope)",
  })
end

--- A link into a module the build made for it refused says so, rather than that the module lacks the member: what the
--- symbols hold of it is an earlier build's. A module that built still lacks what it lacks.
local function test_a_link_into_a_module_that_did_not_build_says_so()
  local source = lines(
    "local M = require(\"m\")",
    "-- [`M.two`] and [`m.three`], beside [`Fs.nope`].",
    "local Fs = require(\"cosmic.fs\")",
    "return M")
  local context = world({}, {}, { ["m.one"] = { "m.one" } })
  context.refused = function(module: string): boolean return module == "m" end
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: M.two does not resolve (m did not build, so its symbols are unknown; fix it first)",
    "/p/a.tl:2: link: m.three does not resolve (m did not build, so its symbols are unknown; fix it first)",
    "/p/a.tl:2: link: Fs.nope does not resolve (cosmic.fs has no nope)",
  })
end

--- A module of the tree that built covers its own members though a module above it did not, whether or not an
--- earlier build knew it: the link names what it lacks, or waits for the symbols, and never blames the parent.
local function test_a_link_into_a_module_that_built_under_one_that_did_not_says_what_it_lacks()
  local source = lines(
    "local S = require(\"m.sub\")",
    "-- [`S.g`], [`S.nope`], [`m.sub.g`] and [`m.sub.nope`], beside [`m.gone`].",
    "return S")
  local files = { ["/p/m/init.tl"] = "", ["/p/m/sub.tl"] = "" }
  local refused = function(module: string): boolean return module == "m" end
  -- A first build: no symbols of the project at all.
  local first = world(files, {}, {}, nil, "the project has no projection yet")
  first.refused = refused
  same(checked(first, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: m.gone does not resolve (m did not build, so its symbols are unknown; fix it first)",
  })
  -- An earlier build's symbols, from before m.sub was added.
  local later = world(files, {}, { ["m.one"] = { "m.one" } })
  later.refused = refused
  same(checked(later, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: S.g does not resolve (m.sub has no g)",
    "/p/a.tl:2: link: S.nope does not resolve (m.sub has no nope)",
    "/p/a.tl:2: link: m.sub.g does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:2: link: m.sub.nope does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:2: link: m.gone does not resolve (m did not build, so its symbols are unknown; fix it first)",
  })
end

--- A path the tree ignores stays refused, saying why: no fresh checkout has it.
local function test_a_link_to_an_ignored_path_says_it_is_ignored()
  local context = world({ ["/p/a.md"] = "", ["/p/out/results.db"] = "", ["/p/node_modules/x/README.md"] = "" })
  local kind = context.kind
  local function ignored(relative: string): boolean
    return relative:sub(1, 4) == "out/" or relative:sub(1, 13) == "node_modules/"
  end
  context.kind = function(path: string): string?
    if ignored(path:sub(4)) then return nil end
    return kind(path)
  end
  context.ignored = ignored
  same(checked(context, "/p/a.md", "markdown", "[r](out/results.db) [n](node_modules/x/README.md)\n"), {
    "/p/a.md:1: link: out/results.db does not resolve (it is ignored (.gitignore), so absent from a fresh " ..
      "checkout: link the source or rule that makes it, or write it as code text)",
    "/p/a.md:1: link: node_modules/x/README.md does not resolve (it is under node_modules/, absent from a fresh " ..
      "checkout: link the source that names the package, or write it as code text)",
  })
end

--- A comment sees an alias where Lua has it in scope: after its
--- declaration, to the end of the block that declares it.
local function test_an_alias_in_one_function_names_nothing_in_another()
  local source = lines(
    "local function a()",
    "  -- Not yet: [`Fs.read`].",
    "  local _ = 1",
    "  local Fs = require(\"cosmic.fs\")",
    "  -- [`Fs.read`] reads.",
    "  return Fs.read",
    "end",
    "",
    "--- Not here: [`Fs.read`].",
    "local function b()",
    "  -- Nor here: [`Fs.read`].",
    "end",
    "",
    "return { a = a, b = b }")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read" } })
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: Fs.read does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:9: link: Fs.read does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:11: link: Fs.read does not resolve (no declaration, symbol or file by that name)",
  })
end

--- A top-level alias is the file's: every comment sees it, one above
--- its declaration too.
local function test_a_top_level_alias_names_its_module_everywhere()
  local source = lines(
    "--- Reads with [`Fs.read`].",
    "local function a(): function(string): string",
    "  -- [`Fs.read`] again.",
    "  return Fs.read",
    "end",
    "",
    "local Fs = require(\"cosmic.fs\")",
    "",
    "return a")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read" } })
  same(checked(context, "/p/a.tl", "teal", source), {})
end

--- A local of an alias's name shadows it where it is in scope, and a
--- local's name is declared only there.
local function test_a_local_shadows_an_alias_where_it_is_in_scope()
  local source = lines(
    "local Fs = require(\"cosmic.fs\")",
    "",
    "local function a(Fs: {string: integer}, count: integer): integer",
    "  -- [`Fs.read`] is no alias here; [`count`] is a parameter.",
    "  return Fs.read + count",
    "end",
    "",
    "--- [`Fs.read`] is again, and [`count`] is nothing.",
    "local function b()",
    "end",
    "",
    "return { a = a, b = b }")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read" } })
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:4: link: Fs.read does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:8: link: count does not resolve (a name alone links only to a declaration of its own file; " ..
      "write another module's symbol in full (`module.member`))",
  })
end

--- A doc comment above a declaration sees the scope the declaration is
--- in, the declaration's own name included and its parameters left to
--- its body; a function type's parameters no comment sees.
local function test_a_doc_comment_sees_its_declarations_scope()
  local source = lines(
    "local record Shape",
    "  --- By [`scale`].",
    "  grow: function(scale: integer)",
    "end",
    "",
    "local function outer(): integer",
    "  --- [`inner`] counts to [`n`].",
    "  local function inner(n: integer): integer",
    "    -- To [`n`].",
    "    return n",
    "  end",
    "  return inner(1)",
    "end",
    "",
    "return { outer = outer, Shape = Shape }")
  local no_name = " does not resolve (a name alone links only to a declaration of its own file; " ..
    "write another module's symbol in full (`module.member`))"
  same(checked(world({}), "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: scale" .. no_name,
    "/p/a.tl:7: link: n" .. no_name,
  })
end

--- A function a local holds scopes its parameters and locals as any
--- other does.
local function test_a_local_functions_value_scopes_its_names()
  local source = lines(
    "local gfn = function(gp: integer): integer",
    "  local gl = gp",
    "  -- [`gp`] and [`gl`].",
    "  return gl",
    "end")
  same(checked(world({}), "/p/a.tl", "teal", source), {})
end

--- A local is in scope past its statement: a plain comment above it
--- still sees the alias it shadows; the doc comment of the declaration
--- sees the name it declares.
local function test_a_local_is_in_scope_past_its_statement()
  local source = lines(
    "local Fs = require(\"cosmic.fs\")",
    "",
    "local function a(): integer",
    "  -- [`Fs.read`] is the alias's.",
    "  local Fs = 1",
    "  return Fs",
    "end",
    "",
    "local function b(): integer",
    "  --- [`Fs.read`] is this local's.",
    "  local Fs = 1",
    "  return Fs",
    "end",
    "",
    "return { a = a, b = b }")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read" } })
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:10: link: Fs.read does not resolve (no declaration, symbol or file by that name)",
  })
end

--- A comment above a top-level name's first declaration sees that one,
--- not a later one of the same name.
local function test_a_comment_above_a_top_level_name_sees_its_first_declaration()
  local source = lines(
    "local function a(): integer",
    "  -- [`Fs.read`] reads.",
    "  return 1",
    "end",
    "",
    "local Fs = require(\"cosmic.fs\")",
    "local _ = Fs",
    "local Fs = require(\"other.fs\")",
    "-- [`Fs.write`] writes.",
    "return { a = a, Fs = Fs }")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read" },
    ["other.fs.write"] = { "other.fs.write" } })
  same(checked(context, "/p/a.tl", "teal", source), {})
end

--- The build records each link with what its comment's scope makes of
--- it: whether the file declares the name there, and the alias its
--- first part is there.
local function test_a_link_is_recorded_by_the_scope_it_is_in()
  local source = lines(
    "local function a()",
    "  local Fs = require(\"cosmic.fs\")",
    "  local step = 1",
    "  -- [`Fs.read`] by [`step`].",
    "  return Fs.read, step",
    "end",
    "",
    "-- [`Fs.read`] by [`step`].",
    "return a")
  local chunk = assert(Node.parse(source, "a.tl"))
  local got: mut {string} = {}
  for _, found in ipairs(SyntaxLinkText.found(chunk, Node.scope(chunk, "a.tl"), source)) do
    got[#got + 1] = tostring(found.link.line) .. " " .. found.link.target .. " " .. tostring(found.own) ..
      " " .. found.alias
  end
  same(got, {
    "4 Fs.read false cosmic.fs", "4 step true ",
    "8 Fs.read false ", "8 step false ",
  })
end

local function test_a_symbol_resolves_once_and_fails_twice_or_never()
  local context = world({}, { ["M.one"] = { "m.M.one" }, ["M.two"] = { "m.M.two", "n.M.two" },
    one = { "m.one" } })
  same(checked(context, "/p/a.md", "markdown", "[`M.one`], [`M.two`] and [`M.none`]\n"), {
    "/p/a.md:1: link: M.two does not resolve (it names 2: m.M.two, n.M.two; link the one meant in full)",
    "/p/a.md:1: link: M.none does not resolve (no declaration, symbol or file by that name)",
  })
  -- A name alone is its own file's, whatever symbol it spells.
  same(checked(context, "/p/a.md", "markdown", "[`one`]\n"), {
    "/p/a.md:1: link: one does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
  })
end

--- A name in full that names nothing is offered the one symbol declared under its last name (a function that moved to
--- another module), through an alias or spelled from its module; with two of the name, or none, it says nothing more.
--- Where a file of the tree declares one, a symbol of the name declared outside it (a library's) is not counted.
local function test_a_name_that_names_nothing_is_offered_the_one_symbol_of_its_last_name()
  local source = lines(
    "local M = require(\"m\")",
    "-- See [`M.first`], [`M.both`] and [`M.none`]; [`m.first`] and [`m.both`].",
    "return M.second")
  local context = world({ ["/p/p.tl"] = "" }, { first = { "p.first@p.tl", "lib.Range.first@lib/range.tl" },
    twice = { "p.twice@p.tl", "q.T.twice" }, second = { "m.second" }, lone = { "lib.Range.lone@lib/range.tl" },
    both = { "lib.a.both@lib/a.tl", "lib.b.both@lib/b.tl" } }, { ["m.second"] = { "m.second" } })
  same(checked(context, "/p/a.md", "markdown", "[`m.twice`] [`m.lone`] [`m.both`]\n"), {
    "/p/a.md:1: link: m.twice does not resolve (no declaration, symbol or file by that name; p.twice has that name: " ..
      "link it in full)",
    "/p/a.md:1: link: m.lone does not resolve (no declaration, symbol or file by that name; lib.Range.lone has that " ..
      "name: link it in full)",
    "/p/a.md:1: link: m.both does not resolve (no declaration, symbol or file by that name)",
  })
  same(checked(context, "/p/n.tl", "teal", source), {
    "/p/n.tl:2: link: M.first does not resolve (m has no first; p.first has that name: link it in full)",
    "/p/n.tl:2: link: M.both does not resolve (m has no both)",
    "/p/n.tl:2: link: M.none does not resolve (m has no none)",
    "/p/n.tl:2: link: m.first does not resolve (no declaration, symbol or file by that name; p.first has that name: " ..
      "link it in full)",
    "/p/n.tl:2: link: m.both does not resolve (no declaration, symbol or file by that name)",
  })
  -- Asked by one name, the symbols give a module of that name by its first row, which is no symbol of the name.
  local module = world({}, { first = { "first.other" } })
  same(checked(module, "/p/a.md", "markdown", "[`m.first`]\n"), {
    "/p/a.md:1: link: m.first does not resolve (no declaration, symbol or file by that name)",
  })
end

local function test_a_file_resolves_from_its_directory_then_the_root()
  local context = world({
    ["/p/doc/a.md"] = "",
    ["/p/doc/b.md"] = "",
    ["/p/internal/build/x.tl"] = "",
    ["/p/o/bin/y"] = "",
    ["/q/z.md"] = "",
  })
  same(checked(context, "/p/doc/a.md", "markdown", lines(
    "[b](b.md) [x](internal/build/x.tl) [up](../internal/build/x.tl) [dir](../internal/build/) [top](/doc/b.md)",
    "[out](../o/bin/y) [gone](c.md) [far](../../q/z.md)")), {
      "/p/doc/a.md:2: link: ../o/bin/y does not resolve (it is under o/, a stale build directory)",
      "/p/doc/a.md:2: link: c.md does not resolve (no declaration, symbol or file by that name)",
      "/p/doc/a.md:2: link: ../../q/z.md does not resolve (it lies outside the project's root)",
    })
end

--- A relative path that names no file says where it looked, not that it lies outside the root because the root, the
--- second place it is looked for, has no parent; one file of the tree of its name is offered, spelled from the link.
local function test_a_path_to_no_file_says_where_it_looked_and_what_has_its_name()
  local context = world({ ["/p/doc/a.md"] = "", ["/p/lib/util.tl"] = "", ["/p/x/two.md"] = "", ["/p/y/two.md"] = "" })
  context.named_files = function(basename: string): {string}
    local by_name: {string: {string}} = { ["util.tl"] = { "lib/util.tl" }, ["two.md"] = { "x/two.md", "y/two.md" } }
    return by_name[basename] or {}
  end
  same(checked(context, "/p/doc/a.md", "markdown", lines(
    "[u](../pkg/util.tl) [v](util.tl) [w](sub/util.tl) [t](../z/two.md) [n](../pkg/none.md)")), {
      "/p/doc/a.md:1: link: ../pkg/util.tl does not resolve (no file at pkg/util.tl; lib/util.tl has that name: link " ..
        "it as ../lib/util.tl)",
      "/p/doc/a.md:1: link: util.tl does not resolve (no declaration, symbol or file by that name; lib/util.tl has " ..
        "that name: link it as ../lib/util.tl)",
      "/p/doc/a.md:1: link: sub/util.tl does not resolve (no file at doc/sub/util.tl or sub/util.tl; lib/util.tl " ..
        "has that name: link it as ../lib/util.tl)",
      "/p/doc/a.md:1: link: ../z/two.md does not resolve (no file at z/two.md)",
      "/p/doc/a.md:1: link: ../pkg/none.md does not resolve (no file at pkg/none.md)",
    })
end

--- A module of the tree that docs holds nothing of (no leading `---`) is said to be one, with the two fixes; a module's
--- name alone is already in full, so its file is the link left to write.
local function test_a_module_docs_knows_nothing_of_says_so()
  local context = world({ ["/p/data/bare.tl"] = "", ["/p/figures.tl"] = "" })
  same(checked(context, "/p/a.md", "markdown", "[`data.bare`] [`figures`] [`data.none`] [`other`]\n"), {
    "/p/a.md:1: link: data.bare does not resolve (data.bare is a module of the tree with no doc comment, so docs " ..
      "knows nothing of it: give data/bare.tl a leading `---`, or link the file `data/bare.tl`)",
    "/p/a.md:1: link: figures does not resolve (a name alone links only to a declaration of its own file, and " ..
      "figures is a module: link its file `figures.tl`)",
    "/p/a.md:1: link: data.none does not resolve (no declaration, symbol or file by that name)",
    "/p/a.md:1: link: other does not resolve (a name alone links only to a declaration of its own file; write " ..
      "another module's symbol in full (`module.member`))",
  })
end

--- Where the symbols are an earlier build's, a name of a module of the tree that is new or changed since that build is
--- not known yet, through an alias or in full: the module may declare it. Any other module resolves as it did, and a name of
--- no module of the tree still names nothing.
local function test_a_link_checked_against_an_earlier_build_is_not_known_yet()
  local source = lines(
    "local F = require(\"fresh\")",
    "-- [`F.thing`], [`fresh.thing`], [`fresh.sub.thing`], [`other.nope`] and [`gone.thing`].",
    "return F")
  local context = world({ ["/p/fresh.tl"] = "", ["/p/other.tl"] = "" }, { other = { "other" } })
  context.stale = function(): string? return "the build refuses typed.tl" end
  context.since = function(module: string): string?
    return if module == "fresh" then "new" else nil end
  end
  local later = "not known yet: fresh is new since the last build, which links are checked against while the build " ..
    "refuses typed.tl; fix that first"
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: F.thing does not resolve (" .. later .. ")",
    "/p/a.tl:2: link: fresh.thing does not resolve (" .. later .. ")",
    "/p/a.tl:2: link: fresh.sub.thing does not resolve (" .. later .. ")",
    "/p/a.tl:2: link: other.nope does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:2: link: gone.thing does not resolve (no declaration, symbol or file by that name)",
  })
  -- A module whose text has changed since may declare the name now; the rest is as before.
  context.since = function(module: string): string?
    return if module == "other" then "changed" else nil end
  end
  local named = lines("local O = require(\"other\")", "-- [`other.nope`], [`O.nope`] and [`gone.thing`].", "return O")
  local since = "not known yet: other changed since the last build, which links are checked against while the build " ..
    "refuses typed.tl; fix that first"
  same(checked(context, "/p/a.tl", "teal", named), {
    "/p/a.tl:2: link: other.nope does not resolve (" .. since .. ")",
    "/p/a.tl:2: link: O.nope does not resolve (" .. since .. ")",
    "/p/a.tl:2: link: gone.thing does not resolve (no declaration, symbol or file by that name)",
  })
  context.stale = function(): string? return nil end
  same(checked(context, "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: F.thing does not resolve (fresh has no thing)",
    "/p/a.tl:2: link: fresh.thing does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:2: link: fresh.sub.thing does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:2: link: other.nope does not resolve (no declaration, symbol or file by that name)",
    "/p/a.tl:2: link: gone.thing does not resolve (no declaration, symbol or file by that name)",
  })
end

local function test_an_anchor_names_a_heading()
  local context = world({
    ["/p/a.md"] = lines("# Top", "", "## Links: the `x` form", "## Links: the `x` form"),
    ["/p/b.tl"] = "",
  })
  same(checked(context, "/p/c.md", "markdown", lines(
    "# Here",
    "[a](a.md#top) [b](a.md#links-the-x-form) [c](a.md#links-the-x-form-1) [d](#here)",
    "[e](a.md#missing) [f](#nowhere) [g](b.tl#L3) [h](b.tl#top) [i](/p#x)")), {
      "/p/c.md:3: link: a.md#missing does not resolve (no heading of a.md has the anchor #missing)",
      "/p/c.md:3: link: #nowhere does not resolve (no heading of c.md has the anchor #nowhere)",
      "/p/c.md:3: link: b.tl#top does not resolve (only a Markdown file's headings take an anchor)",
      "/p/c.md:3: link: /p#x does not resolve (no file at p)",
    })
end

--- A shortcut that names a symbol and a file fails, saying how to name
--- either; an inline link names the file, as a Markdown path does.
local function test_a_shortcut_to_a_symbol_and_a_file_is_ambiguous()
  local context = world({ ["/p/build.zig"] = "" }, { ["build.zig"] = { "zig.build.zig" } })
  same(checked(context, "/p/a.md", "markdown", "[`build.zig`] [build script](build.zig)\n"), {
    "/p/a.md:1: link: build.zig does not resolve (it names 2: the file build.zig, " ..
      "zig.build.zig; write ./build.zig for the file, or the symbol in full)",
  })
end

--- An inline link to no file is a name next, as a shortcut is.
local function test_an_inline_link_to_no_file_is_a_name()
  local context = world({}, { ["M.thing"] = { "m.M.thing" } })
  same(checked(context, "/p/a.md", "markdown", "[the thing](M.thing) [none](M.none)\n"), {
    "/p/a.md:1: link: M.none does not resolve (no declaration, symbol or file by that name)",
  })
end

--- Where the project has no database of its own, a shortcut that names
--- no symbol it has is not failed, but counted; a path is still checked.
local function test_symbols_go_unchecked_in_a_project_not_built()
  local context = world({}, {}, {}, {}, "not built")
  local resolver = link_resolve.resolver(context)
  local source = lines("local x = 1", "-- [`x`], [`M.thing`] and [gone](gone.md)", "return x")
  same(SyntaxLinks.check(resolver, "/p/a.tl", "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: gone.md does not resolve (no declaration, symbol or file by that name)",
  })
  assert(resolver.unchecked == 1, tostring(resolver.unchecked))
end

--- The Lua standard library this program carries resolves by its own
--- names, `warn` and `_VERSION` among them; what cosmic leaves out
--- (`io`, `dofile`) does not.
local function test_the_standard_library_resolves()
  same(checked(world({}), "/p/a.md", "markdown",
    "[`string.format`] [`table.concat`] [`print`] [`warn`] [`_VERSION`] [`io.open`] [`dofile`]\n"), {
      "/p/a.md:1: link: io.open does not resolve (no declaration, symbol or file by that name)",
      "/p/a.md:1: link: dofile does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
    })
end

--- A global resolves by what `_G` holds when the link is read: one set
--- since resolves, members and all, and one never set does not.
local function test_a_global_the_runtime_adds_resolves()
  local globals = _G as {string: any} -- checked: cast_refused, unchecked_binding
  rawset(globals, "links_test_added", { member = true })
  local ok, found = pcall(checked, world({}), "/p/a.md", "markdown",
    "[`links_test_added.member`] [`links_test_added.other`] [`links_test_never`]\n")
  rawset(globals, "links_test_added", nil) -- checked: array_of_optional
  assert(ok, tostring(found))
  same(found as {string}, { -- checked: cast_refused
    "/p/a.md:1: link: links_test_added.other does not resolve (no declaration, symbol or file by that name)",
    "/p/a.md:1: link: links_test_never does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
  })
end

--- A global is reached from `_G` once: `_G` and `package.config`
--- resolve, but neither a step back into `_G` nor one into
--- `package.loaded` or `package.preload`, which hold what this process
--- loaded, does.
local function test_a_global_is_not_reached_through_g_or_package_loaded()
  same(checked(world({}), "/p/a.md", "markdown",
    "[`_G`] [`package.config`] [`_G._G.print`] [`package.loaded._G.warn`] " ..
      "[`package.loaded.string.format`] [`package.preload`]\n"), {
        "/p/a.md:1: link: _G._G.print does not resolve (no declaration, symbol or file by that name)",
        "/p/a.md:1: link: package.loaded._G.warn does not resolve (no declaration, symbol or file by that name)",
        "/p/a.md:1: link: package.loaded.string.format does not resolve (no declaration, symbol or file by that name)",
        "/p/a.md:1: link: package.preload does not resolve (no declaration, symbol or file by that name)",
      })
end

local function test_a_path_is_unescaped_and_its_query_dropped()
  local context = world({ ["/p/my file.md"] = "", ["/p/README.md"] = "" })
  same(checked(context, "/p/a.md", "markdown", "[a](my%20file.md) [b](README.md?plain=1)\n"), {})
end

--- Only the root's `o/`, a stale build directory, is refused as such; a link that leads out of
--- the root is refused, and so is a path that climbs out of it.
local function test_only_the_roots_output_and_the_outside_are_refused()
  local context = world({
    ["/p/sub/o/x.md"] = "",
    ["/p/o/y.md"] = "",
    ["/p/out/z.md"] = "",
    ["/elsewhere/z.md"] = "",
  }, {}, {}, { ["/p/out"] = "/elsewhere" })
  same(checked(context, "/p/a.md", "markdown",
    "[x](sub/o/x.md) [y](o/y.md) [z](out/z.md) [up](../)\n"), {
      "/p/a.md:1: link: o/y.md does not resolve (it is under o/, a stale build directory)",
      "/p/a.md:1: link: out/z.md does not resolve (a symbolic link leads it out of the project)",
      "/p/a.md:1: link: ../ does not resolve (it lies outside the project's root)",
    })
end

--- The root's `o/` is refused before anything is asked of it, so what
--- the build writes there never enters what a projection is signed by
--- ([`internal.build.link_index`]), whether or not the path is there.
local function test_the_roots_output_is_never_looked_at()
  local context = world({ ["/p/o/y.md"] = "" })
  local kind = context.kind
  local asked: mut {string} = {}
  context.kind = function(path: string): string?
    asked[#asked + 1] = path
    return kind(path)
  end
  same(checked(context, "/p/a.md", "markdown", "[y](o/y.md) [z](o/z.md)\n"), {
    "/p/a.md:1: link: o/y.md does not resolve (it is under o/, a stale build directory)",
    "/p/a.md:1: link: o/z.md does not resolve (it is under o/, a stale build directory)",
  })
  for _, path in ipairs(asked) do
    assert(path:sub(1, 5) ~= "/p/o/", "asked after " .. path)
  end
end

--- Underlined headings, `<a id>` and `<a name>` give anchors too, and
--- a pictograph drops out of one as GitHub drops it.
local function test_every_kind_of_heading_gives_an_anchor()
  local context = world({
    ["/p/a.md"] = lines("Setext", "======", "", "Second", "---", "",
      "## Emoji \u{1F680} heading", "<a id=\"custom\"></a> <a name='named'></a>"),
  })
  same(checked(context, "/p/c.md", "markdown",
    "[a](a.md#setext) [b](a.md#second) [c](a.md#emoji--heading) [d](a.md#custom) [e](a.md#named)\n"), {})
end

--- A definition holds in its own comment block: in another, its label
--- is prose.
local function test_a_definition_holds_in_its_own_comment_block()
  local source = lines(
    "-- See [the guide][guide].",
    "-- [guide]: doc/missing.md",
    "",
    "-- And [again][guide].",
    "local x = 1",
    "return x")
  same(checked(world({}), "/p/a.tl", "teal", source), {
    "/p/a.tl:2: link: doc/missing.md does not resolve (no file at doc/missing.md)",
  })
end

local function test_a_definitions_target_is_checked_where_it_is()
  same(checked(world({}), "/p/a.md", "markdown", "[x][y]\n\n[y]: nowhere.md\n"), {
    "/p/a.md:3: link: nowhere.md does not resolve (no declaration, symbol or file by that name)",
  })
end

--- A Markdown file's broken link in an indented code block or an HTML
--- comment is not checked; one in a list item's indented paragraph is.
local function test_a_link_in_code_or_a_comment_goes_unchecked()
  local source = lines(
    "Text.",
    "",
    "    [broken](nowhere.md)",
    "",
    "<!-- [broken](nowhere.md) -->",
    "",
    "- an item",
    "",
    "    [broken](still_nowhere.md)")
  same(checked(world({ ["/p/a.md"] = source }), "/p/a.md", "markdown", source), {
    "/p/a.md:9: link: still_nowhere.md does not resolve (no declaration, symbol or file by that name)",
  })
end

--- A C comment's lines with no `*` are read against its first line's
--- text, not the file's margin: its second paragraph is no code.
local function test_a_c_comments_starless_lines_are_read_against_its_first()
  local source = lines("int x;", "    /* First paragraph.", "", "       Second [x](broken.md). */")
  same(checked(world({ ["/p/a.c"] = source }), "/p/a.c", "c", source), {
    "/p/a.c:4: link: broken.md does not resolve (no declaration, symbol or file by that name)",
  })
end

local function test_a_url_is_not_checked()
  same(checked(world({}), "/p/a.md", "markdown",
    "[a](https://example.com/x) [b](http://x) [c](mailto:a@b)\n"), {})
end

local function test_code_is_not_comment()
  local source = lines("local t = { [\"[`x`]\"] = 1 }", "return t")
  same(checked(world({}), "/p/a.tl", "teal", source), {})
end

--- A world whose symbols come from a database the docs fixture builds.
local function test_the_databases_answer_a_symbol_and_a_member_in_full(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/fs.tl"] = lines(
      "--- Files.",
      "local record Fs",
      "end",
      "",
      "--- The whole of a file.",
      "function Fs.read(path: string): string",
      "  return path",
      "end",
      "",
      "return Fs"),
    ["internal/cosmic/raw.tl"] = lines(
      "--- Raw things.",
      "local record raw",
      "  --- One box.",
      "  record Box",
      "    --- Grows the box.",
      "    grow: function(Box, n: integer): boolean",
      "  end",
      "end",
      "",
      "return raw"),
    ["cosmic/thing.tl"] = lines(
      "--- Things.",
      "local type raw = require(\"internal.cosmic.raw\")",
      "",
      "local record Thing",
      "  --- A box.",
      "  type Box = raw.Box",
      "end",
      "",
      "return Thing"),
    ["internal/build/other.tl"] = lines(
      "local record other",
      "end",
      "",
      "--- Reads.",
      "function other.read(): string",
      "  return \"\"",
      "end",
      "",
      "return other"),
  })
  local context = links.context(dir, function(): Doc.View?, string
    return docs.view({ db })
  end, function(): string? return nil end)
  same(checked(context, dir .. "/a.md", "markdown", lines(
    "[`Fs.read`] [`cosmic.fs.read`] [`cosmic.fs.Fs.read`] [`cosmic.fs`] [`read`]",
    "[`Thing.Box.grow`] [`cosmic.thing.Box.grow`] [`Thing.Box.shrink`]")), {
      dir .. "/a.md:1: link: read does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
      dir .. "/a.md:2: link: Thing.Box.shrink does not resolve " ..
        "(no declaration, symbol or file by that name)",
    })
  same(checked(context, dir .. "/b.tl", "teal", lines(
    "local Thing = require(\"cosmic.thing\")",
    "-- [`Thing.Box.grow`] grows; [`Thing.Box.shrink`] does not.",
    "return Thing")), {
      dir .. "/b.tl:2: link: Thing.Box.shrink does not resolve (cosmic.thing has no Box.shrink)",
    })
end

--- A function a record declares as a field and its file defines is one declaration, though docs holds two rows of it:
--- it resolves by every spelling. Two things a link spells alike (a module, and a function its parent exports by that
--- name) are told apart by kind and file, with the spelling that links each alone, never "link it in full".
local function test_one_declaration_is_one_answer_and_two_spelled_alike_are_told_apart(dir: string)
  local files: {string: string} = {
    ["lib/rundb.tl"] = lines(
      "--- Runs.",
      "local record RunDb",
      "  --- The years.",
      "  years: function(): integer",
      "end",
      "",
      "function RunDb.years(): integer",
      "  return 1",
      "end",
      "",
      "--- Its meta.",
      "function RunDb.meta(): integer",
      "  return 2",
      "end",
      "",
      "return RunDb"),
    ["lib/rundb/meta.tl"] = lines(
      "--- Meta, data only.",
      "local meta: {string: integer} = { a = 1 }",
      "return meta"),
  }
  -- On disk too, so the spelling offered for the module, its file, is seen to resolve.
  assert(Fs.mkdirs(dir .. "/lib/rundb"))
  for path, text in pairs(files) do
    assert(Fs.write(dir .. "/" .. path, text))
  end
  local db = fixture.database(dir, files)
  local context = links.context(dir, function(): Doc.View?, string
    return docs.view({ db })
  end, function(): string? return nil end)
  same(checked(context, dir .. "/a.md", "markdown", lines(
    "[`lib.rundb.years`] [`lib.rundb.RunDb.years`] [`RunDb.years`] [`lib.rundb.meta`]",
    "[`lib.rundb.RunDb.meta`] [`./lib/rundb/meta.tl`]")), {
      dir .. "/a.md:1: link: lib.rundb.meta does not resolve (it names 2 spelled alike: the function lib.rundb.meta " ..
        "(lib/rundb.tl), write lib.rundb.RunDb.meta; the module lib.rundb.meta (lib/rundb/meta.tl), write " ..
        "./lib/rundb/meta.tl)",
    })
  same(checked(context, dir .. "/b.tl", "teal", lines(
    "local RunDb = require(\"lib.rundb\")",
    "-- [`RunDb.years`] and [`RunDb.meta`].",
    "return RunDb")), {})
end

--- A declaration a module keeps to itself is linked by its last names from its own file alone, so one new in a file makes
--- no other file's link ambiguous; from elsewhere it is linked in full. A file's own declaration is meant before another
--- module's of the same last names.
local function test_a_private_declaration_is_linked_by_its_last_names_from_its_own_file_alone(dir: string)
  local db = fixture.database(dir, {
    ["lib/words.tl"] = lines(
      "--- Words.",
      "local record words",
      "  --- What is declared.",
      "  record Declared",
      "    --- Its names.",
      "    names: integer",
      "  end",
      "end",
      "return words"),
    ["lib/more.tl"] = lines(
      "--- More.",
      "local record more",
      "  --- What is declared.",
      "  record Said",
      "    --- Its names.",
      "    names: integer",
      "  end",
      "  --- What is declared here.",
      "  record Twice",
      "    --- Its names.",
      "    names: integer",
      "  end",
      "end",
      "return more"),
    ["lib/store.tl"] = lines(
      "--- Stores.",
      "local record store",
      "  --- What is declared here.",
      "  record Twice",
      "    --- Its names.",
      "    names: integer",
      "  end",
      "end",
      "--- Kept here.",
      "local record Declared",
      "  --- Its names.",
      "  names: integer",
      "  --- One inside.",
      "  record Inner",
      "    --- Its depth.",
      "    depth: integer",
      "  end",
      "end",
      "local d: Declared = { names = 1 }",
      "assert(d.names == 1)",
      "--- A box, handed out.",
      "local class Box",
      "  size: integer",
      "  --- Grows it.",
      "  function grow(self): integer",
      "    return self.size + 1",
      "  end",
      "end",
      "--- A box.",
      "function store.box(): Box",
      "  return Box{ size = 1 }",
      "end",
      "return store"),
  })
  local context = links.context(dir, function(): Doc.View?, string
    return docs.view({ db })
  end, function(): string? return nil end)
  -- [`Declared.names`] names the one handed out; a private one is refused with the spelling that links it.
  same(checked(context, dir .. "/a.md", "markdown", lines(
    "[`Declared.names`] [`lib.store.Declared.names`] [`lib.store.Declared.Inner.depth`]",
    "[`Inner.depth`]",
    "[`Twice.names`]")), {
      dir .. "/a.md:2: link: Inner.depth does not resolve (only a declaration that its module keeps to itself has that " ..
        "name; write it in full: lib.store.Declared.Inner.depth)",
      dir .. "/a.md:3: link: Twice.names does not resolve (it names 2: lib.more.Twice.names, lib.store.Twice.names; " ..
        "link the one meant in full)",
    })
  same(checked(context, dir .. "/lib/store.tl", "teal", lines(
    "-- [`Inner.depth`] and [`Twice.names`].",
    "return {}")), {})
  -- A method of a class handed out is no private name, though its row of docs is not marked exported.
  same(checked(context, dir .. "/a.md", "markdown", "[`Box:grow`]\n"), {})
end

--- What `[`target`]` in the file `from` (a.md by default) names among `files`, or the failure.
local function meant_in(dir: string, files: {string: string}, target: string, from?: string): string
  local db = fixture.database(dir, files)
  local resolver = link_resolve.resolver(links.context(dir, function(): Doc.View?, string
    return docs.view({ db })
  end, function(): string? return nil end))
  local found, why = link_resolve.resolve(resolver, dir .. "/" .. (from or "a.md"), target, function(): link_text.Declared
    return { names = {}, aliases = {} }
  end, false)
  return if found ~= nil then found.module .. ": " .. found.symbol else why end
end

--- A private declaration new in one file changes no link of another: neither where it holds an alias of the same names
--- as the one the link goes through, nor where its module's name and its own spell the link's in full, nor where it alone
--- has the name of an alias's member.
local function test_a_new_private_declaration_changes_no_link_of_another_file(dir: string)
  local base = lines(
    "--- Bases.",
    "local record base",
    "  --- A handle.",
    "  record Handle",
    "    --- Closes it.",
    "    close: function()",
    "  end",
    "end",
    "return base")
  local api = lines(
    "--- Api.",
    "local base = require(\"lib.base\")",
    "local record api",
    "  --- What it hands out.",
    "  record Api",
    "    --- Its handle.",
    "    type Handle = base.Handle",
    "  end",
    "end",
    "return api")
  local config = lines(
    "--- Config.",
    "local record config",
    "  --- Options.",
    "  record Opts",
    "    --- How wide.",
    "    width: integer",
    "  end",
    "end",
    "return config")
  local before: {string: string} = { ["lib/base.tl"] = base, ["lib/api.tl"] = api, ["lib/config.tl"] = config }
  local after: mut {string: string} = {}
  for path, text in pairs(before) do
    after[path] = text
  end
  after["lib/late.tl"] = lines(
    "--- Late.",
    "local base = require(\"lib.base\")",
    "local record late",
    "end",
    "--- Kept here.",
    "local record Api",
    "  --- Its handle.",
    "  type Handle = base.Handle",
    "end",
    "local a: Api = {}",
    "assert(a ~= nil)",
    "return late")
  after["config.tl"] = lines(
    "--- A config at the root.",
    "local record config",
    "end",
    "--- Kept here.",
    "local record Opts",
    "  --- How wide.",
    "  width: integer",
    "  --- How high.",
    "  height: integer",
    "end",
    "local o: Opts = { width = 1, height = 1 }",
    "assert(o.width == 1)",
    "return config")
  after["lib/shadow.tl"] = lines(
    "--- Shadows.",
    "local record shadow",
    "end",
    "--- Kept here.",
    "local record Api",
    "  --- Its handle.",
    "  record Handle",
    "    --- Whether it is closed.",
    "    close: boolean",
    "  end",
    "end",
    "local h: Api.Handle = { close = true }",
    "assert(h.close)",
    "return shadow")
  assert(Fs.mkdirs(dir .. "/before") and Fs.mkdirs(dir .. "/after"))
  for _, target in ipairs({ "Api.Handle.close", "config.Opts.width" }) do
    local was = meant_in(dir .. "/before", before, target)
    assert(was:sub(1, 4) == "lib.", target .. ": " .. was)
    local now = meant_in(dir .. "/after", after, target)
    assert(now == was, target .. " named " .. was .. ", and now: " .. now)
  end
  -- In the file that declares what the aliases stand for too, whose own neither alias is.
  local at_base = meant_in(dir .. "/after", after, "Api.Handle.close", "lib/base.tl")
  assert(at_base == "lib.api: Api.Handle.close", at_base)
  -- A file's own private alias is meant there, before another module's alias of its names, and with none beside it.
  local own = meant_in(dir .. "/after", after, "Api.Handle.close", "lib/late.tl")
  assert(own == "lib.late: Api.Handle.close", own)
  after["lib/api.tl"], after["lib/shadow.tl"] = nil, nil
  local alone = meant_in(dir .. "/after", after, "Api.Handle.close", "lib/late.tl")
  assert(alone == "lib.late: Api.Handle.close", alone)
  -- Where nothing handed out has the name, the private one is linked in full.
  local private = meant_in(dir .. "/after", after, "config.Opts.height")
  assert(private == "config: Opts.height", private)
end

--- What a kept verdict heard of a name moves when the module comes to hand it out, or stops to.
local function test_an_answer_says_whether_a_symbol_is_private(dir: string)
  local function said(private: boolean): string
    local context = link_resolve.on_disk(dir, function(_: string): {link_resolve.Symbol}?, string
      return { { module = "m", symbol = "A.b", private = private } }, ""
    end, function(_: string, _: string): {link_resolve.Symbol}?, string return {}, "" end,
      function(): string? return nil end)
    return link_resolve.answer(link_resolve.resolver(context), "s", "A.b")
  end
  assert(said(true) ~= said(false), said(true))
end

--- The symbols a name gives stand in one order, whatever was asked before: the rows of a module are read when a name
--- first asks for them, here the second module's before the first's.
local function test_the_symbols_of_a_name_stand_in_one_order(dir: string)
  local function declaring(module: string): string
    return lines("local record " .. module, "  --- A box.", "  record Box", "    --- Its lid.", "    lid: integer",
      "  end", "end", "", "return " .. module)
  end
  local db = fixture.database(dir, { ["lib/a.tl"] = declaring("A"), ["lib/b.tl"] = declaring("B") })
  local function named(before: {string}): string
    local context = links.context(dir, function(): Doc.View?, string
      return docs.view({ db })
    end, function(): string? return nil end)
    for _, query in ipairs(before) do
      assert(#assert(context.symbols(query)) == 1, query .. " names no one symbol")
    end
    local out: mut {string} = {}
    for _, symbol in ipairs((assert(context.symbols("Box.lid")))) do
      out[#out + 1] = symbol.module .. "." .. symbol.symbol
    end
    return table.concat(out, " ")
  end
  local alone = named({})
  assert(alone == "lib.a.Box.lid lib.b.Box.lid", alone)
  assert(named({ "lib.b.Box.lid" }) == alone, "a name asked before moved the order")
end

--- A name whose rows cannot be read is told as that, not as a name nothing declares.
local function test_a_symbol_that_cannot_be_read_says_why(dir: string)
  local db = fixture.database(dir, { ["lib/a.tl"] = lines("local record A", "  --- A lid.", "  lid: integer", "end", "",
    "return A") })
  local copied = dir .. "/copied.db"
  assert(db:run("VACUUM INTO ?1", { { text = copied } }))
  local copy = assert(Sqlite.open(copied, { writable = true }))
  local context = links.context(dir, function(): Doc.View?, string
    return docs.view({ copy })
  end, function(): string? return nil end)
  assert(#assert(context.symbols("Other.lid")) == 0)
  assert(copy:exec("DROP TABLE docs"))
  local found, why = context.symbols("A.lid")
  assert(found == nil and why:find("no such table: docs", 1, true) ~= nil, why)
end

--- A member a type takes from another module's, through the name its
--- own module binds that module to (`B`, no spelling of `cosmic.base`),
--- resolves, by alias and by base, and so do a type nested in it and a
--- method of its class; one it does not take does not.
local function test_a_member_through_a_required_modules_type_resolves(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/base.tl"] = lines(
      "--- Bases.",
      "",
      "--- A box of the file's own.",
      "local record Box",
      "  --- Its stripes.",
      "  stripes: integer",
      "end",
      "",
      "local record Base",
      "  --- One entry.",
      "  interface Entry",
      "    --- Its path.",
      "    path: string",
      "  end",
      "  --- One box.",
      "  record Box",
      "    --- Its lid.",
      "    record Lid",
      "      --- Its height.",
      "      height: integer",
      "    end",
      "  end",
      "end",
      "",
      "--- A box of the file's own.",
      "function Base.own(): integer",
      "  local box: Box = { stripes = 1 }",
      "  return box.stripes",
      "end",
      "",
      "return Base"),
    ["cosmic/user.tl"] = lines(
      "--- Users.",
      "local B = require(\"cosmic.base\")",
      "",
      "--- A pot.",
      "local class Pot",
      "  --- Its name.",
      "  name: string",
      "  --- Opens it.",
      "  function open(self): string",
      "    return self.name",
      "  end",
      "  --- Names it.",
      "  function __tostring(self): string",
      "    return self.name",
      "  end",
      "end",
      "",
      "local record User",
      "  --- An entry, as the base has it.",
      "  type Entry = B.Entry",
      "  --- An entry of its own.",
      "  record Item is B.Entry",
      "  end",
      "  --- A box, as the base has it.",
      "  type Box = B.Box",
      "  --- A pot, under another name.",
      "  type Jar = Pot",
      "end",
      "",
      "return User"),
  })
  local context = links.context(dir, function(): Doc.View?, string
    return docs.view({ db })
  end, function(): string? return nil end)
  same(checked(context, dir .. "/b.tl", "teal", lines(
    "local User = require(\"cosmic.user\")",
    "-- [`User.Entry.path`], [`User.Item.path`], [`cosmic.user.Item.path`];",
    "-- not [`User.Item.size`]. [`User.Box.Lid`], [`User.Box.Lid.height`], [`User.Jar.open`],",
    "-- [`User.Jar.__tostring`].",
    "return User")), {
      dir .. "/b.tl:3: link: User.Item.size does not resolve (cosmic.user has no Item.size)",
    })
end

--- A module whose value is typed by a record of another name hands out
--- that record's fields as its own members: `Cli.order` through the
--- required alias, and `cosmic.cli.order` in full; another record it
--- exports (`Result`) is no member's.
local function test_a_module_typed_by_another_record_answers_its_fields(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/cli.tl"] = lines(
      "--- Verbs.",
      "--- What a verb answers.",
      "local record Result",
      "  --- Whether it did.",
      "  ok: boolean",
      "end",
      "",
      "local record Module",
      "  --- The order.",
      "  order: {string}",
      "  --- Runs one.",
      "  run: function(): Result",
      "end",
      "",
      "local module: Module = { order = {}, run = function(): Result return { ok = true } end }",
      "",
      "return module"),
  })
  local context = links.context(dir, function(): Doc.View?, string
    return docs.view({ db })
  end, function(): string? return nil end)
  same(checked(context, dir .. "/b.tl", "teal", lines(
    "local Cli = require(\"cosmic.cli\")",
    "-- [`Cli.order`], [`cosmic.cli.order`], [`Module.order`]; not [`Cli.chaos`],",
    "-- nor a field of another record the module hands out: [`Cli.ok`].",
    "return Cli")), {
      dir .. "/b.tl:2: link: Cli.chaos does not resolve (cosmic.cli has no chaos)",
      -- The one symbol named `ok` is offered, spelled as a link to it is.
      dir .. "/b.tl:3: link: Cli.ok does not resolve (cosmic.cli has no ok; cosmic.cli.Result.ok has that name: " ..
        "link it in full)",
    })
end

--- `source`, a file of `kind` at `path`, as [`links.rewrite`] links it,
--- and what it says it linked.
local function rewritten(context: link_resolve.Context, path: string, kind: string,
                         source: string): string, {string}
  local out = SyntaxLinks.rewrite(link_resolve.resolver(context), path, path, kind, source)
  return out.source, out.linked
end

--- A path through a `.git` is git's own metadata, not a file of the
--- project: in a git worktree `.git` is a file, so such a link would
--- resolve in one checkout and not another. It is refused wherever it
--- is, and a code span naming it stays as written.
local function test_a_path_through_git_metadata_is_never_a_file_of_the_tree()
  local context = world({
    ["/p/.git/config"] = "",
    ["/p/vendor/lib/.git/HEAD"] = "",
    ["/p/.gitignore"] = "",
    ["/p/.github/x.yml"] = "",
    ["/p/foo.git/x"] = "",
  })
  same(checked(context, "/p/doc/a.md", "markdown",
    "[c](../.git/config) [h](/vendor/lib/.git/HEAD) [i](../.gitignore) [g](../.github/x.yml) " ..
      "[f](../foo.git/x)\n"), {
        "/p/doc/a.md:1: link: ../.git/config does not resolve (it is under .git, git's own metadata)",
        "/p/doc/a.md:1: link: /vendor/lib/.git/HEAD does not resolve (it is under .git, git's own metadata)",
      })
  local source = "A server stops `/.git/config` and `vendor/lib/.git/HEAD`.\n"
  local out, linked = rewritten(context, "/p/doc/a.md", "markdown", source)
  assert(out == source, out)
  assert(#linked == 0, table.concat(linked, ", "))
end

--- The world the rewriting tests share: a symbol declared in a file of
--- the tree, a name two symbols match, a file, and a directory.
local function linking_world(): link_resolve.Context
  return world({
    ["/p/known.tl"] = "",
    ["/p/internal/build/x.tl"] = "",
    ["/p/doc/guide.md"] = "",
    ["/p/dir/inner.tl"] = "",
  }, {
    ["Known.thing"] = { "known.Known.thing@known.tl" },
    ["Two.names"] = { "a.Two.names", "b.Two.names" },
    ["Loose.name"] = { "loose.Loose.name@elsewhere/loose.tl" },
  })
end

--- Each kind of span the rule links, and each it leaves as written.
local function test_a_plain_span_links_only_when_it_names_one_thing()
  local source = lines(
    "local record Box",
    "  width: integer",
    "end",
    "",
    "local a_local = 1",
    "",
    "--- Links `Box`, `Box.width`, `top_level`, `Known.thing` and `internal/build/x.tl`;",
    "--- not `a_local`, `a_param`, `each_item`, `width`, `Two.names`, `nowhere.tl`,",
    "--- `dir`, `dir/`, `cosmic fix`, `COSMIC_X=0`, `--check`, `x = 1`, `%a+`, `path`,",
    "--- `print` or `string.format`; nor [`Known.thing`] again, nor f`Known.thing`,",
    "--- `Known.thing`(x) or ![`Known.thing`].",
    "---",
    "--- ```",
    "--- `Known.thing`",
    "--- ```",
    "local function top_level(a_param: integer): integer",
    "  for each_item = 1, a_param do a_local = a_local + each_item end",
    "  return a_local",
    "end",
    "",
    "-- The same in a plain comment: `Known.thing`.",
    "return { Box = Box, top_level = top_level }")
  local got, linked = rewritten(linking_world(), "/p/a.tl", "teal", source)
  local want = source:gsub("`Box`, `Box.width`, `top_level`, `Known.thing` and `internal/build/x.tl`",
    "[`Box`], [`Box.width`], [`top_level`], [`Known.thing`] and [`internal/build/x.tl`]"):
    gsub("plain comment: `Known.thing`", "plain comment: [`Known.thing`]")
  same({ got }, { want })
  same(linked, {
    "/p/a.tl:7: link: `Box` would link to Box",
    "/p/a.tl:7: link: `Box.width` would link to Box.width",
    "/p/a.tl:7: link: `top_level` would link to top_level",
    "/p/a.tl:7: link: `Known.thing` would link to known.Known.thing",
    "/p/a.tl:7: link: `internal/build/x.tl` would link to internal/build/x.tl",
    "/p/a.tl:21: link: `Known.thing` would link to known.Known.thing",
  })
  -- What it linked resolves, and nothing more is left to link.
  same(checked(linking_world(), "/p/a.tl", "teal", got), {})
  local again, more = rewritten(linking_world(), "/p/a.tl", "teal", got)
  same({ again }, { got })
  same(more, {})
end

--- A plain span through an alias is linked only where the alias is in
--- scope.
local function test_a_span_links_through_an_alias_only_in_its_scope()
  local source = lines(
    "local function a()",
    "  local Fs = require(\"cosmic.fs\")",
    "  -- `Fs.read` reads.",
    "  return Fs.read",
    "end",
    "",
    "-- `Fs.read` reads.",
    "return a")
  local context = world({}, {}, { ["cosmic.fs.read"] = { "cosmic.fs.read@cosmic/fs.tl" } })
  local got, linked = rewritten(context, "/p/a.tl", "teal", source)
  same({ got }, { (source:gsub("  %-%- `Fs.read`", "  -- [`Fs.read`]")) })
  same(linked, { "/p/a.tl:3: link: `Fs.read` would link to cosmic.fs.read" })
end

--- Where the file's scopes are not read, a bare name links only to
--- what the file declares; a name in full or a path still links.
local function test_c_and_zig_link_a_bare_name_only_to_their_own()
  local c = lines(
    "/* `helper_fn` helps; `Known_thing` and `Known.thing` are elsewhere,",
    " * and `internal/build/x.tl` is a file. */",
    "static int helper_fn (int n) {",
    "  return n; // `n_count` is no name of the file",
    "}")
  local context = world({ ["/p/internal/build/x.tl"] = "" },
    { ["Known.thing"] = { "known.Known.thing" }, Known_thing = { "known.Known_thing" } })
  local got = rewritten(context, "/p/a.c", "c", c)
  same({ got }, { lines(
    "/* [`helper_fn`] helps; `Known_thing` and [`Known.thing`] are elsewhere,",
    " * and [`internal/build/x.tl`] is a file. */",
    "static int helper_fn (int n) {",
    "  return n; // `n_count` is no name of the file",
    "}") })
  local zig = lines(
    "/// `Top_step` is declared, `inner_name` only in a block.",
    "const Top_step = struct {",
    "    const inner_name = 1;",
    "};")
  same({ (rewritten(context, "/p/build.zig", "zig", zig)) }, { (zig:gsub("`Top_step`", "[`Top_step`]")) })
end

--- A span that brackets would make a definition -- at the start of a
--- line, a list item or a quote, with a `:` after it -- is left as
--- written.
local function test_a_span_that_would_become_a_definition_is_left_alone()
  local source = lines(
    "`Known.thing`: the thing.",
    "- `Known.thing`: the thing.",
    "1. `Known.thing`: the thing.",
    "> `Known.thing`: the thing.",
    "Not here `Known.thing`: the thing.")
  same({ (rewritten(linking_world(), "/p/a.md", "markdown", source)) }, { lines(
    "`Known.thing`: the thing.",
    "- `Known.thing`: the thing.",
    "1. `Known.thing`: the thing.",
    "> `Known.thing`: the thing.",
    "Not here [`Known.thing`]: the thing.",
    "",
    "[`Known.thing`]: known.tl") })
end

--- A span a definition of its block already names is left as written:
--- the link would be that definition's, not the span's.
local function test_a_span_a_definition_names_is_left_alone()
  local source = lines("-- `Known.thing` is [the thing][`Known.thing`].", "--", "-- [`Known.thing`]: known.tl",
    "return 1")
  same({ (rewritten(linking_world(), "/p/a.tl", "teal", source)) }, { source })
end

--- A Markdown file gets a definition for each label its links use, at
--- its end, sorted and once each, naming the file that declares a
--- symbol or the file itself, from the file's own directory.
local function test_markdown_gets_a_definition_for_each_label()
  local source = lines(
    "# Guide `Known.thing`",
    "",
    "Use `Known.thing`, then `Known.thing` again, and `internal/build/x.tl`; see [the guide](guide.md),",
    "not `Loose.name`, declared outside the tree, nor `Two.names`.",
    "",
    "[human]: https://example.com")
  local got, linked = rewritten(linking_world(), "/p/doc/a.md", "markdown", source)
  local want = lines(
    "# Guide `Known.thing`",
    "",
    "Use [`Known.thing`], then [`Known.thing`] again, and [`internal/build/x.tl`]; see [the guide](guide.md),",
    "not `Loose.name`, declared outside the tree, nor `Two.names`.",
    "",
    "[human]: https://example.com",
    "",
    "[`internal/build/x.tl`]: ../internal/build/x.tl",
    "[`Known.thing`]: ../known.tl")
  same({ got }, { want })
  assert(#linked == 3, table.concat(linked, "\n"))
  same(checked(linking_world(), "/p/doc/a.md", "markdown", got), {})
  same({ (rewritten(linking_world(), "/p/doc/a.md", "markdown", got)) }, { got })
end

--- The block of definitions follows the links: one whose symbol moved
--- is set right, and one no link uses goes, the block with it when
--- none is left. `cosmic check` finds the stale one first.
local function test_markdown_definitions_follow_their_links()
  local moved = world({ ["/p/moved.tl"] = "", ["/p/known.tl"] = "" },
    { ["Known.thing"] = { "known.Known.thing@moved.tl" } })
  local source = lines("See [`Known.thing`].", "", "[`Known.thing`]: known.tl", "[`Gone.name`]: known.tl")
  same(checked(moved, "/p/a.md", "markdown", source), {
    "/p/a.md:3: link: the definition of Known.thing names known.tl, but Known.thing is declared in moved.tl",
  })
  same({ (rewritten(moved, "/p/a.md", "markdown", source)) },
    { lines("See [`Known.thing`].", "", "[`Known.thing`]: moved.tl") })
  local unused = lines("Nothing links here.", "", "[`Known.thing`]: moved.tl")
  same({ (rewritten(moved, "/p/a.md", "markdown", unused)) }, { lines("Nothing links here.") })
end

--- A shortcut's brackets show as the code span alone, and a code-span
--- label's definition not at all; any other link shows as written.
local function test_a_reader_is_shown_a_link_as_its_code_span()
  same({ link_text.unlinked(lines(
    "See [`Fs.read`], [`x`](a.md), [`y`][z] and `` [`w`] ``.",
    "",
    "[z]: b.md",
    "[`Fs.read`]: cosmic/fs.tl")) }, { lines(
      "See `Fs.read`, [`x`](a.md), [`y`][z] and `` [`w`] ``.",
      "",
      "[z]: b.md"):sub(1, -2) })
end

--- An `@entry` line, a tag for the dead-code check, is no part of what a
--- reader is shown, linked or not, wherever it stands; a mention of the
--- tag inside a line stays, as does a line with no caller after it.
local function test_a_reader_is_not_shown_an_entry_tag()
  same({ link_text.unlinked(lines("Reads [`Fs.read`].", "", "@entry an agent's snippet calls it by name")) },
    { "Reads `Fs.read`." })
  same({ link_text.unlinked(lines("Reads a file.", "@entry the launcher")) }, { "Reads a file." })
  same({ link_text.unlinked("Says `@entry who` is the tag.") }, { "Says `@entry who` is the tag." })
  same({ link_text.untagged("Reads.\r\n\r\n@entry x\r\n") }, { "Reads." })
  same({ link_text.untagged("@entry x\n\nReads.") }, { "Reads." })
  same({ link_text.untagged("A\n@entry x\nB") }, { "A\nB" })
  same({ link_text.untagged("@entry x") }, { "" })
  same({ link_text.untagged("A\n@entry\n") }, { "A\n@entry\n" })
end

--- A name alone links only to its own file's declaration, however
--- few symbols elsewhere spell it: another module's is written in full.
--- A parameter of a signature -- a record's function field, a `.d.tl`
--- declaration -- is the file's too, and blocks the name. A file's name
--- that spells a module (`vendor.tl`) is left as written.
local function test_a_name_alone_links_only_to_its_own_file()
  local context = world({ ["/p/vendor.tl"] = "" }, {
    Other_name = { "other.Other_name" },
    ["vendor.tl"] = { "vendor.tl" },
    ["Other.name"] = { "other.Other.name" },
  })
  local source = lines(
    "local record Box",
    "  grow: function(self: Box, step_size: integer): boolean",
    "end",
    "",
    "local function step_size(): integer return 1 end",
    "",
    "-- `Other_name` is elsewhere, `Other.name` in full; `step_size` is a",
    "-- parameter too; `vendor.tl` is a module's name as well as a file's.",
    "return { Box = Box, step_size = step_size }")
  same({ (rewritten(context, "/p/a.tl", "teal", source)) },
    { (source:gsub("`Other%.name` in full", "[`Other.name`] in full")) })
  local markdown = "Not `Other_name`, but `Other.name`.\n"
  same({ (rewritten(world({ ["/p/other.tl"] = "" }, { ["Other.name"] = { "other.Other.name@other.tl" },
    Other_name = { "other.Other_name@other.tl" } }), "/p/a.md", "markdown", markdown)) },
    { "Not `Other_name`, but [`Other.name`].\n\n[`Other.name`]: other.tl\n" })
end

--- A C header's `---` and `--` lines are a Teal declaration, whose names
--- are not the header's: their spans stay as written.
local function test_a_c_headers_teal_lines_are_left_alone()
  local context = world({}, { ["Known.thing"] = { "known.Known.thing" } })
  local c = lines(
    "/* `Known.thing` in C.",
    " * --- `Known.thing` in Teal.",
    " */")
  same({ (rewritten(context, "/p/a.h", "c", c)) }, { (c:gsub("/%* `Known.thing`", "/* [`Known.thing`]")) })
end

--- A file's name alone is left as written, even with no symbol of the
--- name: it may mean the module the file holds, or another file of the
--- name. A path with a `/` links, and a link written by hand to the
--- name alone still resolves.
local function test_a_files_name_alone_is_left_as_written()
  local context = world({ ["/p/internal/build/thing.tl"] = "", ["/p/internal/build/a.tl"] = "" })
  local source = lines("-- `thing.tl` is here, as is `internal/build/thing.tl`.", "return 1")
  same({ (rewritten(context, "/p/internal/build/a.tl", "teal", source)) },
    { (source:gsub("`internal/build/thing.tl`", "[`internal/build/thing.tl`]")) })
  same(checked(context, "/p/internal/build/a.tl", "teal", lines("-- [`thing.tl`]", "return 1")), {})
end

--- A plain lowercase word links to its own file's top-level function
--- only when it is written as a call; any other name stays as written.
local function test_a_lowercase_name_written_as_a_call_links()
  local source = lines(
    "local function render(): string",
    "  local function inner() end",
    "  inner()",
    "  return \"\"",
    "end",
    "",
    "-- `render()` links; `render`, `render(x)`, `inner()` and `other()` do not.",
    "return { render = render }")
  local got, linked = rewritten(linking_world(), "/p/a.tl", "teal", source)
  same({ got }, { (source:gsub("`render%(%)` links", "[`render()`] links")) })
  same(linked, { "/p/a.tl:7: link: `render()` would link to render" })
  same(checked(linking_world(), "/p/a.tl", "teal", got), {})
end
