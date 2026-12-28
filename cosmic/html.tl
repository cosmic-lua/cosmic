--- Text made safe for HTML, as values the type checker will not let a
--- plain string stand in for.
---
--- - [`Html.SafeHtml`] is markup for element content, made by
---   [`Html.escape`] (text, escaped) or [`Html.trust`] (markup you vouch
---   for), and joined by [`Html.concat`].
--- - [`Html.SafeAttr`] is a value for an attribute, made by
---   [`Html.escape_attr`] or [`Html.trust_attr`].
--- - [`Html.SafeUrl`] is a URL for an attribute such as `href`, made by
---   [`Html.href`] (from data, through an allowlist) or [`Html.trust_url`].
---   It is not escaped for an attribute: the page does that where it
---   puts the URL in one.
--- - [`Html.SafeResourceUrl`] is a URL the page loads and runs or styles
---   itself by (a `<script>`'s `src`, a `<link>`'s `href`), made only by
---   [`Html.trust_resource_url`]: no allowlist can say that a script is the
---   program's, so a [`Html.SafeUrl`] from data does not stand in for one.
--- - [`Html.SafeUrlPart`] is percent-escaped text for a URL after literal
---   text (a path segment or a query), made by [`Html.url_part`] or
---   [`Html.url_query`].
--- - [`Html.SafeJson`] is JSON text for an attribute such as `hx-vals`,
---   made by [`Html.json`] or [`Html.json_text`]. It has no unchecked door.
--- - [`Html.SafeSelector`] is a whole CSS selector the program wrote, for an
---   attribute such as `hx-target`, made by [`Html.trust_selector`].
--- - [`Html.SafeTrigger`] is an `hx-trigger`, made by
---   [`cosmic.web.htmx`]'s `trigger`. It has no unchecked door.
--- - [`Html.raw`], [`Html.raw_attr`], [`Html.raw_url`],
---   [`Html.raw_resource_url`], [`Html.raw_url_part`], [`Html.raw_json`],
---   [`Html.raw_selector`] and [`Html.raw_trigger`] are the way back to the
---   string.
---
---     local item = Html.escape("Fish & Chips")
---     local row = Html.concat({ Html.trust("<li>"), item, Html.trust("</li>") })
---     local markup = Html.raw(row) -- "<li>Fish &amp; Chips</li>"
---
--- All the types are opaque. A table literal, a string, or one safe type in another's place is a type error. Only
--- this module creates values, through its escaping and `trust` functions, which a review can search for. There is no
--- `__concat` and no `__tostring`, so a safe value reaches a string only through its `raw` function above. The type
--- system stops forged and accidental values, not deliberate ones: a cast (`x as Html.SafeHtml`) defeats it, as it
--- does anywhere.
---
--- The escapers are for UTF-8 documents. [`cosmic.html.tree`] reads HTML, and [`cosmic.html.markdown`] writes it as
--- Markdown.
--- @computes

-- The raw module behind every function here lives under the reserved `internal.cosmic.` namespace. See
-- cosmic/store.tl for why this indirection exists.
local type raw_html = require("internal.cosmic.html")

-- The raw JSON reader and writer, not [`cosmic.json`]: that module's types
-- reach [`cosmic.stream`], which every template that imports this module
-- would then load to type-check.

local Failure = require("cosmic.failure")
local Url = require("cosmic.url")
local raw = require("internal.cosmic.html")
local json = require("internal.cosmic.json")

local record Html
  --- Markup that can go in element content as it is. Opaque: a value
  --- is made by [`Html.escape`], [`Html.trust`] or [`Html.concat`].
  type SafeHtml = raw_html.SafeHtml

  --- A value that can go inside a quoted attribute value. Opaque: a
  --- value is made by [`Html.escape_attr`] or [`Html.trust_attr`].
  type SafeAttr = raw_html.SafeAttr

  --- A URL that can go in an `href` or `src`. Opaque: a value is made
  --- by [`Html.href`] or [`Html.trust_url`]. Its text is a URL, not
  --- attribute-escaped.
  type SafeUrl = raw_html.SafeUrl

  --- A URL of a script or stylesheet the page loads. Opaque: a value is
  --- made by [`Html.trust_resource_url`] alone. Its text is not
  --- attribute-escaped.
  type SafeResourceUrl = raw_html.SafeResourceUrl

  --- Percent-escaped text that is safe in a URL attribute after literal text. Opaque: [`Html.url_part`] makes a path
  --- segment, and [`Html.url_query`] makes a query with its `&` and `=` separators. Its text is not
  --- attribute-escaped.
  type SafeUrlPart = raw_html.SafeUrlPart

  --- JSON text. Opaque: a value is made by [`Html.json`] or
  --- [`Html.json_text`], which check it. Its text is not attribute-escaped.
  type SafeJson = raw_html.SafeJson

  --- A whole CSS selector, or htmx's extension of one (`closest tr`).
  --- Opaque: a value is made by [`Html.trust_selector`] alone. Its text is
  --- not attribute-escaped.
  type SafeSelector = raw_html.SafeSelector

  --- The value of an `hx-trigger`. Opaque: a value is made by
  --- [`cosmic.web.htmx`]'s `trigger`, which writes no `[filter]`, the part
  --- htmx runs as script. Its text is not attribute-escaped.
  type SafeTrigger = raw_html.SafeTrigger
end

--- Returns `s` escaped for element content or a quoted attribute value. `&`, `<`, `>`, `"` and `'` become entities,
--- and every other byte is kept.
---
---     Html.raw(Html.escape("a < b")) -- "a &lt; b"
function Html.escape(s: string): Html.SafeHtml
  return raw.escape(s)
end

--- Returns `s` escaped for a quoted attribute value (`title="..."` or `title='...'`). `&`, `"`, `'`, `<` and `>`
--- become entities, as [`Html.escape`] writes them. A backtick, a C0 control byte and a DEL become decimal character
--- references (`&#96;`, `&#10;`, `&#0;`). Every other byte is kept, so a URL or a path reads as it is (`/a/b.jpg`,
--- `https://h/?q=1&amp;r=2`). In a quoted value, only its quote ends it and only `&` begins a reference, so nothing
--- in the result can do either. A browser reads back `s` (with NUL as U+FFFD, as usual).
---
--- Do not use this for an unquoted attribute value, which a space or `>` ends. An empty string leaves nothing there,
--- so `title= href=/y` swallows the next attribute. [`cosmic.template`] refuses a slot in an unquoted value.
---
--- Bytes of 0x80 or more are kept so UTF-8 characters survive whole: a reference per byte would read as other
--- characters. The document is then UTF-8, as its markup is.
---
---     Html.raw_attr(Html.escape_attr('say "hi" & go')) -- "say &quot;hi&quot; &amp; go"
---     Html.raw_attr(Html.escape_attr("/images/a.jpg")) -- "/images/a.jpg"
function Html.escape_attr(s: string): Html.SafeAttr
  return raw.escape_attr(s)
end

--- Returns `s` as a whole URL from untrusted data, for an `href`, `src` or similar attribute. If a browser reads `s`
--- as an http, https or mailto URL, or as a relative reference, `href` returns `s`. Otherwise it returns
--- `about:invalid`. The text is not attribute-escaped, so escape it with [`Html.escape_attr`] before placing it in an
--- attribute.
---
--- The check follows how a browser reads a URL, but refuses inputs the browser would silently repair:
---
--- - A C0 control byte (`\0` to `\31`, including tab and newline), a DEL, or a space at either end is refused.
---   Browsers remove or trim these before reading a scheme, so `java\tscript:` becomes `javascript:`.
--- - A colon before the first `/`, `?` or `#` ends a scheme. The scheme must start with a letter followed by letters,
---   digits, `+`, `-` or `.`, and must be `http`, `https` or `mailto` in any case. Any other scheme, or text that is
---   not a scheme (`%6Aavascript:`, `1a:`), is refused.
--- - Without such a colon, the text is a relative reference (`/a?b:c`, `a/b:c`, `?x:y`, `#x:y`, or the empty string)
---   and passes, unless it starts with two of `/` and `\`, which a browser reads as a host (`//h`, `\\h`, `/\h`,
---   `\/h`).
---
--- An absolute http or https URL may point at any host (`http:evil.com` and `https:\\evil.com` pass). `href` stops a
--- URL from running script or borrowing the page's scheme. It does not restrict hosts. A protocol-relative `//host`
--- is refused because it takes the page's scheme without saying so, not because it names another host.
---
--- Anything else, in either case, is `about:invalid`. A byte of 0x80 or
--- more and a space inside the text pass.
---
---     Html.raw_url(Html.href("https://example.com/a")) -- "https://example.com/a"
---     Html.raw_url(Html.href("javascript:alert(1)")) -- "about:invalid"
function Html.href(s: string): Html.SafeUrl
  return raw.href(s)
end

--- Returns `s` as a [`Html.SafeUrl`] without checking it. This is the only way to make a [`Html.SafeUrl`] without the
--- allowlist. For a script or stylesheet URL, use [`Html.trust_resource_url`] to make a [`Html.SafeResourceUrl`].
function Html.trust_url(s: string): Html.SafeUrl
  return raw.trust_url(s)
end

--- Returns the string a [`Html.SafeUrl`] holds.
function Html.raw_url(x: Html.SafeUrl): string
  return raw.raw_url(x)
end

--- Returns `s` as the URL of a script or stylesheet the page loads, without checking it. The program vouches that
--- what it names is its own. This is the only way to fill the `src` of a `<script>` or the `href` of a `<link>` in a
--- template.
---
---     Html.raw_resource_url(Html.trust_resource_url("/static/app.js")) -- "/static/app.js"
function Html.trust_resource_url(s: string): Html.SafeResourceUrl
  return raw.trust_resource_url(s)
end

--- Returns the string a [`Html.SafeResourceUrl`] holds.
function Html.raw_resource_url(x: Html.SafeResourceUrl): string
  return raw.raw_resource_url(x)
end

--- Returns `s` as a relative URL on this origin, for an `href` or `src` that must not point elsewhere. Like
--- [`Html.href`], it refuses a C0 control byte, a DEL, a space at either end, and a start of two of `/` and `\`. It
--- also allows no scheme, so a colon before the first `/`, `?` or `#` is refused. Anything refused becomes
--- `about:invalid`.
---
---     Html.raw_url(Html.local_href("/a?b=c")) -- "/a?b=c"
---     Html.raw_url(Html.local_href("https://example.com/")) -- "about:invalid"
function Html.local_href(s: string): Html.SafeUrl
  return raw.local_href(s)
end

--- Returns `s` (a string or a number) escaped as one piece of a URL. Every byte except unreserved ones
--- (`A-Z a-z 0-9 - . _ ~`) becomes `%` and two uppercase hex digits, matching [`Url.escape`]. The result fits a path
--- segment, a query name or value, or a fragment, and holds no `:`, `/`, `\`, `?`, `#`, `&`, `=`, `+` or `@`. A
--- number is formatted with `tostring`.
---
--- Unlike [`Url.escape`], `.` and `..` become `%252E` and `%252E%252E`. Browsers treat `.`, `..`, and their `%2e`
--- forms as dot segments that drop or climb a path segment, while a server reads the double-encoded text as a name
--- that matches nothing. Only `s` itself is checked: literal text beside the slot (`/a/.` followed by `.`) can still
--- form a dot segment.
---
---     Html.raw_url_part(Html.url_part("a b/c")) -- "a%20b%2Fc"
---     Html.raw_url_part(Html.url_part("..")) -- "%252E%252E"
function Html.url_part(s: string | number): Html.SafeUrlPart
  return raw.url_part(s)
end

--- Returns `list` encoded as a query string. Each [`Url.Pair`] is written `name=value` in order and joined by `&`,
--- with both halves escaped as in [`Html.url_part`] without the dot rule. Names may repeat. It takes the pairs that
--- [`Url.encode_query`] takes and [`Url.decode_query`] returns (a [`Url.Query`]'s `pairs`). It differs from
--- [`Url.encode_query`] only in a space, which it writes as `%20` and not `+`, as a URL in a page does. It reads
--- `list` up to its first hole, like `ipairs`. It raises, blaming its caller, if a [`Url.Pair`] has a non-string name
--- or value (possible only past the type checker).
---
---     Html.raw_url_part(Html.url_query({ { name = "q", value = "a b" }, { name = "t", value = "x&y" } })) -- "q=a%20b&t=x%26y"
function Html.url_query(list: {Url.Pair}): Html.SafeUrlPart
  local entries: mut {{string}} = {}
  for i, pair in ipairs(list) do
    entries[i] = { pair.name, pair.value }
  end
  local part, why = raw.url_query(entries)
  if part == nil then error(why .. " (a Url.Pair's name and value)", 2) end
  return part
end

--- Returns the string a [`Html.SafeUrlPart`] holds.
function Html.raw_url_part(x: Html.SafeUrlPart): string
  return raw.raw_url_part(x)
end

--- Returns `s` (a string or a number) escaped as CSS identifier text for a quoted attribute, such as
--- `hx-target="#row-..."`. This follows `CSS.escape`, and its result needs no further attribute escaping.
---
--- Letters, digits (except a leading digit), `-` (except alone), `_` and bytes of 0x80 or more stay as they are. The
--- exception is whitespace that JavaScript's `trim` strips (U+00A0, U+2028, U+FEFF and the rest), which htmx would
--- trim from the end of a selector piece. Those whitespace characters and all other ASCII bytes become a backslash,
--- the lowercase hex code point and a space (`,` becomes `\2c `). NUL becomes U+FFFD. The trailing space ends the
--- escape, so a literal space after the slot remains a combinator.
---
--- The result is also safe inside a quoted CSS string (`[data-id='...']`). CSS reads escapes there by the same rule,
--- and no quote, backslash or newline remains to end the string.
---
---     Html.raw_attr(Html.escape_css_attr("x, body")) -- "x\\2c \\20 body"
function Html.escape_css_attr(s: string | number): Html.SafeAttr
  return raw.escape_css_attr(s)
end

--- Returns `s` as a whole CSS selector without checking it. The program vouches that it wrote `s`. Because a selector
--- from data picks where a response lands, pass any data part through [`Html.escape_css_attr`] first.
---
---     Html.raw_selector(Html.trust_selector("closest tr")) -- "closest tr"
function Html.trust_selector(s: string): Html.SafeSelector
  return raw.trust_selector(s)
end

--- Returns the string a [`Html.SafeSelector`] holds.
function Html.raw_selector(x: Html.SafeSelector): string
  return raw.raw_selector(x)
end

--- Returns the string a [`Html.SafeTrigger`] holds.
function Html.raw_trigger(x: Html.SafeTrigger): string
  return raw.raw_trigger(x)
end

--- Returns `value` encoded as JSON text, matching [`Json.encode_any`]. Returns `nil` and a Failure if `value` cannot
--- be encoded (a function, a cycle, NaN, ...).
---
---     Html.raw_json(assert(Html.json({ id = 7 }))) -- '{"id":7}'
function Html.json(value: any): (Html.SafeJson) | (nil, Failure)
  local text, why = json.encode(value)
  if text == nil then return nil, Failure.new("json: " .. why) end
  return raw.trust_json(text)
end

--- Returns `text` as already-encoded JSON if [`Json.check`] accepts it. Returns `nil` and a Failure otherwise.
function Html.json_text(text: string): (Html.SafeJson) | (nil, Failure)
  local ok, why = json.check(text)
  if not ok then return nil, Failure.new("json: " .. why) end
  return raw.trust_json(text)
end

--- Returns the string a [`Html.SafeJson`] holds: JSON, not escaped for an attribute.
function Html.raw_json(x: Html.SafeJson): string
  return raw.raw_json(x)
end

--- Returns `s` as safe markup without checking it. This is the only way to put HTML you wrote or sanitized into a
--- page.
function Html.trust(s: string): Html.SafeHtml
  return raw.trust(s)
end

--- Returns `s` as a safe attribute value without checking it. `s` must hold nothing that ends the attribute value
--- where it is used.
function Html.trust_attr(s: string): Html.SafeAttr
  return raw.trust_attr(s)
end

--- Returns the string a [`Html.SafeHtml`] holds: markup, escaped as it was made.
function Html.raw(x: Html.SafeHtml): string
  return raw.raw(x)
end

--- Returns the string a [`Html.SafeAttr`] holds.
function Html.raw_attr(x: Html.SafeAttr): string
  return raw.raw_attr(x)
end

--- Returns the markup of `parts`, one after another. `parts` must be a sequence, so this raises on a table with a
--- hole or a key other than 1 to its length. It also raises on an element that is not a [`Html.SafeHtml`], such as a
--- [`Html.SafeAttr`] that the type checker refuses.
function Html.concat(parts: {Html.SafeHtml}): Html.SafeHtml
  return raw.concat(parts)
end

return Html
