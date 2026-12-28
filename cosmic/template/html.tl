--- Inline HTML templates: markup written where it is used, checked by the build as a `.tmpl` is.
---
---     local Markup = require("cosmic.template.html")
---     local row = Markup.html('<li class="{{.kind}}"><a href="/s/{{.id}}">{{.name}}</a></li>',
---       { kind = kind, id = id, name = name })
---     -- row is a cosmic.html SafeHtml
---
--- [`Markup.html`] takes an `html` template as a string literal and the value it reads as dot, and returns a
--- [`cosmic.html`] `SafeHtml`. A build lowers the call as it lowers [`cosmic.template`]'s [`Template.text`]. The
--- literal becomes the Teal code that [`cosmic.template`] compiles it to, given the value. Nothing reads a template
--- when the program runs, and the checker types the value's fields as it types a `.tmpl`'s.
---
--- The template is checked as a file's is, with `{{use htmx}}` always on. Each slot is escaped for where it lands in
--- the markup. A slot where no escaping is right (an unquoted value, an `on...` or `style` attribute, `hx-on*`, a
--- piece of an `hx-trigger`, or a tag name) is refused with its line and column in the file. A value of the wrong
--- type for its place (a `SafeHtml` in an attribute, or a string in `hx-vals`) is a type error at the call. A
--- `SafeHtml` in a text slot is taken as it is, so one call's markup goes into another's. An `{{if}}` inside a tag
--- writes an attribute or leaves it out (`<details{{if .open}} open{{end}}>`). The template has no header and no
--- `{{define}}`, and it ends in plain text.
---
--- A build refuses a call given anything but a string literal, because only a literal can be checked. If
--- [`Markup.html`] is called where no build lowered it (with three or more arguments, or through a local alias), it
--- raises. [`Markup.fill`] is what a lowered call is given. It vouches for the text of the function it is handed, as
--- [`cosmic.html`]'s `trust` does, so a review searches for [`Markup.fill`] as it does for `trust`.
---
--- This module is separate from [`cosmic.template`], which is the build's own template compiler, so that compiler
--- does not reach [`cosmic.html`].
--- @public
--- @computes

local Html = require("cosmic.html")
-- What a lowered call's function requires. The build follows a module's requires as they are written, before it lowers
-- its templates, so this is what brings the escapers with every module that takes a template from this one.
local _ = require("cosmic.template.slots")

local record Markup
  --- The type for a parameter that takes an `html` template: either the template string, or the markup a build's
  --- lowering made from it ([`Markup.fill`]). A function whose first parameter has this type and whose second is the
  --- value the template reads (`data?: any`) takes a template as [`Markup.html`] does.
  type Source = string | Html.SafeHtml
end

--- Returns markup made from an `html` template and the value it is given, as dot and as `$`.
---
---     local tag = Markup.html('<span class="st {{.state}}">{{.name}}</span>', { state = "ok", name = "a < b" })
---     Html.raw(tag) -- '<span class="st ok">a &lt; b</span>'
---
--- `src` is the template, as a string literal. `data` is the value the template reads. Omit `data` when the template
--- has no slot.
function Markup.html(src: Markup.Source, data?: any): Html.SafeHtml
  local _ = data
  if not src is string then return src end
  error("cosmic.template.html: Markup.html takes its template as a string literal, which the build turns into " ..
      "code; this one was not: " .. string.format("%q", src:sub(1, 60)), 2)
end

--- Calls `render` with `data` and trusts the returned text as markup. A lowered call receives this function in place
--- of its template. [`cosmic.template`] makes `render` from an `html` template, with every slot escaped for its
--- place. Given any other function, this function vouches for its text as [`Html.trust`] does.
function Markup.fill<T>(render: function(d: T): string, data: T): Html.SafeHtml
  return Html.trust(render(data))
end

return Markup
