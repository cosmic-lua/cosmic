--- A `.tmpl` file is a module the build makes ([`internal.build.derivation`]): its
--- import path is its path's, a refusal and a type error name the file's
--- own line, and an edit to it makes the module again. Each test writes a
--- small project into the temporary directory and compiles it with
--- [`importer.compile`], as the build does for any project.

-- The project is built with the checker, which holds it to no ceiling: the Teal that [`cosmic.template`] writes is the
-- new grammar's, and the guarantee these tests hold, that a slot of the wrong safe type is refused, is the checker's.
local Fs = require("cosmic.fs")
local Html = require("cosmic.html")
local Slots = require("cosmic.template.slots")
local GrammarMode = require("internal.build.grammar_mode")
local Test = require("cosmic.test")
local importer = require("internal.build.importer")
local work = require("internal.build.work")
local profile_page = require("test.profile_page")
local sample = require("test.profile_page_sample")

-- Its builds word hints of the store's catalog and examples.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, store_text = true }

local DATA <const> = [[
local html = require("cosmic.html")
local record data
  record Page
    title: string
    h: html.SafeHtml
    url: string
  end
end
return data
]]

--- Writes `files` (paths to text) under `root`.
local function write(root: string, files: {string: string})
  for name, text in pairs(files) do
    local dir = name:match("^(.*)/[^/]*$")
    if dir ~= nil then
      assert(Fs.mkdirs(root .. "/" .. dir))
    end
    assert(Fs.write(root .. "/" .. name, text))
  end
end

--- Stages and compiles the project at `root`: the Lua of each module by
--- import path, or nil and what refused.
local function compile(root: string): {string: string}?, string
  local handle, open_trouble = work.open(root)
  if handle == nil then
    return nil, open_trouble
  end
  local staged, stage_trouble = work.stage(handle, { own = false })
  if staged == nil then
    local _, _ = work.close(handle)
    return nil, stage_trouble
  end
  local result, trouble = importer.compile(handle, GrammarMode.tool("template-build-test"), false)
  local _, _ = work.close(handle)
  if result == nil then
    return nil, trouble
  end
  -- The new checker goes on past a module it refuses, to name them all.
  if #result.refused > 0 then
    return nil, table.concat(result.refused, "\n")
  end
  local lua: mut {string: string} = {}
  for _, m in ipairs(result.modules) do
    local code = m.lua
    if code ~= nil then lua[m.path] = code end
  end
  return lua, ""
end

--- Writes `files` to the fresh project `case` of `tmp` and compiles it.
local function project(tmp: string, case: string, files: {string: string}): {string: string}?, string
  local root = tmp .. "/" .. case
  assert(Fs.mkdirs(root))
  write(root, files)
  return compile(root)
end

--- `value` as generated code's `require` answers it, which has no one type.
local function untyped(value: any): any
  return value
end

-- TODO: once a `load` environment can hold a module and a function together without `any` (or a test can hand
-- `require` the real [`cosmic.html`] another way), [`load_module`] returns it typed and loses its `any_use`.

--- The module `path` of `lua`, run against the real [`cosmic.html`].
--- Each module it loads is set in `loaded`, when given.
local function load_module(lua: {string: string}, path: string, loaded?: mut {string: any}): any
  local held: mut {string: any} = loaded or {}
  local function req(name: string): any
    if name == "cosmic.html" then
      return untyped(Html)
    elseif name == "cosmic.template.slots" then
      return untyped(Slots)
    end
    if held[name] == nil then
      local env: mut {string: any} = setmetatable({}, { __index = _G }) -- checked: setmetatable_call, unchecked_binding
      env.require = req -- checked: map_field
      local chunk = assert(load(assert(lua[name], "no module " .. name), "=" .. name, "t", env))
      held[name] = chunk()
    end
    return held[name]
  end
  return req(path)
end

local record Page title?: string h?: Html.SafeHtml url?: string end

local record Loaded
  render: function(Page): any
end

--- What an HTML template exports: its `render` returns markup.
local record Markup
  render: function(Page): Html.SafeHtml
end

--- What module `path` of `lua` renders `page` to.
local function rendered(lua: {string: string}, path: string, page: Page): string
  local mod = load_module(lua, path)
  assert(mod is Markup, path .. " exports no render") -- checked: is_on_record
  return Html.raw(mod.render(page))
end

local HEAD <const> = "{{type Page from data}}\n"

local function test_a_template_and_its_data_build_and_render(tmp: string)
  local lua, trouble = project(tmp, "ok", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. '<h1>{{.title}}</h1>{{.h}}<a href="{{.url}}">x</a>\n' })
  assert(lua ~= nil, trouble)
  local out = rendered(lua, "page", { title = "a<b", h = Html.trust("<i>"), url = "/x" })
  assert(out == '\n<h1>a&lt;b</h1><i><a href="/x">x</a>\n', out)
  -- A URL in a quoted value is written as it reads, with only its `&` an entity.
  local absolute = rendered(lua, "page", { title = "", h = Html.trust(""), url = "https://example.com/a.jpg?w=1&h=2" })
  assert(absolute == '\n<h1></h1><a href="https://example.com/a.jpg?w=1&amp;h=2">x</a>\n', absolute)
end

local function test_a_slot_of_the_wrong_safe_type_is_an_error_on_the_templates_line(tmp: string)
  local lua, trouble = project(tmp, "wrong", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. "<p>fine</p>\n<a href=\"{{.h}}\">x</a>\n" })
  assert(lua == nil, "built a SafeHtml into a URL")
  assert(trouble:find("page.tmpl:3:", 1, true), trouble)
  assert(trouble:find("SafeHtml", 1, true), trouble)
  assert(not trouble:find("page.tl", 1, true), trouble)
end

local function test_a_template_refused_names_its_line_and_column(tmp: string)
  local lua, trouble = project(tmp, "syntax", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. "<a href={{.url}}>x</a>\n" })
  assert(lua == nil, "built an unquoted slot")
  assert(trouble:find("page.tmpl:2:9:", 1, true), trouble)
end

local function test_an_init_template_is_its_directory_and_a_sibling_is_a_member(tmp: string)
  local lua, trouble = project(tmp, "dirs", {
    ["pages/data.tl"] = DATA,
    ["pages/init.tmpl"] = "{{type Page from pages.data}}{{mode text}}index {{.title}}",
    ["pages/home.tmpl"] = "{{type Page from pages.data}}{{mode text}}home {{.title}}",
    ["main.tl"] = 'local index = require("pages")\nlocal function used(): string\n  return type(index)\nend\nreturn used\n',
  })
  assert(lua ~= nil, trouble)
  local mod = load_module(lua, "pages")
  assert(mod is Loaded, "pages exports no render") -- checked: is_on_record
  assert(mod.render({ title = "t" }) == "index t")
  local home = load_module(lua, "pages.home")
  assert(home is Loaded, "pages.home exports no render") -- checked: is_on_record
  assert(home.render({ title = "t" }) == "home t")
end

local function test_a_template_beside_an_init_template_is_private_to_its_directory(tmp: string)
  local lua, trouble = project(tmp, "private", {
    ["pages/data.tl"] = DATA,
    ["pages/init.tmpl"] = "{{type Page from pages.data}}{{mode text}}index",
    ["pages/home.tmpl"] = "{{type Page from pages.data}}{{mode text}}home",
    ["main.tl"] = 'local home = require("pages.home")\nlocal function used(): string\n  return type(home)\nend\nreturn used\n',
  })
  assert(lua == nil, "required a member of a closed directory")
  assert(trouble:find("pages.home is private to pages/", 1, true), trouble)
end

local function test_a_template_and_a_teal_file_at_one_import_path_are_refused(tmp: string)
  local lua, trouble = project(tmp, "twice", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. "x", ["page.tl"] = "return {}\n" })
  assert(lua == nil, "built two files at one import path")
  assert(trouble:find("page.tmpl", 1, true) and trouble:find("page.tl", 1, true) and
      trouble:find("import path 'page'", 1, true), trouble)
  local dir, dir_trouble = project(tmp, "twice-dir", { ["data.tl"] = DATA,
    ["pages/init.tmpl"] = HEAD .. "x", ["pages.tl"] = "return {}\n" })
  assert(dir == nil and dir_trouble:find("import path 'pages'", 1, true) ~= nil, tostring(dir_trouble))
end

local function test_editing_a_template_makes_its_module_again(tmp: string)
  local root = tmp .. "/edit"
  assert(Fs.mkdirs(root))
  write(root, { ["data.tl"] = DATA, ["page.tmpl"] = "{{type Page from data}}{{mode text}}one {{.title}}" })
  local first, first_trouble = compile(root)
  assert(first ~= nil, first_trouble)
  local once = load_module(first, "page")
  assert(once is Loaded and once.render({ title = "t" }) == "one t") -- checked: is_on_record
  write(root, { ["page.tmpl"] = "{{type Page from data}}{{mode text}}two {{.title}}!" })
  local second, second_trouble = compile(root)
  assert(second ~= nil, second_trouble)
  local mod = load_module(second, "page")
  assert(mod is Loaded) -- checked: is_on_record
  assert(mod.render({ title = "t" }) == "two t!", tostring(mod.render({ title = "t" })))
  write(root, { ["page.tmpl"] = "{{type Page from data}}{{mode text}}{{.nope}}" })
  local third, third_trouble = compile(root)
  assert(third == nil and third_trouble:find("page.tmpl:1:", 1, true) ~= nil, tostring(third_trouble))
end

--- What the checker said about the field a template's slot reads, built
--- from nothing: a project with nothing cached.
local function test_a_cold_build_names_the_slot_not_the_declaration(tmp: string)
  local lua, trouble = project(tmp, "cold", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. "ok\n<p>{{.h}}</p><a href=\"{{.h}}\">x</a>\n" })
  assert(lua == nil, "built a SafeHtml into a URL")
  assert(trouble:find("page.tmpl:3:", 1, true), trouble)
  assert(not trouble:find("data.tl", 1, true), trouble)
end

local function test_a_template_of_the_tree_is_a_module_the_tree_requires()
  local out = Html.raw(profile_page.render(sample.profile("Ada <3", "javascript:alert(1)")))
  assert(out:find("<h1>Ada &lt;3</h1>", 1, true), out)
  assert(out:find('"about:invalid"', 1, true), out)
  assert(out:find('"/home"', 1, true), out)
  assert(not out:find("javascript", 1, true), out)
end

local function test_a_template_whose_data_is_a_type_module_builds_and_renders(tmp: string)
  local lua, trouble = project(tmp, "declared", {
    ["types.tl"] = "local record types\n  record Page\n    title: string\n  end\nend\nreturn types\n",
    ["page.tmpl"] = "{{type Page from types}}{{mode text}}{{.title}}" })
  assert(lua ~= nil, trouble)
  local mod = load_module(lua, "page")
  assert(mod is Loaded and mod.render({ title = "t" }) == "t") -- checked: is_on_record
end

local function test_a_data_module_is_not_loaded_for_its_type_alone(tmp: string)
  local lua, trouble = project(tmp, "effects", {
    ["data.tl"] = "local record data\n  record Page\n    title: string\n  end\nend\n" ..
      "local function load_effect()\n  error(\"data was loaded\")\nend\nload_effect()\nreturn data\n",
    ["page.tmpl"] = "{{type Page from data}}{{mode text}}{{.title}}" })
  assert(lua ~= nil, trouble)
  local loaded: {string: any} = {}
  local mod = load_module(lua, "page", loaded) -- checked: not_assignable
  assert(mod is Loaded and mod.render({ title = "t" }) == "t") -- checked: is_on_record
  assert(loaded.data == nil) -- checked: map_field
end

local function test_a_data_module_a_stage_reads_is_required_once_as_a_value(tmp: string)
  local lua, trouble = project(tmp, "both", {
    ["data.tl"] = "local record data\n  record Page\n    title: string\n  end\n" ..
      "  shout: function(s: string): string\nend\nfunction data.shout(s: string): string\n" ..
      "  return s:upper()\nend\nreturn data\n",
    ["page.tmpl"] = "{{type Page from data}}{{mode text}}{{.title | data.shout}}" })
  assert(lua ~= nil, trouble)
  local _, requires = lua.page:gsub('require%("data"%)', "") -- checked: map_field
  assert(requires == 1, lua.page) -- checked: map_field
  local mod = load_module(lua, "page")
  assert(mod is Loaded and mod.render({ title = "t" }) == "T") -- checked: is_on_record
end

local function test_a_module_named_like_the_helpers_parameter_or_type_is_renamed(tmp: string)
  for _, name in ipairs({ "x", "T" }) do
    local lua, trouble = project(tmp, "helper-" .. name, {
      [name .. ".tl"] = "local record m\n  record Page\n    title: string\n  end\n" ..
        "  up: function(s: string): string\nend\nfunction m.up(s: string): string\n" ..
        "  return s:upper()\nend\nreturn m\n",
      ["page.tmpl"] = "{{type Page from " .. name .. "}}{{mode text}}{{.title | " .. name .. ".up}}" })
    assert(lua ~= nil, name .. ": " .. trouble)
    local mod = load_module(lua, "page")
    assert(mod is Loaded and mod.render({ title = "t" }) == "T", name) -- checked: is_on_record
  end
end

--- The record's module is required for its type alone, so it is never loaded and its value is never used as a type: a module
--- that returns a value of its record builds.
local function test_a_records_module_that_returns_a_value_builds_when_only_its_type_is_read(tmp: string)
  local built_lua, built_trouble = project(tmp, "value-type-only", {
    ["data.tl"] = "local record Data\n  record Page\n    title: string\n  end\nend\n" ..
      "local data: Data = {}\nreturn data\n",
    ["page.tmpl"] = HEAD .. "<p>{{.title}}</p>" })
  assert(built_lua ~= nil, built_trouble)
  assert(rendered(built_lua, "page", { title = "t" }) == "\n<p>t</p>")
end

--- A data module that returns a function is refused: it declares no type for the record to be read from.
local function test_a_records_module_that_returns_a_function_of_it_is_refused(tmp: string)
  local lua, trouble = project(tmp, "value-function", {
    ["data.tl"] = "local record data\n  record Page\n    title: string\n  end\nend\n" ..
      "return function(p: data.Page): string\n  return p.title\nend\n",
    ["page.tmpl"] = "{{type Page from data}}{{mode text}}{{.title}}" })
  assert(lua == nil, "built a record's module that returns a function")
  -- the module returns no declaration, which the checker says on the `{{type}}`'s line
  assert(trouble:find("page.tmpl:1:", 1, true) ~= nil and trouble:find("(member_missing)", 1, true) ~= nil, trouble)
end

--- Blank lines before the `{{type}}` keep line N of the template line N
--- of the module: a slot's error names its own line.
local function test_blank_lines_before_the_type_keep_each_line(tmp: string)
  local slot, slot_trouble = project(tmp, "blank-slot", { ["data.tl"] = DATA,
    ["page.tmpl"] = "\n\n{{type Page from data}}{{mode text}}\n{{.nope}}" })
  assert(slot == nil and slot_trouble:match("\npage%.tmpl:4:%d+: ") ~= nil, tostring(slot_trouble))
  local lua, trouble = project(tmp, "blank-ok", { ["data.tl"] = DATA,
    ["page.tmpl"] = "\n\n{{type Page from data}}{{mode text}}\n{{.title}}" })
  assert(lua ~= nil, trouble)
  local mod = load_module(lua, "page")
  assert(mod is Loaded and mod.render({ title = "t" }) == "\nt", tostring(mod is Loaded and mod.render({ title = "t" }))) -- checked: is_on_record*2, or_mix
end

--- A stage that reads the record's module requires it as a value, whose
--- type names the record's types: a module that returns a value of its
--- record builds then.
local function test_a_records_module_that_returns_a_value_builds_when_a_stage_reads_it(tmp: string)
  local lua, trouble = project(tmp, "value-read", {
    ["data.tl"] = "local record Data\n  record Page\n    title: string\n  end\n" ..
      "  shout: function(s: string): string\nend\n" ..
      "local data: Data = { shout = function(s: string): string return s:upper() end }\n" ..
      "return data\n",
    ["page.tmpl"] = "{{type Page from data}}{{mode text}}{{.title | data.shout}}" })
  assert(lua ~= nil, trouble)
  local mod = load_module(lua, "page")
  assert(mod is Loaded and mod.render({ title = "t" }) == "T") -- checked: is_on_record
end

--- The checker builds a template and holds the guarantee: the Teal [`cosmic.template`] writes for it is the new grammar's,
--- which a project is held to with no ceiling.
local function test_a_template_builds_and_is_held_to_its_slots_by_the_checker(tmp: string)
  local lua, trouble = project(tmp, "new-ok", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. '<h1>{{.title}}</h1>{{.h}}<a href="{{.url}}">x</a>\n' })
  assert(lua ~= nil, trouble)
  assert(assert(lua["page"]):find("render", 1, true) ~= nil, "the module has no render")
  -- a SafeHtml into a URL is refused on the template's own line, in the checker's words, with no pin to raise
  local wrong, wrong_trouble = project(tmp, "new-wrong", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. "<p>fine</p>\n<a href=\"{{.h}}\">x</a>\n" })
  assert(wrong == nil, "built a SafeHtml into a URL")
  assert(wrong_trouble:find("page.tmpl:3:", 1, true) ~= nil and wrong_trouble:find("SafeHtml", 1, true) ~= nil and
      wrong_trouble:find("(not_assignable)", 1, true) ~= nil, tostring(wrong_trouble))
  assert(wrong_trouble:find("pinned", 1, true) == nil and wrong_trouble:find("page.tl", 1, true) == nil, wrong_trouble)
  -- a condition on a string holds when it is not empty: a plain string, list or record is a condition too, and the
  -- checker refuses none
  local text, text_trouble = project(tmp, "new-condition", { ["data.tl"] = DATA,
    ["page.tmpl"] = HEAD .. "{{if .title}}t{{end}}{{with .url}}{{.}}{{end}}\n" })
  assert(text ~= nil, text_trouble)
end
