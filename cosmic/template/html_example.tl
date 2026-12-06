--- Worked examples for [`cosmic.template.html`], shown by `cosmic docs` and run by `cosmic test`. Each call below is
--- lowered by the build: its template is checked and compiled with this file.

local Html = require("cosmic.html")
local Markup = require("cosmic.template.html")

local record Example end

--- Each slot is escaped for its place: text, an attribute value, a URL.
function Example.slots()
  local link = Markup.html('<a class="{{.kind}}" href="{{.url}}">{{.title}}</a>',
    { kind = 'a"b', url = "javascript:alert(1)", title = "Fish & <Chips>" })
  print(Html.raw(link)) -- <a class="a&quot;b" href="about:invalid">Fish &amp; &lt;Chips&gt;</a>
  assert(Html.raw(link) == '<a class="a&quot;b" href="about:invalid">Fish &amp; &lt;Chips&gt;</a>')
end

--- Markup from one call goes into another's text as it is; an `{{if}}` in a tag writes an attribute or leaves it out.
function Example.compose()
  local head = Markup.html('<span class="name">{{.}}</span>', "run")
  local box = Markup.html('<details{{if .open}} open{{end}}><summary>{{.head}}</summary></details>',
    { head = head, open = false })
  assert(Html.raw(box) == '<details><summary><span class="name">run</span></summary></details>', Html.raw(box))
end

--- htmx attributes are read: a request URL after text is a path part, a selector slot an identifier.
function Example.htmx()
  local id = "a/b"
  local row = Markup.html('<li id="s-{{.id}}"><button hx-post="/s/{{.id}}/stop" hx-target="#s-{{.id}}">Stop</button></li>',
    { id = id })
  assert(Html.raw(row):find('hx-post="/s/a%2Fb/stop"', 1, true) ~= nil, Html.raw(row))
end

--- A range over a list, with `$` reaching the value given.
function Example.range()
  local list = Markup.html('<ul>{{range .names}}<li title="{{$.of}}">{{.}}</li>{{end}}</ul>',
    { of = "kin", names = { "a", "<b>" } })
  assert(Html.raw(list) == '<ul><li title="kin">a</li><li title="kin">&lt;b&gt;</li></ul>', Html.raw(list))
end

return Example
