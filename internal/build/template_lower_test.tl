--- A [`Template.text`] of a literal is lowered before the checker reads the module ([`internal.build.template_lower`]): checked as
--- a lone file is, against the declarations the tool carries, a template's field is checked against the value it is
--- given, a template the compiler refuses is a syntax error at its literal, and every place keeps the line and column
--- it has in the text written.
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Pipeline = require("internal.build.pipeline")
local TemplateLower = require("internal.build.template_lower")
local standalone = require("internal.build.standalone")
-- The modules the snippets below require: the store carries their stubs for a test that names them.
local type Bench = require("cosmic.bench")
local type _ = require("cosmic.html")
local type _ = require("cosmic.shape")
local Markup = require("cosmic.template.html")
local type _ = require("cosmic.template")
local type _ = require("cosmic.template.html")
local type _ = require("cosmic.template.slots")

--- What `text` checked alone as `t.tl` makes.
local function checked(text: string): Pipeline.Alone
  local options, why = Pipeline.alone()
  return Pipeline.checked_alone("t.tl", text, (assert(options, why)))
end

--- What the Lua of `code` returns when it runs, in an environment of the standard library.
local function loaded(code: string): any...
  local none: {string: string} = {}
  local chunk, why = standalone.loaded_with("t.tl", code, none)
  return assert(chunk, why)()
end

--- What the Lua of `made` returns when it runs.
local function run(made: Pipeline.Alone): any...
  return loaded((assert(made.code, table.concat(made.lines, "\n"))))
end

local HEAD <const> = 'local Template = require("cosmic.template")\n'

local function test_a_template_literal_reads_the_fields_of_the_value_it_is_given()
  local made = checked(HEAD .. 'local items = { { name = "a", size = 3 }, { name = "b", size = 5 } }\n' ..
      'return Template.text("{{.n}} kinds:{{range .items}} {{.name}}={{.size}}{{end}}{{if .big}} (big){{end}}", ' ..
      '{ n = #items, items = items, big = true })\n')
  local got = run(made)
  assert(got == "2 kinds: a=3 b=5 (big)", tostring(got))
end

--- Literal text and slots are joined 16 slots at a time, so a template takes any number of them.
local function test_a_template_of_many_slots_gives_each_in_its_order()
  local got = run(checked(HEAD .. "return Template.text([[" .. ("{{.a}}{{.b}},"):rep(20) .. "\n" ..
      ("{{.b}}{{.a}}"):rep(150) .. "]], { a = \"x\", b = 7 })\n"))
  assert(got == ("x7,"):rep(20) .. "\n" .. ("7x"):rep(150), tostring(got))
end

local function test_a_field_the_value_has_not_got_is_a_type_error_at_the_literal()
  local made = checked(HEAD .. 'local items = { { name = "a" } }\n' ..
      'return Template.text("{{range .items}}{{.nme}}{{end}}", { items = items }) .. tostring(1)\n')
  assert(made.code == nil)
  local told = table.concat(made.lines, "\n")
  -- Line 3, at the literal's first byte: the column of the text written, not of what the lowering wrote.
  assert(told:find("t.tl:3:22: ", 1, true) ~= nil and told:find("nearest `name`", 1, true) ~= nil, told)
end

local function test_a_place_after_a_template_on_its_line_keeps_its_column()
  local made = checked(HEAD .. 'local s = Template.text("{{.a}}", { a = "x" }) local n: integer = "no"\nreturn s .. n\n')
  local told = table.concat(made.lines, "\n")
  assert(told:find("t.tl:2:67: ", 1, true) ~= nil, told)
end

--- A line with a template and a call of [`Shape.record_of`] is changed twice before the checker reads it: a place after both
--- is the file's, an error's, one its words name and one a project's refusal names.
local function test_a_place_after_a_template_and_a_completed_call_keeps_its_column()
  local line = 'local s = Template.text("{{.a}}", { a = "x" }) local I = Shape.record_of("Item") ' ..
    'local n: integer = "no" local n = 2 local p = package'
  local function column(piece: string): string
    return tostring((assert(line:find(piece, 1, true))))
  end
  local made = checked(HEAD .. 'local Shape = require("cosmic.shape")\nlocal record Item\n  name: string\nend\n' .. line ..
      "\nreturn s, I, n, p\n")
  local told = table.concat(made.lines, "\n")
  for _, wanted in ipairs({ "t.tl:6:" .. column('"no"') .. ": ",
      "t.tl:6:" .. column("n = 2") .. ": variable `n` shadows the variable `n` declared at 6:" .. column("n: integer") .. " ",
      "t.tl:6:" .. column("package") .. ": `package` holds" }) do
    assert(told:find(wanted, 1, true) ~= nil, wanted .. "\n" .. told)
  end
end

local function test_a_call_refused_after_a_template_is_told_at_its_column()
  local line = 'local s = Template.text("{{.a}}", { a = "x" }) local I = Shape.record_of("Missing")'
  local made = checked(HEAD .. 'local Shape = require("cosmic.shape")\n' .. line .. "\nreturn s, I\n")
  local wanted = "t.tl:3:" .. tostring((assert(line:find("Shape.record_of", 1, true)))) .. ": Shape.record_of(\"Missing\"): "
  local told = table.concat(made.lines, "\n")
  assert(made.code == nil and told:find(wanted, 1, true) ~= nil and told:find("(call_not_completed): name a record", 1, true) ~= nil,
    wanted .. "\n" .. told)
end

local function test_a_literal_alone_is_its_text_and_a_slot_in_it_is_refused()
  local plain = checked(HEAD .. 'return Template.text("3 files")\n')
  local got = run(plain)
  assert(got == "3 files", tostring(got))
  local slot = checked(HEAD .. 'return Template.text("{{.n}} files")\n')
  local told = table.concat(slot.lines, "\n")
  assert(slot.code == nil and told:find("t.tl:2:22: ", 1, true) ~= nil and told:find("slots and no data", 1, true) ~= nil,
    told)
end

local function test_a_template_the_compiler_refuses_is_a_syntax_error_at_its_literal()
  local made = checked(HEAD .. 'return Template.text("{{if .x}}", { x = 1 })\n')
  local told = table.concat(made.lines, "\n")
  assert(made.code == nil and told:find("t.tl:2:23: ", 1, true) ~= nil and told:find("template_refused", 1, true) ~= nil,
    told)
  local header = checked(HEAD .. 'return Template.text("{{type P from m}}", {})\n')
  assert(table.concat(header.lines, "\n"):find("has no {{type}}", 1, true) ~= nil, table.concat(header.lines, "\n"))
end

local function test_a_template_that_is_no_literal_is_left_and_raises_when_it_runs()
  local made = checked(HEAD .. 'local src = "{{.a}}"\nreturn pcall(Template.text, src, { a = 1 })\n')
  local ok, why = run(made)
  assert(ok == false and tostring(why):find("as a string literal", 1, true) ~= nil, tostring(why))
end

local function test_a_long_literal_keeps_each_line_of_the_template_on_its_own()
  local made = checked(HEAD .. 'return Template.text([[\n{{.a}}\n{{range .xs}}{{.}}{{end}}\n{{.b}}]], ' ..
      '{ a = 1, xs = { "p", "q" }, b = "z" })\n')
  local text = run(made)
  assert(text == "1\npq\nz", tostring(text))
  -- The lines after the literal are where they were.
  local after = checked(HEAD .. 'local s = Template.text([[\n{{.a}}\n{{.a}}]], { a = 1 })\nlocal n: integer = "no"\n' ..
      'return s .. n\n')
  assert(table.concat(after.lines, "\n"):find("t.tl:5:20: ", 1, true) ~= nil, table.concat(after.lines, "\n"))
end

local function test_a_quoted_literal_whose_lines_are_not_the_templates_keeps_the_lines_after_it()
  local made = checked(HEAD .. 'local s = Template.text("{{.a}}\\n{{.a}}\\\n{{.a}}", { a = 1 })\nlocal n: integer = "no"\n' ..
      'return s .. n\n')
  local told = table.concat(made.lines, "\n")
  assert(told:find("t.tl:4:20: ", 1, true) ~= nil, told)
end

local function test_a_template_module_bound_inside_a_function_is_lowered_there()
  local made = checked('local function f(): string\n  local Template = require("cosmic.template")\n' ..
      '  return Template.text("{{.a}}!", { a = "x" })\nend\nreturn f()\n')
  local got = run(made)
  assert(got == "x!", tostring(got))
end

local function test_a_function_takes_a_template_where_its_first_parameter_is_declared_a_source()
  local text = 'local T = require("cosmic.template")\nlocal M = {}\n' ..
    'function M.say(text: T.Source, data?: any) end\n' ..
    'function M.plain(text: string, data?: any) end\n' ..
    'function M.more(text: T.Source, data?: any, n?: integer) end\n' ..
    'function M.needs(text: T.Source, data: any) end\nreturn M\n'
  local chunk = Parser.parse(Lexer.lex(text, "m.tl"), "m.tl", "tl").chunk
  local takers = TemplateLower.takers("m", chunk)
  assert(takers["say"] == "text" and takers["plain"] == nil and takers["more"] == nil and
      takers["needs"] == nil)
  -- A function of another record is no field of the module, whatever its name.
  local other = 'local T = require("cosmic.template")\nlocal M = {}\nlocal H = {}\n' ..
    'function H.say(text: T.Source, data?: any) end\nfunction M.say(text: string, data?: any) end\nreturn M\n'
  assert(next(TemplateLower.takers("m", Parser.parse(Lexer.lex(other, "m.tl"), "m.tl", "tl").chunk)) == nil)
  -- The module of templates names its own record.
  local own = 'local record Template type Source = string end\n' ..
    'function Template.text(src: Template.Source, data?: any): string return "" end\nreturn Template\n'
  local of_own = TemplateLower.takers("cosmic.template", Parser.parse(Lexer.lex(own, "t.tl"), "t.tl", "tl").chunk)
  assert(of_own["text"] == "text")
end

local function test_a_function_takes_an_html_template_where_its_first_parameter_is_an_html_source()
  local text = 'local T = require("cosmic.template.html")\nlocal M = {}\n' ..
    'function M.mark(text: T.Source, data?: any) end\nreturn M\n'
  local takers = TemplateLower.takers("m", Parser.parse(Lexer.lex(text, "m.tl"), "m.tl", "tl").chunk)
  assert(takers["mark"] == "html", tostring(takers["mark"]))
end

local HTML_HEAD <const> = 'local Template = require("cosmic.template.html")\nlocal Html = require("cosmic.html")\n'

local function test_an_html_template_escapes_each_slot_by_its_place()
  local made = checked(HTML_HEAD .. 'local m = Template.html(\'<a class="{{.kind}}" href="{{.url}}">{{.title}}</a>\', ' ..
      '{ kind = "x\\"y", url = "javascript:alert(1)", title = "<b>&" })\nreturn Html.raw(m)\n')
  local got = run(made)
  assert(got == '<a class="x&quot;y" href="about:invalid">&lt;b&gt;&amp;</a>', tostring(got))
end

local function test_an_html_template_takes_safe_html_in_text_as_it_is()
  local made = checked(HTML_HEAD .. 'local inner = Template.html("<b>{{.}}</b>", "1 < 2")\n' ..
      'local outer = Template.html("<p>{{.inner}}{{if .open}} more{{end}}</p>", { inner = inner, open = true })\n' ..
      'return Html.raw(outer)\n')
  local got = run(made)
  assert(got == "<p><b>1 &lt; 2</b> more</p>", tostring(got))
end

local function test_an_html_template_writes_an_attribute_by_a_condition_in_its_tag()
  local made = checked(HTML_HEAD ..
      'local m = Template.html(\'<details class="code"{{if .open}} open{{end}}{{if .oob}} hx-swap-oob="outerHTML"{{end}}>' ..
      '</details>\', { open = true, oob = false })\nreturn Html.raw(m)\n')
  local got = run(made)
  assert(got == '<details class="code" open></details>', tostring(got))
end

local function test_an_html_template_reads_htmx_attributes()
  local made = checked(HTML_HEAD ..
      'local m = Template.html(\'<b hx-get="/s/{{.id}}" hx-target="#t-{{.id}}">x</b>\', { id = "a b" })\n' ..
      'return Html.raw(m)\n')
  local got = run(made)
  assert(got == '<b hx-get="/s/a%20b" hx-target="#t-a\\20 b">x</b>', tostring(got))
end

local function test_an_html_template_with_no_slot_is_lowered_too()
  local made = checked(HTML_HEAD .. 'return Html.raw(Template.html("<hr>"))\n')
  local got = run(made)
  assert(got == "<hr>", tostring(got))
end

local function test_an_html_template_refuses_a_slot_where_no_escaping_is_right()
  for _, bad in ipairs({ '<a href={{.u}}>x</a>', '<b onclick="{{.u}}">x</b>', '<b hx-on:click="{{.u}}">x</b>',
      '<b style="{{.u}}">x</b>', '<{{.u}}>' }) do
    local made = checked(HTML_HEAD .. 'return Html.raw(Template.html(\'' .. bad .. '\', { u = "x" }))\n')
    assert(made.code == nil, bad)
    local told = table.concat(made.lines, "\n")
    assert(told:find("t.tl:3:", 1, true) ~= nil, bad .. ": " .. told)
  end
end

local function test_an_html_template_of_a_wrong_type_for_its_place_is_a_type_error()
  -- A plain SafeHtml is no attribute value.
  local made = checked(HTML_HEAD .. 'local h = Html.escape("x")\n' ..
      'return Html.raw(Template.html(\'<b title="{{.h}}">x</b>\', { h = h }))\n')
  assert(made.code == nil)
  local told = table.concat(made.lines, "\n")
  assert(told:find("t.tl:4:", 1, true) ~= nil, told)
end

local function test_an_html_template_makes_no_escaper_and_no_safe_value_of_its_own()
  local made = checked(HTML_HEAD .. 'return Html.raw(Template.html("<b title=\'{{.a}}\'>{{.b}}{{.a}}</b>", { a = "x", b = "y" }))\n')
  local code = assert(made.code)
  assert(run(made) == "<b title='x'>yx</b>")
  -- One function, the template's; the escapers are the core's, and only the whole is made markup.
  local _, functions = code:gsub("function", "")
  assert(functions == 1, code)
  assert(not code:find("escape", 1, true) and not code:find("raw_attr", 1, true), code)
  -- The call reaches `fill` by the name it is made on.
  assert(code:find("Template.html(Template.fill(function", 1, true), code)
end

local function test_a_condition_makes_no_function_either()
  local made = checked(HTML_HEAD .. 'local a: string? = "x"\nreturn Html.raw(Template.html("{{if .a}}<b>{{.a}}</b>{{end}}", { a = a }))\n')
  local code = assert(made.code, table.concat(made.lines, "\n"))
  local _, functions = code:gsub("function", "")
  assert(functions == 1, code)
end

local function test_a_lowered_call_on_no_name_requires_the_module_of_fill()
  local made = checked('local Html = require("cosmic.html")\n' ..
      'return Html.raw((require("cosmic.template.html")).html("<b>{{.}}</b>", "<"))\n')
  assert(run(made) == "<b>&lt;</b>")
  assert(assert(made.code):find('require("cosmic.template.html").fill(', 1, true), made.code)
end

local function test_a_template_names_nothing_that_shadows_a_local_where_it_stands()
  local made = checked(HTML_HEAD .. 'local function f(parts: {string}, d: string, v: integer, html: string): string\n' ..
      '  local s1 = v\n  local p = Template.html(\'<b title="{{.d}}" hx-get="/x/{{.v}}">{{range .parts}}{{.}}{{end}}{{if .html}}!{{end}}</b>\', ' ..
      '{ d = d, v = s1, parts = parts, html = html })\n  return Html.raw(p)\nend\nreturn f({ "a", "<" }, "t", 2, "h")\n')
  local got = run(made)
  assert(got == '<b title="t" hx-get="/x/2">a&lt;!</b>', tostring(got))
end

local function test_an_html_template_given_no_literal_is_refused()
  local made = checked(HTML_HEAD .. 'local src = "<b>{{.}}</b>"\nreturn Html.raw(Template.html(src, "x"))\n')
  assert(made.code == nil)
  local told = table.concat(made.lines, "\n")
  assert(told:find("t.tl:4:", 1, true) ~= nil and told:find("string literal", 1, true) ~= nil, told)
end

--- A row of a list, as a page writes one for each item: three slots, in an attribute, a URL and text.
local function bench_an_inline_html_row_of_three_slots(b: Bench.B)
  for _ = 1, b.n do
    local _ = Markup.html('<li class="{{.kind}}"><a href="/s/{{.id}}">{{.name}}</a></li>',
      { kind = "ok", id = "a1", name = "Some name" })
  end
end
