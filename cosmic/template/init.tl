--- Typed templates, compiled to Teal. `compile` turns a template into the source of a module that exports
--- `render(d: Type): Result`. There is no engine at run time: every guarantee a template makes is checked by the type
--- checker on that generated source.
---
---     local Template = require("cosmic.template")
---     local source = assert(Template.compile("{{type Page from site.page}}\n<p>{{.title}}</p>\n", "page.tmpl"))
---     -- Teal source: `render(d: page.Page): html.SafeHtml`, with line 2 of
---     -- the module being line 2 of the template
---
--- A template (every action is `{{ ... }}`, all else is literal text):
---
---     {{type Page from site.page}}      the record the template is given,
---                                       exported as `Page` by `site.page`
---     {{mode text}}                     optional, next: `html` is the default
---     {{use htmx}}                      optional, beside `mode`: read the attributes of htmx
---     <h1>{{.title}}</h1>               a value: fields from dot, `.` for dot
---     {{$.title}}  {{$}}                fields from `$`, the record itself
---     {{.when | site.fmt.date}}         then each stage `| module.path.func`
---     {{.when | site.fmt.date "%Y" .tz}}  a stage's arguments, after the piped value
---     {{if .admin}}..{{else if .user}}..{{else}}..{{end}}
---     {{range .items}}<li>{{.name}}</li>{{end}}   dot is each element
---     {{range .items}}..{{else}}none{{end}}       `none` when there is no element
---     {{range $x := .items}}{{$x.name}}{{end}}    `$x` is each element, as dot is
---     {{range $i, $x := .items}}{{$i}}{{end}}     `$i` its index: 1, 2, ...
---     {{with .owner}}{{.name}}{{else}}nobody{{end}}  dot is the value, if filled
---     {{"{{"}}                          literal text: writes {{
---     {{.row | row}}                    a stage of one name: the {{define}} below
---     {{define row Row}}<li>{{.name}}</li>{{end}}  after the body: a template of
---                                       `Row`, from the same module, of its own
---
--- A name in a field path is a field of the record: a typo is a type error, not an empty hole. The record's module is
--- required for its types alone. A declaration file (`.d.tl`) may export the record, and the module's body does not
--- run unless a stage reads it too. The module must return the record type itself, as a `.d.tl` or
--- `local record M ... end return M` does. A module that returns a value is refused on the `{{type}}` line.
---
--- A stage names a function by its import path. The source generated from a `.tmpl` requires the stage's module,
--- while a file that passes a template to [`Template.text`] requires that module itself. To compose one template
--- inside another, use a stage that names its `render`. A stage must return exactly one value, wherever it stands. A
--- function declared to return a fixed number of values above one is a type error on the template's line. Wrap a
--- function that can fail (`nil, reason`) into a stage that returns one value. A stage may take arguments after its
--- name: a string (`"%Y"`), a number (`2`, `-1`, `0.5`), or a path with no stages (`.tz`, `$.lang`, `$x.id`). The
--- piped value comes first, so `{{.when | site.fmt.date "%Y" .tz}}` becomes `fmt.date(d.when, "%Y", d.tz)`. The
--- checker checks each argument against the function's parameter.
---
--- An `{{if}}` or `{{with}}` succeeds when its value is filled ([`Slots.filled`]): not `nil`, `false`, or empty.
--- Empty values are `""`, an empty [`cosmic.html`] safe value (such as a `SafeHtml` holding `""`), and a table with
--- no keys. That includes an empty list, an empty map, and a record with no fields set, so `{{with .options}}` over a
--- record of optional fields checks whether any field is set. `0` is filled, as in Lua (Go's templates treat it as
--- false), and [`Json.null`] is filled too because it is a value. A class instance whose fields all live on its
--- metatable has no keys on the table itself, so it is empty. Because an empty list is empty,
--- `{{with .tools}}<tools>{{range .}}..{{end}}</tools>{{end}}` leaves the section out when the list is empty, with no
--- nil to stand for "none".
---
--- A file may end with `{{define name Type}} .. {{end}}` blocks, after its body and outside every block. Each define
--- is a template of its own in the same file. It takes a record `Type` from the `{{type}}` module, returns the same
--- result (`SafeHtml`, or a string in `text` mode), and is checked as a whole template, so it must end where it
--- began. The module exports each define as `name` beside `render`. A one-word stage `| name` calls it from the body
--- or from any define, including itself. This keeps a page and its rows or fragments in one file, and lets a
--- recursive define render a tree. Only blank text may stand between and after the defines. The newline after a
--- define's `{{define}}` is part of its text unless `-}}` drops it.
---
--- A value starts from dot, from `$`, or from a variable. `range` and `with` rebind dot to the element or value,
--- while `$` always refers to the record given to `render`. Because of that,
--- `{{range .items}}{{.name}} of {{$.title}}{{end}}` needs no copy of the title in each item. A range may bind its
--- element to a variable (`{{range $x := .items}}`), or its index and element (`{{range $i, $x := .items}}`). The
--- index is an `integer` counted from 1, as `ipairs` counts. A variable is in scope in the range's body and in
--- everything nested inside it, including `with` and inner ranges. An inner range can reach each enclosing element
--- and index by name: `{{range $r := .rows}}{{range $c := $.cols}}{{$r.name}}/{{$c}}{{end}}{{end}}`. The variable is
--- not in scope in the range's `{{else}}` (which runs when there is no element) or after its `{{end}}`. A variable
--- used out of scope or misspelled is refused with its line and column. Binding a variable whose name is already in
--- scope is refused too, so each name means one value wherever it stands. A field after a variable is checked like a
--- field after dot. `with` binds no variable.
---
--- `{{-` drops the whitespace before an action (newlines too) and `-}}` drops the whitespace after it. Each needs a
--- space inside it.
---
--- In `html` mode, which returns a [`cosmic.html`] `SafeHtml`, each value is escaped for where it lands in the
--- markup. The compiler tracks the markup with the same tokenizer a browser uses.
---
--- - As text, a slot takes a string, a number, or a `SafeHtml`. Strings are escaped, and a `SafeHtml` is taken as it
---   is.
--- - In `<title>` and `<textarea>` (whose text is never markup), and in text inside `<svg>`, `<math>`, or `<select>`
---   (where the browser reads markup by other rules than those a `SafeHtml` was checked by: in `<svg>`, an
---   `<img onerror>` inside a `<title>` is a live element), a slot takes a string or a number.
--- - In a quoted attribute value, a slot takes a string, a number, or a `SafeAttr`.
--- - In a quoted URL attribute value (`href`, `src`, `action`, and the like), a slot at the start of the value takes
---   a `SafeUrl` or a string. A string is checked by [`html.href`], which allows a web or mail link or a relative
---   reference and otherwise returns `about:invalid`.
--- - A slot after literal text in a URL attribute is one piece of the URL (`href="/items/{{.id}}"`,
---   `href="/s?q={{.q}}"`). It takes a string, a number, or a `SafeUrlPart`, escaped by [`html.url_part`] so that it
---   is a path segment, a query name or value, or a fragment and nothing else.
---
--- Another type is a type error naming the template's line.
---
--- The literal text before a partial-URL slot must meet these rules:
---
--- - It must fix where the URL goes. It must begin with `/`, `.`, `?`, or `#`, or with `http:`, `https:`, or
---   `mailto:` and a path (a slot in a host is refused), or be a relative path that reaches a `/`, `?`, or `#` first
---   (`href="java{{.x}}"` is refused).
--- - It must not end in a dot segment or the start of a `%2e` (`.`, `%2e`, `%`, or `%2` alone in its segment).
---   Otherwise a value could make `..`, which a browser climbs by (`/.{{.x}}` is refused, `/v1.{{.x}}` is not).
--- - It must not hold an `&` before the first `?` or `#`, because a browser reads `&sol;` as `/` before it parses the
---   URL. Write `/` literally.
--- - After a whole-URL slot, the text must contain a `?` or `#` first.
---
--- Where no escaping is possible, the template is refused with its line and column:
---
--- - after `<`, in a tag or attribute name, in an unquoted value, or in a comment
--- - in an `on...` or `style` attribute, or in `<script>` or `<style>`
--- - in `hx-on*` or `hx-vars` (htmx runs them as script), or in the legacy `hx-ws` (a socket URL after `connect:`)
--- - in `hx-vals`, `hx-headers`, `hx-request` (JSON that htmx may run), or `hx-trigger` (its `[filter]` is script),
---   unless the template says `{{use htmx}}`
--- - a few similar positions listed in cosmic/template/markup.tl
---
--- In a `<script>`, `nonce` and `integrity` take a string as any attribute does. Its `src` attribute, and the `href`
--- of a `<link>`, take a slot only as the whole value and only a [`html.SafeResourceUrl`]
--- (`<script src="{{.js}}" nonce="{{.nonce}}" defer></script>`). Only [`html.trust_resource_url`] makes one, because
--- no allowlist can say a script or a stylesheet is the program's. A `SafeUrl` from [`html.href`] does not stand in
--- for it.
---
--- An `html` template must also end in plain text, because its `SafeHtml` can go into another template's text slot.
--- `{{mode text}}` is for anything that is not HTML: it returns a `string`, escapes nothing, and takes a string or a
--- number in each slot.
---
--- `{{` always starts an action. To write `{{` as text, put a single double-quoted string in an action, as Go's
--- templates do. Its bytes are literal text: `{{"{{"}}` writes `{{` and `{{"{{.name}}"}}` writes `{{.name}}`. Its
--- only escapes are `\"` and `\\`. It must stay on one line, takes no stage, and cannot stand in a condition. It is
--- text, not a slot. `html` mode escapes nothing in it and reads it as markup, like the text around it.
---
--- `{{use htmx}}` enables the htmx dialect ([`dialect/htmx.tl`], written against htmx 2.0.11). Put it in the header
--- after `{{type}}`, in either order with `{{mode}}`. It matches htmx attributes in any case, with or without a
--- `data-` prefix.
---
--- - URL attributes (`hx-get`, `hx-post`, `hx-put`, `hx-patch`, `hx-delete`, `hx-push-url`, `hx-replace-url`,
---   `sse-connect`, `ws-connect`) take a slot like `href`, either as the whole value or after literal text. A plain
---   string given as the whole value must be a same-origin reference ([`html.local_href`]: no scheme and no `//host`,
---   else `about:invalid`). Only a `SafeUrl` can name another origin, because htmx swaps the URL's response into the
---   page.
--- - `hx-vals`, `hx-headers` and `hx-request` take a [`html.SafeJson`] as the whole value (`hx-vals='{{.vals}}'`),
---   with nothing before or after the slot. The value is entity-escaped for either quote. JSON text cannot start with
---   the `js:` prefix that makes htmx run it.
--- - Selector attributes (`hx-target`, `hx-select`, `hx-select-oob`, `hx-include`, `hx-indicator`, `hx-disabled-elt`,
---   `hx-sync`, `hx-swap-oob` and `hx-target-*` of the response-targets extension) take a [`html.SafeSelector`] as
---   the whole value, which only [`html.trust_selector`] makes. They also take a string or number slot inside an
---   identifier after `#` or `.` (`hx-target="#row-{{.id}}"`) or inside a quoted string (`[data-id='{{.id}}']`),
---   escaped by [`html.escape_css_attr`]. A slot anywhere else in a selector is refused. A slot inside a quoted
---   string after `,`, `:`, `&` or a newline is also refused, because htmx cuts a selector at `,` and `:` without
---   reading its strings. Write those characters as CSS escapes (`[data-ref='user\3a {{.id}}']`).
--- - `hx-trigger` takes a [`html.SafeTrigger`] as the whole value, which [`Htmx.trigger`] makes from event names and
---   modifiers.
--- - `hx-swap`, `hx-ext`, `hx-disable`, `hx-boost` and `hx-params` take no slot. Their values change what htmx does
---   for a whole subtree, so they are the author's text.
--- - Other `hx-*` attributes (`hx-confirm`, `hx-prompt`, ...) are plain attributes.
---
--- A dialect must be named in the header and is never inferred from attributes in the text. [`Template.compile`]
--- takes a registry of other dialects as its `options`.
---
--- Other attributes that frameworks read as code (`x-on:`, `@click`, `ng-*`) are not recognized. A slot is refused in
--- any attribute whose name begins with `on`, though a literal `onclick="..."` compiles. A slot is also refused in
--- `hx-on*`, `hx-vars` and `hx-ws` (with or without `{{use htmx}}` and a `data-` prefix), and in `hx-vals`,
--- `hx-headers`, `hx-request` and `hx-trigger` without `{{use htmx}}`.
---
--- `{{range}}` and `{{with}}` take one `{{else}}` and no `{{else if}}`. Nest an `{{if}}` instead. A range's
--- `{{else}}` runs when the list has no first element, with dot set to its value outside the range. The list is read
--- once. `{{if .items}}` is also false for an empty list, as above.
---
--- Line N of the template is line N of the source, so a type error reads as `page.tmpl:12: ...`.
---
--- Slots in `<script>`, `<style>`, and `on...` and `style` attributes stay refused. Supporting them requires
--- dedicated JavaScript and CSS escapers with their own types, not a stopgap here.

local Failure = require("cosmic.failure")
local codegen = require("cosmic.template.codegen")
local context = require("cosmic.template.context")
local dialect = require("cosmic.template.dialect")
local parse = require("cosmic.template.parse")
local types = require("cosmic.template.types")

-- The code of a lowered call tests each `{{if}}` with the slots module. The caller's file does not require that
-- module, so requiring it here keeps it in the closure.
local _ = require("cosmic.template.slots")

local record Template
  --- The attribute vocabulary of a dialect, as data: see
  --- [`cosmic/template/dialect/htmx.tl`] for one.
  type Dialect = types.Def

  --- Options for `compile` beyond the template.
  record Options
    --- Dialects that `{{use name}}` can name instead of the built-in ones (`htmx`). Each entry has the shape in
    --- [`dialect/htmx.tl`]. Defaults to the built-in dialects when absent.
    dialects: {string: Template.Dialect}?
  end

  --- A template filled from its data by a lowered call ([`Template.fill`]), holding its `text`.
  record Filled
    --- The text the template made.
    text: string
  end

  --- Parameter type for a template: either the template string or what the build lowered it to. A function with this
  --- type as its first parameter and the data value as its second takes a template like [`Template.text`] does. The
  --- build checks a string literal passed to it against that data value.
  type Source = string | Filled
end

--- Compiles `src` to the source of a Teal module that exports `render`. An `html` template requires [`cosmic.html`]
--- and [`cosmic.template.slots`]. A `text` template requires [`cosmic.template.slots`] only when it uses `{{if}}` or
--- `{{with}}`. The generated module also requires the record's module (for types only, unless a stage uses it) and
--- each stage's module. `name` is the template's file name and prefixes each failure message. `opts` supplies
--- dialects other than the built-in ones. Returns the module source with line N matching line N of the template, or
--- nil and a failure formatted as `name:line:col: ...` when the template is refused.
function Template.compile(src: string, name: string, opts?: Template.Options): (string) | (nil, Failure)
  local registry = if opts ~= nil and opts.dialects ~= nil then opts.dialects else dialect.registry end
  local template, why = parse.parse(src, name, registry)
  if template == nil then
    return nil, why
  end
  local attributes, conflict = dialect.resolve(template.dialects, registry)
  if attributes == nil then
    return nil, Failure.at(conflict.message, template.line, 1, name)
  end
  local placed, reason = context.annotate(template, name, attributes)
  if not placed then
    local refused = assert(reason, "a refused template says why")
    return nil, refused
  end
  return codegen.generate(template)
end

--- Returns text rendered from `src` and `data` (bound as dot and `$`):
--- `Template.text("{{.n}} files over 1 MB", { n = #big })`. Omit `data` when the template has no slot. `src` must be
--- a `text` template with no header and no `{{define}}`, written as a string literal at the call site. The build
--- lowers the call ([`Template.inline`]) through [`Template.fill`], so the checker types the template from `data` and
--- reports missing fields at the call just like a `.tmpl` file. If the call was not lowered (a non-literal template,
--- or a chunk the build did not process), this function returns `src` unchanged when `src` has no `{{`, and raises
--- otherwise. Because the build follows the file's `require`s, the file must require each stage's module (for example
--- with `local _ = require("site.fmt")` when nothing else uses it).
function Template.text(src: Template.Source, data?: any): string
  local _ = data
  if src is Template.Filled then return src.text end
  if src:find("{{", 1, true) == nil then return src end
  error("cosmic.template: Template.text takes its template as a string literal, which the build turns into code; " ..
      "this one was not: " .. string.format("%q", src:sub(1, 60)), 2)
end

--- Calls `render` with `data` and wraps the result for a lowered template call. The checker types `render`'s
--- parameter from `data` to check the template's fields. Lowering places `render` where the template literal was, so
--- the call keeps its line numbers.
--- @entry the call a lowered template becomes
function Template.fill<T>(render: function(d: T): string, data: T): Template.Filled
  return { text = render(data) }
end

--- Compiles an inline template `src` to a function literal (`function(d): string ... end`) with line N of the
--- template on line N of the source. `mode` is `text` (the default, for [`Template.text`]) or `html` (for
--- [`cosmic.template.html`]'s `html`). An `html` template is checked like a `.tmpl` file, with slots escaped for the
--- surrounding markup and htmx attributes enabled. `name` prefixes each failure message with the caller's file and
--- line. When `modules` is given, stages may name only those modules (the ones the caller's file requires); when
--- omitted, any module is allowed. Returns the function literal, or nil and a failure formatted as
--- `name:line:col: ...` when the template is refused.
function Template.inline(src: string, name: string, mode?: string, modules?: {string: boolean}): (string) | (nil, Failure)
  local template, why = parse.inline(src, name, mode, modules)
  if template == nil then
    return nil, why
  end
  if template.mode == "html" then
    local attributes, conflict = dialect.resolve(template.dialects, dialect.registry)
    if attributes == nil then
      return nil, Failure.at(conflict.message, 1, 1, name)
    end
    local placed, reason = context.annotate(template, name, attributes)
    if not placed then
      return nil, (assert(reason, "a refused template says why"))
    end
  end
  return codegen.inline(template)
end

return Template
