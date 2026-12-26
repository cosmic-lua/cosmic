--- What [`cosmic.highlight`] says of each language, half typed text among it.

local Highlight = require("cosmic.highlight")
local Lexer = require("lang.lexer")
local Test = require("cosmic.test")

Test.policy{}

--- Holds the spans of `text`, each as `kind:its text`, to `want`.
local function check(text: string, language: Highlight.Language, want: {string})
  local got: mut {string} = {}
  for _, span in ipairs(Highlight.spans(text, language)) do
    got[#got + 1] = span.kind .. ":" .. text:sub(span.offset, span.offset + span.length - 1)
  end
  local said, expected = table.concat(got, "\n"), table.concat(want, "\n")
  assert(said == expected, "got\n" .. said .. "\nfor\n" .. expected)
end

local function test_teal_names_are_read_by_the_words_around_them()
  check("local Fs = require(\"cosmic.fs\") -- files", "teal", {
    "keyword:local", "type:Fs", "operator:=", "function:require", "string:\"cosmic.fs\"", "comment:-- files" })
  check("local record Point\n  x: integer\nend", "teal", {
    "keyword:local", "keyword:record", "type:Point", "type:integer", "keyword:end" })
  check("local record, type = 1, type(x)", "teal", {
    "keyword:local", "operator:=", "number:1", "function:type" })
  check("s:len() + string.rep('a', MAX_N) + p.x", "teal", {
    "function:len", "operator:+", "function:rep", "string:'a'", "constant:MAX_N", "operator:+", "property:x" })
  check("local t: mut {string} = { a = 1, b = nil }", "teal", {
    "keyword:local", "keyword:mut", "type:string", "operator:=", "property:a", "operator:=", "number:1",
    "property:b", "operator:=", "constant:nil" })
  check("while x do\n  continue\nend\nlocal continue = 1", "teal", {
    "keyword:while", "keyword:do", "keyword:continue", "keyword:end", "keyword:local", "operator:=", "number:1" })
end

local function test_half_typed_teal_keeps_its_colors()
  check("print(\"a\nreturn 1", "teal", { "function:print", "string:\"a", "keyword:return", "number:1" })
  check("x = '\\q' y = [[a\nb", "teal", { "operator:=", "string:'\\q'", "operator:=", "string:[[a\nb" })
  check("--[[ a\nb", "teal", { "comment:--[[ a\nb" })
  check("x = 12ab ?? @ é", "teal", { "operator:=", "number:12ab" })
  check("#!/usr/bin/env cosmic\nreturn", "teal", { "comment:#!/usr/bin/env cosmic", "keyword:return" })
end

--- Every number, string, comment and reserved word that the checker's lexer finds is one here, and no other.
local function test_teal_is_what_the_checker_reads()
  local forms = {
    "'a\\'b' .. \"\\z  \n c\"", "'a\\\nb' x", "'a\\\r\nb' x", "[==[ ]] ]==] x", "[[\r\n]]", "0x1F 1.5 .5 3e-2 1e10 1.5e+3",
    "f(x)! == g[1]!", "-- a\r-- b", "{ -1, #t, ~2, a // b, c << d }",
  }
  for word in pairs(Lexer.reserved) do
    forms[#forms + 1] = "x " .. word .. " y"
  end
  for _, text in ipairs(forms) do
    local want, got: mut {string}, mut {string} = {}, {}
    local tokens = Lexer.lex(text, "").tokens
    for i = 1, Lexer.count(tokens) do
      for _, comment in ipairs(tokens.comments[i] or {}) do
        want[#want + 1] = tostring(comment.offset) .. " " .. tostring(comment.length)
      end
      local kind = Lexer.kind(tokens, i)
      if kind == "string" or kind == "integer" or kind == "number" or kind == "keyword" or kind == "op" then
        want[#want + 1] = tostring(Lexer.offset(tokens, i)) .. " " .. tostring(#Lexer.text(tokens, i))
      end
    end
    for _, span in ipairs(Highlight.spans(text, "teal")) do
      if span.kind ~= "function" and span.kind ~= "property" then
        got[#got + 1] = tostring(span.offset) .. " " .. tostring(span.length)
      end
    end
    assert(table.concat(got, "\n") == table.concat(want, "\n"), text .. ": " .. table.concat(got, ", ") .. " for " .. table.concat(want, ", "))
  end
end

local function test_json()
  check('{"a\\"b" : [[1, -2.5e3], "c", null], "d', "json", {
    'property:"a\\"b"', "number:1", "number:-2.5e3", 'string:"c"', "constant:null", 'string:"d' })
  check('{"open\n"next": true}', "json", { 'string:"open', 'property:"next"', "constant:true" })
end

local function test_sql()
  check("SELECT count(*), \"a -- b\" FROM t -- all\nWHERE x>=?1 AND y = 'it''s' /* z", "sql", {
    "keyword:SELECT", "function:count", "operator:*", "keyword:FROM", "comment:-- all", "keyword:WHERE", "operator:>=",
    "constant:?1", "keyword:AND", "operator:=", "string:'it'", "string:'s'", "comment:/* z" })
  check("create table t (id integer not null, x=-- y\n1)", "sql", {
    "keyword:create", "keyword:table", "type:integer", "keyword:not", "constant:null", "operator:=", "comment:-- y",
    "number:1" })
  check("select 1e-5, 0xFF, [select]", "sql", { "keyword:select", "number:1e-5", "number:0xFF" })
end

local function test_shell()
  check("if grep -q 'a b' x#y; then # yes\n  A=1 echo \"$A\n\" >out | wc; fi", "shell", {
    "keyword:if", "function:grep", "string:'a b'", "keyword:then", "comment:# yes", "property:A", "operator:=",
    "function:echo", "string:\"$A\n\"", "operator:>", "function:wc", "keyword:fi" })
  check("echo ${HOME}/x $1 $", "shell", { "function:echo", "property:${HOME}", "property:$1" })
  check("ls &>out x && rm {a,b} \\\r\n c", "shell", { "function:ls", "operator:&>", "function:rm" })
  check("echo $((1+2)) in; { pwd; }", "shell", { "function:echo", "function:pwd" })
  check("echo $(( (a+b) * $c || d )) x; A=$((1+2)) ls", "shell", {
    "function:echo", "property:$c", "property:A", "operator:=", "function:ls" })
  local named = Highlight.spans("for in in a", "shell")
  assert(#named == 2 and named[2].offset == 8)
  check("for in in in; do ls; done", "shell", { "keyword:for", "keyword:in", "keyword:do", "function:ls", "keyword:done" })
end

local function test_markdown()
  check("# Tea\n\n- a **b** and `c` in snake_case_x\n> [d](e) *f* 2 * 3", "markdown", {
    "mark:# ", "heading:Tea", "mark:-", "mark:**", "strong:b", "mark:**", "mark:`", "string:c", "mark:`", "mark:>", "mark:[", "link:d",
    "mark:](e)", "quote: ", "mark:*", "emphasis:f", "mark:*", "quote: 2 * 3" })
end

--- Marks beside each other are apart, and only a run as long as the one that opens closes.
local function test_markdown_marks_that_touch()
  check(">`a` >\n> > [a](b)", "markdown", {
    "mark:>", "mark:`", "string:a", "mark:`", "quote: >", "mark:> >", "mark:[", "link:a", "mark:](b)" })
  check(">quoted\n-x", "markdown", { "mark:>", "quote:quoted" })
  check("**a *b*** *a **b*** ***a** b*", "markdown", {
    "mark:**", "strong:a *b*", "mark:**", "mark:*", "emphasis:a **b**", "mark:*", "mark:***", "strong:a", "mark:**" })
  check("`a``b` *a **b** c* [x](y", "markdown", {
    "mark:`", "string:a``b", "mark:`", "mark:*", "emphasis:a **b** c", "mark:*" })
end

--- A sign after a space closes nothing, nor does an underscore in a word. A heading holds other parts, as a quote does.
local function test_markdown_signs_that_close()
  check("_a_b_ 5 *3 and 4 * 5", "markdown", { "mark:_", "emphasis:a_b", "mark:_" })
  check("*a\\* b* caf\u{E9}_au_ x", "markdown", { "mark:*", "emphasis:a\\* b", "mark:*" })
  check("# a `b`", "markdown", { "mark:# ", "heading:a ", "mark:`", "string:b", "mark:`" })
  check("```\nx\n```", "markdown", { "mark:```", "string:x\n", "mark:```" })
end

--- A code block is read as its own language, to its fence or to the end of the text.
local function test_markdown_code_blocks()
  check("```teal\nreturn 1\n```\n*a*\n~~~\nplain ```\n~~~\n```sh\nls", "markdown", {
    "mark:```teal", "keyword:return", "number:1", "mark:```", "mark:*", "emphasis:a", "mark:*", "mark:~~~", "string:plain ```\n",
    "mark:~~~", "mark:```sh", "function:ls" })
end

local function test_a_language_is_found_by_the_end_of_a_name()
  assert(Highlight.language("src/a.b/main.tl") == "teal")
  assert(Highlight.language("README.MD") == "markdown")
  assert(Highlight.language("sh") == "shell")
  assert(Highlight.language("a.png") == nil)
  assert(Highlight.language("dir.sql/file") == nil)
  assert(Highlight.language("") == nil)
end

--- A color ends with its line, so that nothing is left on where the text is cut.
local function test_terminal_colors_end_with_their_line()
  assert(Highlight.terminal("x = [[a\nb]]", "teal") ==
      "x \27[90m=\27[0m \27[32m[[a\27[0m\n\27[32mb]]\27[0m")
end
