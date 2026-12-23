--- Typed templates, compiled to Teal. `compile` turns a template into the
--- source of a module that exports `render(d: Type): Result`; there is no
--- engine at run time, and everything a template promises is the type
--- checker's, about that source.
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
--- A name in a field path is a field of the record: a typo is a type
--- error, not an empty hole. The record's module is required for its types
--- alone, so a declaration file (`.d.tl`) may export it and its body does
--- not run, unless a stage reads it too. It must return the record type
--- itself, as a `.d.tl` or `local record M ... end return M` does: one that
--- returns a value is refused on the `{{type}}`'s line, saying so.
---
--- A stage is a function by import path, whose module the source generated
--- from a `.tmpl` requires (a file that gives [`Template.text`] a template
--- requires it itself); composing one template in another is a stage naming
--- its `render`. A stage returns exactly one value, wherever it stands:
--- one declared to return a fixed number of values above one is a type
--- error on the template's line, so a function that can fail (`nil,
--- reason`) is wrapped by the caller into a stage that returns a value.
--- A stage may take arguments after its name, each a string (`"%Y"`), a
--- number (`2`, `-1`, `0.5`) or a path with no stages (`.tz`, `$.lang`,
--- `$x.id`): `{{.when | site.fmt.date "%Y" .tz}}` is
--- `fmt.date(d.when, "%Y", d.tz)`, the piped value first, and the checker
--- holds each argument to the function's parameter.
--- An `{{if}}` or a `{{with}}` holds of a value that is filled
--- ([`Slots.filled`]): not `nil`, `false` or empty. `""`, a safe value of
--- [`cosmic.html`] that holds `""` (an empty `SafeHtml`) and a table with
--- no key are empty: an empty list or map, and a record with no field set
--- too, so `{{with .options}}` over a record of optional fields means "has
--- some field set". `0` is filled, as in Lua (Go's templates take it for
--- false), and so is [`Json.null`], a value, and a class instance
--- whose fields are all on its metatable is a table with no key, so
--- empty. So
--- `{{with .tools}}<tools>{{range .}}..{{end}}</tools>{{end}}` leaves the
--- section out when the list is empty, with no nil to stand for "none".
---
--- A file may end with `{{define name Type}} .. {{end}}`s, after its body
--- and outside every block: each is a template of its own in the same
--- file, given a record `Type` of the `{{type}}`'s module, written to
--- the same result (`SafeHtml`, or a string in `text` mode), and checked
--- as a whole template is, so it must end where it began. The module
--- exports it as `name` beside `render`, and a stage of the one word
--- `| name` calls it, in the body and in every define, itself too: so a
--- page and the rows and fragments it is made of are one file, and a tree
--- renders by a define that calls itself. Only blank text may stand
--- between and after the defines, and the newline after a define's
--- `{{define}}` is its text unless `-}}` drops it.
---
--- A value starts from dot, from `$` or from a variable. `range` and `with`
--- make dot the element or the value, so `$` is how a block reaches the
--- record `render` is given: `$` is that record everywhere, so
--- `{{range .items}}{{.name}} of {{$.title}}{{end}}` needs no copy of the
--- title in each item. A range may bind its element to a variable
--- (`{{range $x := .items}}`), or its index and its element
--- (`{{range $i, $x := .items}}`); the index is an `integer` counted from
--- 1, as `ipairs` counts. A variable is seen in the range's body and in
--- everything nested in it, `with` and other ranges included, so an
--- inner range reaches each enclosing element and index by its name:
--- `{{range $r := .rows}}{{range $c := $.cols}}{{$r.name}}/{{$c}}{{end}}{{end}}`.
--- It is not seen in the range's `{{else}}`, which runs when there is no
--- element, nor after its `{{end}}`. A variable used where it is not seen,
--- or misspelled, is refused with its line and column; one bound where a
--- variable of its name is already seen is refused too, so a name means
--- one value wherever it stands. A field after a variable is checked as
--- one after dot is. `with` binds no variable.
---
--- `{{-` drops the whitespace before an action (newlines too) and `-}}`
--- the whitespace after it; each needs a space inside it.
---
--- In `html` mode, which returns a [`cosmic.html`] `SafeHtml`, a value is
--- escaped by where it lands in the markup around it, which the compiler
--- follows with the tokenizer a browser uses. As text, a slot takes a
--- string, a number or a `SafeHtml` (strings are escaped, a `SafeHtml` is
--- taken as it is). In `<title>` and `<textarea>`, whose text is never
--- markup, and in text inside `<svg>`, `<math>` or `<select>`, where the
--- browser reads markup by other rules than those a `SafeHtml` was checked
--- by (in `<svg>`, an `<img onerror>` inside a `<title>` is a live
--- element), it takes a string or a number. In a quoted attribute value,
--- a slot takes a string, a number or a `SafeAttr`; in a quoted URL
--- attribute value (`href`, `src`, `action` and the like), a slot that
--- begins the value takes a string (checked by [`html.href`], which allows
--- a web or mail link or a relative reference and else returns
--- `about:invalid`) or a `SafeUrl`; a slot after literal text is one piece
--- of the URL (`href="/items/{{.id}}"`, `href="/s?q={{.q}}"`) and takes a
--- string, a number or a `SafeUrlPart`, escaped by [`html.url_part`] so
--- that it is a path segment, a query name or value or a fragment and
--- nothing else. The text before such a slot must fix where the URL goes:
--- begin with `/`, `.`, `?` or `#`, or with `http:`, `https:` or `mailto:`
--- and a path (a slot in a host is refused), or be a relative path that
--- reaches a `/`, `?` or `#` first (`href="java{{.x}}"` is refused); it
--- must not end in a dot segment or the start of a `%2e` (`.`, `%2e`, `%`
--- or `%2` alone in its segment: a value could make `..`, which a browser
--- climbs by: `/.{{.x}}` is refused, `/v1.{{.x}}` is not); it must not
--- hold an `&` before the first `?` or `#` (a browser reads `&sol;` as `/`
--- before it parses the URL: write `/` literally); and after a whole-URL
--- slot it needs a `?` or `#` in the text first. Another type is
--- a type error naming the template's line. Where there is no escaping to
--- be had the template is refused, with its line and column: after `<`, in
--- a tag or attribute name, in an unquoted value, in a comment, in an
--- `on...` or `style` attribute, in `hx-on*` or `hx-vars` (htmx runs them as script)
--- or the legacy `hx-ws` (a socket URL after `connect:`),
--- in `hx-vals`, `hx-headers`, `hx-request` (they are JSON that htmx may
--- run) or `hx-trigger` (its `[filter]` is script) unless the template says
--- `{{use htmx}}`, in `<script>` or `<style>`, and a few like them
--- (cosmic/template/markup.tl lists them). In a `<script>`, `nonce` and
--- `integrity` take a string as any attribute does, and `src` takes a
--- slot only as the whole value and only a [`html.SafeResourceUrl`]
--- (`<script src="{{.js}}" nonce="{{.nonce}}" defer></script>`), as does
--- the `href` of a `<link>`: only [`html.trust_resource_url`] makes one,
--- since no allowlist can say a script or a stylesheet is the program's,
--- so a `SafeUrl` from [`html.href`] does not stand in for it.
--- An `html` template must also end in plain text, since its
--- `SafeHtml` can go into another's text slot. `{{mode text}}` returns a
--- `string` and escapes nothing, for anything that is not HTML; a slot
--- there takes a string or a number.
---
--- `{{` always starts an action. To write it as text, write an action
--- that is one double-quoted string, as Go's templates do: its bytes are
--- literal text, so `{{"{{"}}` writes `{{` and `{{"{{.name}}"}}` writes
--- `{{.name}}`. `\"` and `\\` are its only escapes, it is on one line,
--- and it takes no stage and stands in no condition. It is text, not a
--- slot: `html` mode escapes nothing in it and reads it as markup, as it
--- does the text around it.
---
--- `{{use htmx}}`, in the header after `{{type}}` and in either order with
--- `{{mode}}`, reads the attributes of htmx, with or without a `data-`
--- prefix and in any case (the dialect's table is [`dialect/htmx.tl`], written
--- against htmx 2.0.11). `hx-get`, `hx-post`, `hx-put`, `hx-patch`,
--- `hx-delete`, `hx-push-url`, `hx-replace-url`, `sse-connect` and
--- `ws-connect` are URLs, a slot as in `href` (a whole one, or a part after
--- literal text); but a string given whole must be a same-origin reference
--- ([`html.local_href`]: no scheme, no `//host`, else `about:invalid`) and
--- only a `SafeUrl` can name another origin, since htmx swaps the URL's
--- response into the page. `hx-vals`, `hx-headers` and `hx-request` take a
--- [`html.SafeJson`] as the whole value (`hx-vals='{{.vals}}'`), entity
--- escaped for either quote, with nothing before or after the slot: JSON
--- text cannot begin with the `js:` that makes htmx run it. A selector
--- attribute (`hx-target`, `hx-select`, `hx-select-oob`, `hx-include`,
--- `hx-indicator`, `hx-disabled-elt`, `hx-sync`, `hx-swap-oob`
--- and `hx-target-*` of the response-targets extension) takes a slot
--- inside an identifier after `#` or `.` (`hx-target="#row-{{.id}}"`) or
--- inside a quoted string (`[data-id='{{.id}}']`), a
--- string or a number escaped by [`html.escape_css_attr`]; or as the whole
--- value, a [`html.SafeSelector`], which only [`html.trust_selector`]
--- makes. A slot anywhere else in a selector is refused, as is one in a
--- string after a `,`, a `:`, an `&` or a newline in it: htmx cuts a selector
--- at the first two without reading its strings. Write one as a CSS escape
--- (`[data-ref='user\3a {{.id}}']`). `hx-trigger` takes a
--- [`html.SafeTrigger`] as the whole value, which
--- [`Htmx.trigger`] makes of event names and modifiers. `hx-swap`, `hx-ext`, `hx-disable`, `hx-boost` and `hx-params`
--- take no slot: their values change what htmx does for a whole subtree, so
--- they are the author's text. Other `hx-*` attributes (`hx-confirm`,
--- `hx-prompt`, ...) are plain attributes. A dialect is a name in the
--- header, never inferred from the attributes in the text. [`Template.compile`]
--- takes a registry of other dialects as its `options`.
---
--- Other attributes that frameworks read as code (`x-on:`, `@click`,
--- `ng-*`) are not recognised; a slot in any attribute whose name begins
--- with `on` is refused (a literal `onclick="..."` compiles), and so is a
--- slot in `hx-on*`, `hx-vars` and `hx-ws`, with or without `{{use
--- htmx}}` and a `data-` prefix, and in `hx-vals`, `hx-headers`,
--- `hx-request` and `hx-trigger` without `{{use htmx}}`.
---
--- `{{range}}` and `{{with}}` take one `{{else}}` but no `{{else if}}`:
--- nest an `{{if}}`. A range's `{{else}}` runs when the list has no first
--- element, and dot there is what it is outside the range; the list is
--- read once. `{{if .items}}` is false of an empty list too, as above.
---
--- Line N of the template is line N of the source, so a type error reads
--- as `page.tmpl:12: ...`.
---
--- Slots in `<script>`, `<style>`, and `on...` and `style` attributes stay
--- refused: they are what a JavaScript and a CSS escaper with a type of
--- its own would earn, not a gap a stopgap here would close.

local Failure = require("cosmic.failure")
local codegen = require("cosmic.template.codegen")
local context = require("cosmic.template.context")
local dialect = require("cosmic.template.dialect")
local parse = require("cosmic.template.parse")
local types = require("cosmic.template.types")

-- What the code of a lowered call asks an `{{if}}` of: the file of the call does not name it, so its closure must have it by
-- this module.
local _ = require("cosmic.template.slots")

local record Template
  --- The attribute vocabulary of a dialect, as data: see
  --- [`cosmic/template/dialect/htmx.tl`] for one.
  type Dialect = types.Def

  --- What `compile` may be given beyond the template.
  record Options
    --- The dialects `{{use name}}` may name, in place of the built-in ones
    --- (`htmx`): each is the data [`dialect/htmx.tl`] holds. The built-in ones where absent.
    dialects: {string: Template.Dialect}?
  end

  --- A template filled from the value it reads, as a lowered call makes it ([`Template.fill`]): its `text`.
  record Filled
    --- The text the template made.
    text: string
  end

  --- What a parameter that takes a template is declared as: the template, or what a build lowered it to. A function
  --- whose first parameter is one, and whose second is the value the template reads, takes a template as
  --- [`Template.text`] does: a build checks a string literal given to it against the value.
  type Source = string | Filled
end

--- Compiles a template to the source of a Teal module that exports
--- `render`, requiring [`cosmic.html`] and [`cosmic.template.slots`] in an `html` template (in a `text` one the second alone, where
--- it has an `{{if}}` or a `{{with}}`), the record's module (for its types alone, unless a stage reads it), and each stage's.
--- @param src string The template source
--- @param name string The template's name (its file), which heads each reason
--- @param options? Template.Options Dialects other than the built-in ones
--- @return string|nil The module source, with line N the template's line N
--- @return Failure The reason, as `name:line:col: ...`, when the template is refused
function Template.compile(src: string, name: string, options?: Template.Options): (string) | (nil, Failure)
  local registry = if options ~= nil and options.dialects ~= nil then options.dialects else dialect.registry end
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

--- Text made from a template and the value it is given, as dot: `Template.text("{{.n}} files over 1 MB", { n = #big })`.
--- The template is a `text` one with no header and no `{{define}}`, written as a string literal where the call stands:
--- a build lowers the call ([`Template.inline`]) to one given what [`Template.fill`] makes of it and the value, which
--- the checker types from `data`, so a field the value does not have is a type error at the call, as it is in a
--- `.tmpl`. Called where nothing lowered it (a template that is no literal, or a chunk no build read), it gives `src`
--- as it is where `src` has no `{{`, and raises otherwise. A build follows the `require`s a file is written with, so the
--- file requires the module of each stage of the template: with `local _ = require("site.fmt")`, where nothing else
--- reads it.
--- @param src Template.Source The template, a string literal
--- @param data? any The value the template reads, as dot and as `$`; none where the template has no slot
--- @return string The text
function Template.text(src: Template.Source, data?: any): string
  local _ = data
  if src is Template.Filled then return src.text end
  if src:find("{{", 1, true) == nil then return src end
  error("cosmic.template: Template.text takes its template as a string literal, which the build turns into code; " ..
      "this one was not: " .. string.format("%q", src:sub(1, 60)), 2)
end

--- What a lowered call that takes a template is given in place of its template: `render` given `data`. The checker
--- types `render`'s parameter from `data`, which is how a template's fields are checked; the lowering puts the
--- function where the template was, so the call keeps its lines.
--- @param render function The template, lowered
--- @param data T The value the template reads
--- @return Template.Filled The text
--- @entry the call a lowered template becomes
function Template.fill<T>(render: function(d: T): string, data: T): Template.Filled
  return { text = render(data) }
end

--- The source of a function literal, `function(d): string ... end`, that makes what `src`, a template given to
--- [`Template.text`] (`mode` `text`, the default) or [`cosmic.template.html`]'s `html` (`mode` `html`), makes of its
--- dot, with line N of the template on line N of the source. An `html` template is checked as a `.tmpl` is, its slots placed by the
--- markup around them, with the attributes of htmx read.
--- @param src string The template
--- @param name string What its reasons are headed with: the file and the line of the call
--- @param mode? string `text` or `html`
--- @param modules? {string: boolean} The modules a stage may name, where not any: those the call's file requires
--- @return string|nil The function literal
--- @return Failure The reason, as `name:line:col: ...`, when the template is refused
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
