--- Helpers called by code that [`cosmic.template`] generates: [`Slots.filled`] for `{{if}}` conditions, and for
--- `html` templates one function for each place a slot can appear. Each slot function takes the types allowed in that
--- place and returns the value escaped for it. Private to generated code (any module with a template).
---
--- Each function returns a plain string that joins the template's literal text in the page's pieces. Only the
--- finished page becomes a [`Html.SafeHtml`]: a safe value for each slot would be two allocations for a string that
--- is only read back. A program escapes with [`cosmic.html`], whose types say what a string has been escaped for.
--- @public
--- @computes

local type raw_html = require("internal.cosmic.html")
local raw = require("internal.cosmic.html")

local record Slots
  --- Element content: text escaped, or a `SafeHtml` as it is.
  text: function(v: string | number | raw_html.SafeHtml): string
  --- Text that takes no markup (`<title>`, `<textarea>`, `<svg>`): escaped.
  plain: function(v: string | number): string
  --- A quoted attribute value: text escaped, or a `SafeAttr` as it is.
  attr: function(v: string | number | raw_html.SafeAttr): string
  --- A whole URL: a string through [`Html.href`]'s allowlist, or a `SafeUrl`.
  url: function(v: string | raw_html.SafeUrl): string
  --- A whole URL: a string that is a same-origin reference
  --- ([`Html.local_href`]), or a `SafeUrl`.
  local_url: function(v: string | raw_html.SafeUrl): string
  --- A piece of a URL, percent-escaped as [`Html.url_part`] writes it.
  url_part: function(v: string | number | raw_html.SafeUrlPart): string
  --- An identifier, or part of a CSS string, in a selector
  --- ([`Html.escape_css_attr`]).
  css: function(v: string | number): string
  --- The whole of a JSON attribute.
  json: function(v: raw_html.SafeJson): string
  --- The whole `src` of a script or `href` of a link.
  resource_url: function(v: raw_html.SafeResourceUrl): string
  --- The whole of a selector attribute.
  selector: function(v: raw_html.SafeSelector): string
  --- The whole of an `hx-trigger`.
  trigger: function(v: raw_html.SafeTrigger): string
  --- Returns whether `{{if}}` or `{{with}}` holds for `v`, in a `text` template too. Returns false for `nil`,
  --- `false`, `""`, a safe value of [`cosmic.html`] that holds `""`, or a table with no key (an empty list or map, or
  --- a record with no field set). Returns true for anything else, including `0`.
  filled: function(v: any): boolean
end

--- What a stage's function returned, held to one value.
--- @entry the code [`cosmic.template`] writes for a stage
function Slots.one<T>(v: T): T
  return v
end

--- A value a condition found to be there, without its nil.
function Slots.sure<T>(v: T?): T
  return (must(v))
end

Slots.text = raw.slot_text
Slots.plain = raw.slot_plain
Slots.attr = raw.slot_attr
Slots.url = raw.slot_url
Slots.local_url = raw.slot_local_url
Slots.url_part = raw.slot_url_part
Slots.css = raw.slot_css
Slots.json = raw.slot_json
Slots.resource_url = raw.slot_resource_url
Slots.selector = raw.slot_selector
Slots.trigger = raw.slot_trigger
Slots.filled = raw.filled

return Slots
