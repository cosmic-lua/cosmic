--- Inline HTML templates: markup written where it is used, checked by the build as a `.tmpl` is.
---
---     local Markup = require("cosmic.template.html")
---     local row = Markup.html('<li class="{{.kind}}"><a href="/s/{{.id}}">{{.name}}</a></li>',
---       { kind = kind, id = id, name = name })
---     -- row is a cosmic.html SafeHtml
---
--- [`Markup.html`] takes an `html` template as a string literal and the value it reads, as dot, and returns a
--- [`cosmic.html`] `SafeHtml`. A build lowers the call as it lowers [`cosmic.template`]'s [`Template.text`]:
--- the literal becomes the Teal [`cosmic.template`] compiles it to, given the value, so
--- nothing reads a template when the program runs, and the checker types the value's fields as it types a `.tmpl`'s.
---
--- The template is checked as a file's is, with `{{use htmx}}` always on: each slot is escaped by where it lands in the
--- markup, a slot where no escaping is right (an unquoted value, an `on...` or `style` attribute, `hx-on*`,
--- a piece of an `hx-trigger`, a tag name) is refused with its line and column in the file, and a value of the wrong type for its
--- place (a `SafeHtml` in an attribute, a string in `hx-vals`) is a type error at the call. A `SafeHtml` in a text slot
--- is taken as it is, so one call's markup goes into another's, and an `{{if}}` inside a tag writes an attribute or
--- leaves it out (`<details{{if .open}} open{{end}}>`). The template has no header and no `{{define}}`, and it ends in
--- plain text.
---
--- A build refuses a call given anything but a string literal, since only a literal can be checked; called where no
--- build lowered it (a call of three or more arguments, or through a local alias), [`Markup.html`] raises.
--- [`Markup.fill`] is what a lowered call is given, and it vouches for the text of the function it is handed as
--- [`cosmic.html`]'s `trust` does: a review searches for it as for that.
---
--- It is a module apart from [`cosmic.template`], which the build's own template compiler is, so that compiler does not
--- reach [`cosmic.html`].
--- @public
--- @computes

local Html = require("cosmic.html")
-- What a lowered call's function requires. The build follows a module's requires as they are written, before it lowers
-- its templates, so this is what brings the escapers with every module that takes a template from this one.
local _ = require("cosmic.template.slots")

local record Markup
  --- What a parameter that takes an `html` template is declared as: the template, or the markup a build's lowering
  --- made of it ([`Markup.fill`]). A
  --- function whose first parameter is one, and whose second is the value the template reads (`data?: any`), takes a
  --- template as [`Markup.html`] does.
  type Source = string | Html.SafeHtml
end

--- Markup made from an `html` template and the value it is given, as dot and as `$`.
---
---     local tag = Markup.html('<span class="st {{.state}}">{{.name}}</span>', { state = "ok", name = "a < b" })
---     Html.raw(tag) -- '<span class="st ok">a &lt; b</span>'
--- @param src Markup.Source The template, a string literal
--- @param data? any The value the template reads; none where the template has no slot
--- @return Html.SafeHtml The markup
function Markup.html(src: Markup.Source, data?: any): Html.SafeHtml
  local _ = data
  if not src is string then return src end
  error("cosmic.template.html: Markup.html takes its template as a string literal, which the build turns into " ..
      "code; this one was not: " .. string.format("%q", src:sub(1, 60)), 2)
end

--- What a lowered call is given in place of its template: `render` given `data`, its text trusted as markup. `render`
--- is what [`cosmic.template`] made of an `html` template, every slot escaped for its place; given any other
--- function, this vouches for its text as [`Html.trust`] does.
--- @param render function The template, lowered
--- @param data T The value the template reads
--- @return Html.SafeHtml The markup
function Markup.fill<T>(render: function(d: T): string, data: T): Html.SafeHtml
  return Html.trust(render(data))
end

return Markup
