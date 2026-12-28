--- HTML read into a tree, as a browser builds it.
---
---     local HtmlTree = require("cosmic.html.tree")
---     local page = assert(HtmlTree.read('<p>One<p class=note>Two <a href="/x">links</a>'))
---     for _, link in ipairs(HtmlTree.elements(page, "a")) do
---       print(link.attributes["href"], HtmlTree.text(link)) -- /x  links
---     end
---     print(HtmlTree.text(page)) -- "One\n\nTwo links"
---
--- Every input produces a tree. The HTML standard defines the tree for any input, even with unclosed, duplicate or
--- misplaced tags, and this module builds that tree. A page always has an `<html>` element containing `<head>` and
--- `<body>` (or `<frameset>`). A `<tr>` sits inside a `<tbody>`, and text a table cannot hold moves before the table.
---
--- Input must be UTF-8, so decode other encodings first. Invalid UTF-8 bytes are kept as they are. A leading byte
--- order mark is dropped.
---
--- Parsing matches a browser with scripts off: no scripts run, and `<noscript>` contents parse as elements. A
--- `<template>` holds its contents as children here, whereas a browser keeps them separate.
--- `<template shadowrootmode>` and `<template for>` are plain templates.
---
--- The parser refuses inputs crafted to be slow. HTML rules allow a small input to build a huge tree or scan
--- thousands of open elements at each tag. Work past a limit that scales with input length fails.
---
--- A tree can be as deep as the input is long. Walk a page with [`HtmlTree.elements`] and [`HtmlTree.text`], which do
--- not recurse. [`cosmic.html.markdown`] writes a page as Markdown. You own the returned tree and can modify it. Text
--- from a page is not safe to embed in another page: escape it with [`cosmic.html`].
--- @public
--- @computes

local raw = require("internal.cosmic.tags")
local Failure = require("cosmic.failure")
local ShownElements = require("cosmic.html.shown")

local record HtmlTree
  --- The namespace an element belongs to: HTML, or SVG and MathML inside `<svg>` and `<math>`.
  enum Namespace "html" "svg" "math" end

  --- An element.
  record Element
    --- The node kind.
    kind: "element"
    --- Its name: in lower case in HTML and MathML, as SVG spells it in SVG (`linearGradient`).
    name: string
    --- The element's namespace. A `<title>` inside `<svg>` has namespace "svg".
    namespace: Namespace
    --- Attribute values keyed by name, with the same casing rules as element names. An attribute with no value maps
    --- to "". When an attribute appears more than once, the first value wins.
    attributes: mut {string: string}
    --- What it holds, in order.
    children: mut {Node}
  end

  --- A run of text. No two stand side by side.
  record Text
    --- Which of the nodes this is.
    kind: "text"
    --- The characters, with character references read: `&amp;` is `&`.
    mut text: string
  end

  --- A comment, or what a browser takes for one, such as `<![if mso]>`.
  record Comment
    --- Which of the nodes this is.
    kind: "comment"
    --- What stands between `<!--` and `-->`.
    text: string
  end

  --- A processing instruction, `<?target data?>`.
  record Instruction
    --- Which of the nodes this is.
    kind: "instruction"
    --- The word after `<?`.
    target: string
    --- The rest, without the spaces ahead of it.
    data: string
  end

  --- A document type. A missing part is "".
  record Doctype
    --- Which of the nodes this is.
    kind: "doctype"
    --- The name, `html`, in lower case.
    name: string
    --- The public identifier, such as `-//W3C//DTD HTML 4.01//EN`.
    public: string
    --- The system identifier, a URL.
    system: string
  end

  --- What a page or an element may hold.
  type Node = Element | Text | Comment | Instruction | Doctype

  --- A whole page, or the result of reading text `inside` an element.
  record Document
    --- Marks this node as a document, not an element.
    kind: "document"
    --- What it holds, in order.
    children: mut {Node}
  end

  record Options
    --- Reads the text as the content of an element of this name instead of a page: `"tr"` for `<td>1<td>2`. The
    --- document then holds the nodes themselves, with no `<html>` around them. Name an SVG or MathML element as
    --- `"svg path"` or `"math mi"`, using `"svg"` and `"math"` for the outer elements. An invalid name raises.
    inside?: string
  end
end

local type Namespace = HtmlTree.Namespace
local type Element = HtmlTree.Element
local type Text = HtmlTree.Text
local type Document = HtmlTree.Document

--- Step budget for reading a text, where one step is passing an open element or inserting a node: a base allowance
--- plus a per-byte allowance. Real pages take under 1 step per byte. A recreated element has no tag in the input to
--- pay for it, so it costs more steps: it takes ten times as long and uses memory.
local STEPS <const> = 1000000
local STEPS_A_BYTE <const> = 10
local STEPS_AGAIN <const> = 10
--- The bytes of a name or a value that take about as long to compare as a step.
local BYTES_A_STEP <const> = 256

--- Maps each word in `text` from its lower-case form to the word itself.
local function by_lower(text: string): {string: string}
  local out: mut {string: string} = {}
  for word in text:gmatch("%S+") do
    out[word:lower()] = word
  end
  return out
end

--- The attributes of SVG that have capitals.
local SVG_ATTRIBUTES <const> = by_lower(
  "attributeName attributeType baseFrequency baseProfile calcMode clipPathUnits diffuseConstant edgeMode " ..
    "filterUnits glyphRef gradientTransform gradientUnits kernelMatrix kernelUnitLength keyPoints keySplines " ..
    "keyTimes lengthAdjust limitingConeAngle markerHeight markerUnits markerWidth maskContentUnits maskUnits " ..
    "numOctaves pathLength patternContentUnits patternTransform patternUnits pointsAtX pointsAtY pointsAtZ " ..
    "preserveAlpha preserveAspectRatio primitiveUnits refX refY repeatCount repeatDur requiredExtensions " ..
    "requiredFeatures specularConstant specularExponent spreadMethod startOffset stdDeviation stitchTiles " ..
    "surfaceScale systemLanguage tableValues targetX targetY textLength viewBox viewTarget xChannelSelector " ..
    "yChannelSelector zoomAndPan")

--- The elements of SVG that have capitals.
local SVG_ELEMENTS <const> = by_lower(
  "altGlyph altGlyphDef altGlyphItem animateColor animateMotion animateTransform clipPath feBlend feColorMatrix " ..
    "feComponentTransfer feComposite feConvolveMatrix feDiffuseLighting feDisplacementMap feDistantLight " ..
    "feDropShadow feFlood feFuncA feFuncB feFuncG feFuncR feGaussianBlur feImage feMerge feMergeNode feMorphology " ..
    "feOffset fePointLight feSpecularLighting feSpotLight feTile feTurbulence foreignObject glyphRef " ..
    "linearGradient radialGradient textPath")

--- Elements that a plain end tag cannot close past, and where the rules for misnested tags stop.
local SPECIAL <const> = ShownElements.set(
  "address applet area article aside base basefont bgsound blockquote body br button caption center col colgroup dd " ..
    "details dir div dl dt embed fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6 head header " ..
    "hgroup hr html iframe img input keygen li link listing main marquee menu meta nav noembed noframes noscript " ..
    "object ol p param plaintext pre script search section select source style summary table tbody td template " ..
    "textarea tfoot th thead title tr track ul wbr xmp")

--- The elements of MathML that hold HTML text, and those of SVG that hold HTML.
local MATH_TEXT <const> = ShownElements.set("mi mo mn ms mtext")
local SVG_HTML <const> = ShownElements.set("foreignObject desc title")

--- Elements where a search for an open element stops in any scope.
local BOUNDS <const> = ShownElements.set("applet caption html table td th marquee object select template")

--- Elements whose end tag may be omitted, first without table elements and then with them.
local IMPLIED <const> = ShownElements.set("dd dt li optgroup option p rb rp rt rtc")
local IMPLIED_ALL <const> = ShownElements.set("caption colgroup dd dt li optgroup option p rb rp rt rtc tbody td tfoot th thead tr")

local HEADINGS <const> = ShownElements.set("h1 h2 h3 h4 h5 h6")
local TABLE_BODIES <const> = ShownElements.set("tbody tfoot thead")
local CELLS <const> = ShownElements.set("td th")
--- The parts of a table that hold no text of their own.
local TABLE_PARTS <const> = ShownElements.set("table tbody template tfoot thead tr")
--- Elements that a table-part tag closes the open-element stack back to.
local TABLE_CONTEXT <const> = ShownElements.set("table template html")
local BODY_CONTEXT <const> = ShownElements.set("tbody tfoot thead template html")
local ROW_CONTEXT <const> = ShownElements.set("tr template html")
--- The start tags of a table's parts, which end a cell and a caption.
local TABLE_TAGS <const> = ShownElements.set("caption col colgroup tbody td tfoot th thead tr")

--- HTML-only start tags that break out of SVG and MathML.
local BREAKS_OUT <const> = ShownElements.set(
  "b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6 head hr i img li listing menu meta " ..
    "nobr ol p pre ruby s small span strong strike sub sup table tt u ul var")

--- What the rules do with a start tag in a page's body. Any other name is a plain element.
local enum StartRule
  "block" "heading" "pre" "form" "item" "definition" "plaintext" "button" "link" "format" "nobr" "object" "table"
  "void" "input" "param" "hr" "image" "textarea" "xmp" "iframe" "noembed" "select" "option" "optgroup" "ruby" "rubytext"
  "math" "svg" "ignored" "head" "html" "body" "frameset"
end

local START_RULES <const>: {string: StartRule} = {
  h1 = "heading", h2 = "heading", h3 = "heading", h4 = "heading", h5 = "heading", h6 = "heading",
  pre = "pre", listing = "pre", form = "form", li = "item", dd = "definition", dt = "definition",
  plaintext = "plaintext", button = "button", a = "link", nobr = "nobr",
  b = "format", big = "format", code = "format", em = "format", font = "format", i = "format", s = "format",
  small = "format", strike = "format", strong = "format", tt = "format", u = "format",
  applet = "object", marquee = "object", object = "object", table = "table",
  area = "void", br = "void", embed = "void", img = "void", keygen = "void", wbr = "void",
  input = "input", param = "param", source = "param", track = "param", hr = "hr", image = "image",
  textarea = "textarea", xmp = "xmp", iframe = "iframe", noembed = "noembed",
  select = "select", option = "option", optgroup = "optgroup", rb = "ruby", rtc = "ruby", rp = "rubytext", rt = "rubytext",
  math = "math", svg = "svg",
  caption = "ignored", col = "ignored", colgroup = "ignored", frame = "ignored", head = "ignored", tbody = "ignored",
  td = "ignored", tfoot = "ignored", th = "ignored", thead = "ignored", tr = "ignored",
  base = "head", basefont = "head", bgsound = "head", link = "head", meta = "head", noframes = "head",
  script = "head", style = "head", template = "head", title = "head",
  html = "html", body = "body", frameset = "frameset",
  address = "block", article = "block", aside = "block", blockquote = "block", center = "block", details = "block",
  dialog = "block", dir = "block", div = "block", dl = "block", fieldset = "block", figcaption = "block",
  figure = "block", footer = "block", header = "block", hgroup = "block", main = "block", menu = "block", nav = "block",
  ol = "block", p = "block", search = "block", section = "block", summary = "block", ul = "block",
}

--- The end tags that close their own element, whatever else is open in it.
local END_BLOCKS <const> = ShownElements.set(
  "address article aside blockquote button center details dialog dir div dl fieldset figcaption figure footer header " ..
    "hgroup listing main menu nav ol pre search section select summary ul")

--- Lower-case prefixes of old document type public identifiers that trigger quirks mode in browsers.
local QUIRKS <const>: {string} = {
  "+//silmaril//dtd html pro v0r11 19970101//",
  "-//as//dtd html 3.0 aswedit + extensions//",
  "-//advasoft ltd//dtd html 3.0 aswedit + extensions//",
  "-//ietf//dtd html 2.0 level 1//",
  "-//ietf//dtd html 2.0 level 2//",
  "-//ietf//dtd html 2.0 strict level 1//",
  "-//ietf//dtd html 2.0 strict level 2//",
  "-//ietf//dtd html 2.0 strict//",
  "-//ietf//dtd html 2.0//",
  "-//ietf//dtd html 2.1e//",
  "-//ietf//dtd html 3.0//",
  "-//ietf//dtd html 3.2 final//",
  "-//ietf//dtd html 3.2//",
  "-//ietf//dtd html 3//",
  "-//ietf//dtd html level 0//",
  "-//ietf//dtd html level 1//",
  "-//ietf//dtd html level 2//",
  "-//ietf//dtd html level 3//",
  "-//ietf//dtd html strict level 0//",
  "-//ietf//dtd html strict level 1//",
  "-//ietf//dtd html strict level 2//",
  "-//ietf//dtd html strict level 3//",
  "-//ietf//dtd html strict//",
  "-//ietf//dtd html//",
  "-//metrius//dtd metrius presentational//",
  "-//microsoft//dtd internet explorer 2.0 html strict//",
  "-//microsoft//dtd internet explorer 2.0 html//",
  "-//microsoft//dtd internet explorer 2.0 tables//",
  "-//microsoft//dtd internet explorer 3.0 html strict//",
  "-//microsoft//dtd internet explorer 3.0 html//",
  "-//microsoft//dtd internet explorer 3.0 tables//",
  "-//netscape comm. corp.//dtd html//",
  "-//netscape comm. corp.//dtd strict html//",
  "-//o'reilly and associates//dtd html 2.0//",
  "-//o'reilly and associates//dtd html extended 1.0//",
  "-//o'reilly and associates//dtd html extended relaxed 1.0//",
  "-//sq//dtd html 2.0 hotmetal + extensions//",
  "-//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//",
  "-//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//",
  "-//spyglass//dtd html 2.0 extended//",
  "-//sun microsystems corp.//dtd hotjava html//",
  "-//sun microsystems corp.//dtd hotjava strict html//",
  "-//w3c//dtd html 3 1995-03-24//",
  "-//w3c//dtd html 3.2 draft//",
  "-//w3c//dtd html 3.2 final//",
  "-//w3c//dtd html 3.2//",
  "-//w3c//dtd html 3.2s draft//",
  "-//w3c//dtd html 4.0 frameset//",
  "-//w3c//dtd html 4.0 transitional//",
  "-//w3c//dtd html experimental 19960712//",
  "-//w3c//dtd html experimental 970421//",
  "-//w3c//dtd w3 html//",
  "-//w3o//dtd w3 html 3.0//",
  "-//webtechs//dtd mozilla html 2.0//",
  "-//webtechs//dtd mozilla html//",
}

--- Where the builder is in a page: the standard's insertion modes, by its names.
local enum Mode
  "initial" "before html" "before head" "in head" "in head noscript" "after head" "in body" "text" "in table"
  "in table text" "in caption" "in column group" "in table body" "in row" "in cell" "in template" "after body"
  "in frameset" "after frameset" "after after body" "after after frameset"
end

--- Scopes for searching open elements. Each differs in where the search stops.
local enum Scope "any" "item" "button" "table" end

--- A start tag.
local record Tag
  name: string
  attributes: mut {string: string}
  closes: boolean
end

--- What holds nodes.
local type Holder = Element | Document

--- An element the builder made, while a tag may still close it, or a marker in the list of formatting elements.
local record Open
  node: Element
  name: string
  --- Its name in lower case, as an end tag gives it.
  lower: string
  --- Whether it is of HTML, as the names in the rules are.
  html: boolean
  special: boolean
  --- Whether a search in any scope but a table's stops here.
  bound: boolean
  --- Whether a non-HTML element accepts HTML inside it: for text and most start tags, or for all of them.
  holds_text: boolean
  holds_html: boolean
  mut parent: Holder
  --- Whether it is among the open elements, and among the formatting elements.
  mut open: boolean
  mut listed: boolean
  marker: boolean
end

--- A place for a node: in `parent`, ahead of `before` or at the end.
local record Place
  parent: Holder
  before?: Element
end

local function has_type_hidden(attributes: {string: string}): boolean
  return (attributes["type"] or ""):lower() == "hidden"
end

local function open_of(node: Element, parent: Holder): Open
  local name = node.name
  local html = node.namespace == "html"
  local holds_text = node.namespace == "math" and MATH_TEXT[name] == true
  local holds_html = node.namespace == "svg" and SVG_HTML[name] == true
  local annotation = node.namespace == "math" and name == "annotation-xml"
  if annotation then
    local encoding = (node.attributes["encoding"] or ""):lower()
    holds_html = encoding == "text/html" or encoding == "application/xhtml+xml"
  end
  local foreign_bound = holds_text or annotation or (node.namespace == "svg" and SVG_HTML[name] == true)
  return {
    node = node, name = name, lower = name:lower(), html = html, holds_text = holds_text, holds_html = holds_html,
    special = foreign_bound or (html and SPECIAL[name] == true),
    bound = foreign_bound or (html and BOUNDS[name] == true),
    parent = parent, open = false, listed = false, marker = false,
  }
end

local function copy(attributes: {string: string}): mut {string: string}
  local out: mut {string: string} = {}
  for name, value in pairs(attributes) do
    out[name] = value
  end
  return out
end

--- Returns whether a document type puts the page in quirks mode, where a table does not end a paragraph.
local function has_quirks(name: string?, public: string?, system: string?, forced: boolean): boolean
  if forced or name ~= "html" then return true end
  if (system or ""):lower() == "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd" then
    return true
  end
  if public == nil then return false end
  local id = public:lower()
  if id == "-//w3o//dtd w3 html strict 3.0//en//" or id == "-/w3c/dtd html 4.0 transitional/en" or id == "html" then
    return true
  end
  for _, start in ipairs(QUIRKS) do
    if id:sub(1, #start) == start then return true end
  end
  local old = id:find("^%-//w3c//dtd html 4%.01 frameset//") ~= nil or
    id:find("^%-//w3c//dtd html 4%.01 transitional//") ~= nil
  return old and (system == nil or system == "")
end

--- HTML tree construction (standard section 13.2.6). The methods below follow its steps in order and use its names.
local class Builder
  document: Document
  --- The context element when reading a fragment instead of a full page.
  context: Open?
  --- The open elements, outermost first, and the count of open HTML elements by name.
  stack: mut {Open}
  counts: mut {string: integer}
  --- The formatting elements to open again, and the markers between them.
  formatting: mut {Open}
  templates: mut {Mode}
  mut mode: Mode
  --- The mode to go back to after "text" and "in table text".
  mut original: Mode
  mut head: Open?
  mut form: Open?
  mut frameset_ok: boolean
  mut quirks: boolean
  --- Whether what a table cannot hold goes ahead of it.
  mut fostering: boolean
  --- Whether a line feed that comes next is dropped, at the start of a `<pre>`.
  mut skip_newline: boolean
  --- How the text after the last tag is read, and the element whose end tag ends that.
  mut reading: raw.Mode
  mut reading_tag: string
  --- The text a table was given, until it is known whether it is all spaces.
  mut pending: mut {string}
  --- The pieces of each text that has more than one, joined at the end.
  pieces: mut {Text: mut {string}}
  --- The steps left.
  mut left: integer

  function current(self): Open
    return self.stack[#self.stack]!
  end

  function count(self, name: string): integer
    return self.counts[name] or 0
  end

  -- The places of nodes.

  --- Returns where the next node (or a node for `into`) goes: the standard's "appropriate place for inserting a
  --- node".
  function place(self, into?: Open): Place
    local target = into or self:current()
    if not self.fostering or not target.html or TABLE_PARTS[target.name] ~= true or target.name == "template" then
      return { parent = target.node }
    end
    local stack = self.stack
    for i = #stack, 1, -1 do
      self.left = self.left - 1
      local entry = stack[i]!
      if entry.html and entry.name == "template" then return { parent = entry.node } end
      if entry.html and entry.name == "table" then
        return { parent = entry.parent, before = entry.node }
      end
    end
    return { parent = stack[1]!.node }
  end

  --- Returns the index of `node` in `parent`, searching from the end where it usually is.
  function index_of(self, parent: Holder, node: HtmlTree.Node): integer?
    local children = parent.children
    for i = #children, 1, -1 do
      self.left = self.left - 1
      if children[i] == node then return i end
    end
    return nil
  end

  function insert(self, node: HtmlTree.Node, place: Place)
    self.left = self.left - 1
    local children = place.parent.children
    local before = place.before
    if before ~= nil then
      local at = self:index_of(place.parent, before)
      if at ~= nil then
        table.insert(children, at, node)
        return
      end
    end
    children[#children + 1] = node
  end

  function insert_text(self, text: string)
    if text == "" then return end
    local place = self:place()
    local children = place.parent.children
    local at = #children
    local before = place.before
    if before ~= nil then at = (self:index_of(place.parent, before) or (at + 1)) - 1 end
    local last = children[at]
    if last ~= nil and last.kind == "text" then
      local pieces = self.pieces[last]
      if pieces == nil then
        self.pieces[last] = { last.text, text }
      else
        pieces[#pieces + 1] = text
      end
      return
    end
    self.left = self.left - 1
    table.insert(children, at + 1, { kind = "text", text = text })
  end

  -- The open elements.

  function push(self, entry: Open)
    self.stack[#self.stack + 1] = entry
    entry.open = true
    if entry.html then self.counts[entry.name] = self:count(entry.name) + 1 end
  end

  --- Removes and returns the open element at `at`.
  function close_at(self, at: integer): Open
    self.left = self.left - (#self.stack - at)
    local entry = table.remove(self.stack, at)!
    entry.open = false
    if entry.html then self.counts[entry.name] = self:count(entry.name) - 1 end
    return entry
  end

  function pop(self): Open
    return self:close_at(#self.stack)
  end

  --- Returns the index of the open element `entry`.
  function depth_of(self, entry: Open): integer?
    local stack = self.stack
    for i = #stack, 1, -1 do
      self.left = self.left - 1
      if stack[i] == entry then return i end
    end
    return nil
  end

  function remove(self, entry: Open)
    local at = self:depth_of(entry)
    if at ~= nil then self:close_at(at) end
  end

  --- Closes open elements through the innermost HTML element in `names`.
  function pop_to(self, names: {string: boolean})
    while #self.stack > 1 do
      local entry = self:pop()
      if entry.html and names[entry.name] == true then return end
    end
  end

  function pop_until(self, name: string)
    while #self.stack > 1 do
      local entry = self:pop()
      if entry.html and entry.name == name then return end
    end
  end

  --- Closes elements until the innermost is an HTML element in `names` (which includes "html").
  function pop_back_to(self, names: {string: boolean})
    while #self.stack > 1 and not (self:current().html and names[self:current().name] == true) do
      self:pop()
    end
  end

  --- Closes open elements whose end tag may be omitted, except `except`.
  function imply(self, except?: string)
    while true do
      local entry = self:current()
      if not entry.html or IMPLIED[entry.name] ~= true or entry.name == except then return end
      self:pop()
    end
  end

  --- Returns whether an HTML element in `names` is open in `scope`.
  function any_in_scope(self, names: {string: boolean}, scope: Scope): boolean
    local stack = self.stack
    for i = #stack, 1, -1 do
      self.left = self.left - 1
      local entry = stack[i]!
      if entry.html then
        local name = entry.name
        if names[name] == true then return true end
        if scope == "table" then
          if TABLE_CONTEXT[name] == true then return false end
        elseif entry.bound or (scope == "button" and name == "button") or
            (scope == "item" and (name == "ol" or name == "ul")) then
          return false
        end
      elseif entry.bound and scope ~= "table" then
        return false
      end
    end
    return false
  end

  function in_scope(self, name: string, scope: Scope): boolean
    return self:count(name) > 0 and self:any_in_scope({ [name] = true }, scope)
  end

  function close_paragraph(self)
    if self:in_scope("p", "button") then
      self:imply("p")
      self:pop_until("p")
    end
  end

  -- Elements.

  --- Opens an element of `tag` at `place`.
  function insert_element(self, tag: Tag, namespace: Namespace, place: Place): Open
    local node: Element = {
      kind = "element", name = tag.name, namespace = namespace, attributes = tag.attributes, children = {},
    }
    self:insert(node, place)
    local entry = open_of(node, place.parent)
    self:push(entry)
    return entry
  end

  function insert_html(self, tag: Tag): Open
    return self:insert_element(tag, "html", self:place())
  end

  function insert_named(self, name: string): Open
    return self:insert_html({ name = name, attributes = {}, closes = false })
  end

  function insert_void(self, tag: Tag)
    self:insert_html(tag)
    self:pop()
  end

  function insert_foreign(self, tag: Tag, namespace: Namespace)
    local name = tag.name
    local attributes: mut {string: string} = {}
    if namespace == "svg" then
      name = SVG_ELEMENTS[name] or name
      for key, value in pairs(tag.attributes) do
        attributes[SVG_ATTRIBUTES[key] or key] = value
      end
    else
      for key, value in pairs(tag.attributes) do
        attributes[if key == "definitionurl" then "definitionURL" else key end] = value
      end
    end
    self:insert_element({ name = name, attributes = attributes, closes = tag.closes }, namespace, self:place())
    if tag.closes then self:pop() end
  end

  --- Reads the text of the element just opened as `reading` says, up to its end tag.
  function read_text(self, tag: Tag, reading: raw.Mode)
    self:insert_html(tag)
    self.reading = reading
    self.reading_tag = tag.name
    self.original = self.mode
    self.mode = "text"
  end

  --- Adds to `node` the attributes it does not have.
  function add_attributes(self, node: Element, tag: Tag)
    for name, value in pairs(tag.attributes) do
      if node.attributes[name] == nil then node.attributes[name] = value end
    end
  end

  -- The formatting elements.

  function mark(self)
    local node: Element = { kind = "element", name = "", namespace = "html", attributes = {}, children = {} }
    self.formatting[#self.formatting + 1] = {
      node = node, name = "", lower = "", html = false, special = false, bound = false, holds_text = false, holds_html = false,
      parent = self.document, open = false, listed = false, marker = true,
    }
  end

  --- Returns whether two start tags of the same element name had the same attributes.
  function same_attributes(self, a: {string: string}, b: {string: string}): boolean
    local more = 0
    for name, value in pairs(a) do
      local other = b[name]
      self.left = self.left - 1 - #name // BYTES_A_STEP
      if other == nil or #other ~= #value then return false end
      self.left = self.left - #value // BYTES_A_STEP
      if other ~= value then return false end
      more = more + 1
    end
    for _ in pairs(b) do
      self.left = self.left - 1
      more = more - 1
    end
    return more == 0
  end

  function unlist_at(self, at: integer)
    self.left = self.left - (#self.formatting - at)
    local entry = table.remove(self.formatting, at)
    if entry ~= nil then entry.listed = false end
  end

  function listed_at(self, entry: Open): integer?
    local list = self.formatting
    for i = #list, 1, -1 do
      self.left = self.left - 1
      if list[i] == entry then return i end
    end
    return nil
  end

  function unlist(self, entry: Open)
    local at = self:listed_at(entry)
    if at ~= nil then self:unlist_at(at) end
  end

  --- Adds `entry` to the formatting list, keeping at most three matching entries.
  function list(self, entry: Open)
    local alike = 0
    local earliest = 0
    local list = self.formatting
    for i = #list, 1, -1 do
      self.left = self.left - 1
      local other = list[i]!
      if other.marker then break end
      if other.name == entry.name and self:same_attributes(other.node.attributes, entry.node.attributes) then
        alike = alike + 1
        earliest = i
      end
    end
    if alike >= 3 then self:unlist_at(earliest) end
    list[#list + 1] = entry
    entry.listed = true
  end

  --- Creates a new element from the start tag that made `entry`, without inserting it yet.
  function again(self, entry: Open, parent: Holder): Open
    self.left = self.left - STEPS_AGAIN
    local attributes = copy(entry.node.attributes)
    for _ in pairs(attributes) do
      self.left = self.left - 1
    end
    return open_of(
      { kind = "element", name = entry.name, namespace = "html", attributes = attributes, children = {} }, parent)
  end

  --- Reopens the formatting elements that another element closed.
  function reconstruct(self)
    local list = self.formatting
    local at = #list + 1
    while at > 1 do
      self.left = self.left - 1
      local before = list[at - 1]!
      if before.marker or before.open then break end
      at = at - 1
    end
    for i = at, #list do
      local place = self:place()
      local old = list[i]!
      local entry = self:again(old, place.parent)
      self:insert(entry.node, place)
      self:push(entry)
      old.listed = false
      if list[i] ~= nil then list[i] = entry end
      entry.listed = true
    end
  end

  function clear_to_marker(self)
    while true do
      local entry = table.remove(self.formatting)
      if entry == nil or entry.marker then return end
      entry.listed = false
    end
  end

  --- Returns the innermost formatting element named `name` since the last marker.
  function formatting_of(self, name: string): Open?
    local list = self.formatting
    for i = #list, 1, -1 do
      self.left = self.left - 1
      local entry = list[i]!
      if entry.marker then return nil end
      if entry.name == name then return entry end
    end
    return nil
  end

  --- Handles any other end tag in a page's body.
  function end_plain(self, name: string)
    local stack = self.stack
    local cost = 1 + #name // BYTES_A_STEP
    for i = #stack, 2, -1 do
      self.left = self.left - cost
      local entry = stack[i]!
      if entry.html and entry.name == name then
        self:imply(name)
        while #stack >= i do self:pop() end
        return
      end
      if entry.special then return end
    end
  end

  --- Removes `entry` from its parent.
  function detach(self, entry: Open)
    local at = self:index_of(entry.parent, entry.node)
    if at ~= nil then table.remove(entry.parent.children, at) end
  end

  --- Handles the end tag of formatting element `name` using the standard's adoption agency algorithm. Content inside
  --- the element that the tag does not close gets its own formatting element.
  function adopt(self, name: string)
    local stack = self.stack
    local list = self.formatting
    local top = self:current()
    if top.html and top.name == name and not top.listed then
      self:pop()
      return
    end
    for _ = 1, 8 do
      local subject = self:formatting_of(name)
      if subject == nil then
        self:end_plain(name)
        return
      end
      if not subject.open then
        self:unlist(subject)
        return
      end
      -- The innermost bound and the outermost special element inside the subject.
      local at = #stack
      local block_at = 0
      while stack[at] ~= subject do
        self.left = self.left - 1
        local entry = stack[at]!
        if entry.bound then return end
        if entry.special then block_at = at end
        at = at - 1
      end
      if block_at == 0 then
        while #stack >= at do self:pop() end
        self:unlist(subject)
        return
      end
      local block = stack[block_at]!
      local common = stack[at - 1]!
      local bookmark = self:listed_at(subject)!
      local last = block
      local inner = 0
      for i = block_at - 1, at + 1, -1 do
        inner = inner + 1
        local entry = stack[i]!
        if inner > 3 and entry.listed then
          local listed = self:listed_at(entry)!
          self:unlist_at(listed)
          if listed < bookmark then bookmark = bookmark - 1 end
        end
        if not entry.listed then
          self:close_at(i)
        else
          local new = self:again(entry, common.node)
          local listed = self:listed_at(entry)!
          if list[listed] ~= nil then list[listed] = new end
          new.listed = true
          entry.listed = false
          if stack[i] ~= nil then stack[i] = new end
          new.open = true
          entry.open = false
          if last == block then bookmark = listed + 1 end
          if last == block then self:detach(last) end
          new.node.children[1] = last.node
          last.parent = new.node
          last = new
        end
      end
      if last == block then self:detach(last) end
      local place = self:place(common)
      self:insert(last.node, place)
      last.parent = place.parent
      -- Moves the block's children into a new copy of the subject, leaving it as the block's only child.
      local new = self:again(subject, block.node)
      local from = block.node.children
      local held = new.node.children
      self.left = self.left - #from
      for _, child in ipairs(from) do
        held[#held + 1] = child
      end
      while #from > 0 do table.remove(from) end
      from[1] = new.node
      for i = #stack, 1, -1 do
        self.left = self.left - 1
        local entry = stack[i]!
        if entry == block then
          table.insert(stack, i + 1, new)
          break
        end
        if entry.parent == block.node then entry.parent = new.node end
      end
      new.open = true
      self.counts[name] = self:count(name) + 1
      local listed = self:listed_at(subject)!
      self:unlist_at(listed)
      if listed < bookmark then bookmark = bookmark - 1 end
      table.insert(list, bookmark, new)
      new.listed = true
      self:remove(subject)
    end
  end

  -- The modes.

  --- Sets the insertion mode from the open elements: the standard's "reset the insertion mode appropriately".
  function reset_mode(self)
    local stack = self.stack
    for i = #stack, 1, -1 do
      self.left = self.left - 1
      local last = i == 1
      local entry = stack[i]!
      if last then entry = self.context or entry end
      local name = if entry.html then entry.name else "" end
      if CELLS[name] == true and not last then
        self.mode = "in cell"
      elseif name == "tr" then
        self.mode = "in row"
      elseif TABLE_BODIES[name] == true then
        self.mode = "in table body"
      elseif name == "caption" then
        self.mode = "in caption"
      elseif name == "colgroup" then
        self.mode = "in column group"
      elseif name == "table" then
        self.mode = "in table"
      elseif name == "template" then
        self.mode = self.templates[#self.templates]!
      elseif name == "head" and not last then
        self.mode = "in head"
      elseif name == "body" then
        self.mode = "in body"
      elseif name == "frameset" then
        self.mode = "in frameset"
      elseif name == "html" then
        self.mode = if self.head == nil then "before head" else "after head" end
      elseif last then
        self.mode = "in body"
      else
        continue
      end
      return
    end
  end

  --- Returns whether the current position is inside a `<template>`.
  function in_template(self): boolean
    local context = self.context
    return self:count("template") > 0 or (context ~= nil and context.html and context.name == "template")
  end

  function open_html(self, tag: Tag)
    self:insert_element(tag, "html", { parent = self.document })
    self.mode = "before head"
  end

  function open_head(self, tag: Tag)
    self.head = self:insert_html(tag)
    self.mode = "in head"
  end

  function open_body(self)
    self:insert_named("body")
    self.frameset_ok = true
    self.mode = "in body"
  end

  --- Advances past a pre-body mode by creating any implied element so the current token can be read again.
  function leave(self)
    local mode = self.mode
    if mode == "initial" then
      self.quirks = true
      self.mode = "before html"
    elseif mode == "before html" then
      self:open_html({ name = "html", attributes = {}, closes = false })
    elseif mode == "before head" then
      self:open_head({ name = "head", attributes = {}, closes = false })
    elseif mode == "in head" then
      self:pop()
      self.mode = "after head"
    elseif mode == "in head noscript" then
      self:pop()
      self.mode = "in head"
    elseif mode == "after head" then
      self:open_body()
    else -- after the body
      self.mode = "in body"
    end
  end

  -- Start tags.

  --- Handles a head start tag using the head rules, from any mode.
  function start_head(self, tag: Tag)
    local name = tag.name
    if name == "title" then
      self:read_text(tag, "rcdata")
    elseif name == "style" or name == "noframes" then
      self:read_text(tag, "rawtext")
    elseif name == "script" then
      self:read_text(tag, "script")
    elseif name == "template" then
      self:insert_html(tag)
      self:mark()
      self.frameset_ok = false
      self.mode = "in template"
      self.templates[#self.templates + 1] = "in template"
    else
      self:insert_void(tag)
    end
  end

  --- Closes the innermost list item with one of `names`, unless another block is open inside it. An `<address>`, a
  --- `<div>` or a `<p>` does not count as one.
  function close_item(self, names: {string: boolean})
    local stack = self.stack
    for i = #stack, 1, -1 do
      self.left = self.left - 1
      local entry = stack[i]!
      if entry.html and names[entry.name] == true then
        self:imply(entry.name)
        self:pop_until(entry.name)
        return
      end
      if entry.special and not (entry.html and (entry.name == "address" or entry.name == "div" or entry.name == "p")) then
        return
      end
    end
  end

  function start_body(self, tag: Tag)
    local name = tag.name
    local rule = START_RULES[name]
    if rule == nil then
      self:reconstruct()
      self:insert_html(tag)
    elseif rule == "block" then
      self:close_paragraph()
      self:insert_html(tag)
    elseif rule == "link" then
      local existing = self:formatting_of("a")
      if existing ~= nil then
        self:adopt("a")
        if existing.listed then self:unlist(existing) end
        if existing.open then self:remove(existing) end
      end
      self:reconstruct()
      self:list(self:insert_html(tag))
    elseif rule == "format" then
      self:reconstruct()
      self:list(self:insert_html(tag))
    elseif rule == "void" then
      self:reconstruct()
      self:insert_void(tag)
      self.frameset_ok = false
    elseif rule == "item" or rule == "definition" then
      self.frameset_ok = false
      self:close_item(if rule == "item" then { li = true } else { dd = true, dt = true } end)
      self:close_paragraph()
      self:insert_html(tag)
    elseif rule == "heading" then
      self:close_paragraph()
      if self:current().html and HEADINGS[self:current().name] == true then self:pop() end
      self:insert_html(tag)
    elseif rule == "head" then
      self:start_head(tag)
    elseif rule == "table" then
      if not self.quirks then self:close_paragraph() end
      self:insert_html(tag)
      self.frameset_ok = false
      self.mode = "in table"
    elseif rule == "pre" then
      self:close_paragraph()
      self:insert_html(tag)
      self.skip_newline = true
      self.frameset_ok = false
    elseif rule == "form" then
      if self.form ~= nil and not self:in_template() then return end
      self:close_paragraph()
      local entry = self:insert_html(tag)
      if not self:in_template() then self.form = entry end
    elseif rule == "plaintext" then
      self:close_paragraph()
      self:insert_html(tag)
      self.reading = "plaintext"
    elseif rule == "button" then
      if self:in_scope("button", "any") then
        self:imply()
        self:pop_until("button")
      end
      self:reconstruct()
      self:insert_html(tag)
      self.frameset_ok = false
    elseif rule == "nobr" then
      self:reconstruct()
      if self:in_scope("nobr", "any") then
        self:adopt("nobr")
        self:reconstruct()
      end
      self:list(self:insert_html(tag))
    elseif rule == "object" then
      self:reconstruct()
      self:insert_html(tag)
      self:mark()
      self.frameset_ok = false
    elseif rule == "input" then
      if self:in_select() then return end
      if self:in_scope("select", "any") then self:pop_until("select") end
      self:reconstruct()
      self:insert_void(tag)
      if not has_type_hidden(tag.attributes) then self.frameset_ok = false end
    elseif rule == "param" then
      self:insert_void(tag)
    elseif rule == "hr" then
      self:close_paragraph()
      if self:in_scope("select", "any") then self:imply() end
      self:insert_void(tag)
      self.frameset_ok = false
    elseif rule == "image" then
      self:start({ name = "img", attributes = tag.attributes, closes = tag.closes })
    elseif rule == "textarea" then
      self:read_text(tag, "rcdata")
      self.skip_newline = true
      self.frameset_ok = false
    elseif rule == "xmp" then
      self:close_paragraph()
      self:reconstruct()
      self.frameset_ok = false
      self:read_text(tag, "rawtext")
    elseif rule == "iframe" then
      self.frameset_ok = false
      self:read_text(tag, "rawtext")
    elseif rule == "noembed" then
      self:read_text(tag, "rawtext")
    elseif rule == "select" then
      if self:in_select() then return end
      if self:in_scope("select", "any") then
        self:pop_until("select")
        return
      end
      self:reconstruct()
      self:insert_html(tag)
      self.frameset_ok = false
    elseif rule == "option" then
      if self:in_scope("select", "any") then
        self:imply("optgroup")
      elseif self:current().html and self:current().name == "option" then
        self:pop()
      end
      self:reconstruct()
      self:insert_html(tag)
    elseif rule == "optgroup" then
      if self:in_scope("select", "any") then
        self:imply()
      elseif self:current().html and self:current().name == "option" then
        self:pop()
      end
      self:reconstruct()
      self:insert_html(tag)
    elseif rule == "ruby" or rule == "rubytext" then
      if self:in_scope("ruby", "any") then self:imply(if rule == "ruby" then nil else "rtc" end) end
      self:insert_html(tag)
    elseif rule == "math" or rule == "svg" then
      self:reconstruct()
      self:insert_foreign(tag, if rule == "math" then "math" else "svg" end)
    elseif rule == "html" then
      if self:count("template") == 0 then self:add_attributes(self.stack[1]!.node, tag) end
    elseif rule == "body" then
      local second = self.stack[2]
      if second == nil or not second.html or second.name ~= "body" or self:count("template") > 0 then
        return
      end
      self.frameset_ok = false
      self:add_attributes(second.node, tag)
    elseif rule == "frameset" then
      local second = self.stack[2]
      if second == nil or not second.html or second.name ~= "body" or not self.frameset_ok then
        return
      end
      self:detach(second)
      while #self.stack > 1 do self:pop() end
      self:insert_html(tag)
      self.mode = "in frameset"
    else -- "ignored": a part of a table or of a page where it cannot stand
      return
    end
  end

  --- Returns whether the fragment context is a `<select>`.
  function in_select(self): boolean
    local context = self.context
    return context ~= nil and context.html and context.name == "select"
  end

  --- Closes the open table if one is in scope, and returns whether one was closed.
  function close_table(self): boolean
    if not self:in_scope("table", "table") then return false end
    self:pop_until("table")
    self:reset_mode()
    return true
  end

  function start_table(self, tag: Tag)
    local name = tag.name
    if name == "caption" then
      self:pop_back_to(TABLE_CONTEXT)
      self:mark()
      self:insert_html(tag)
      self.mode = "in caption"
    elseif name == "colgroup" or name == "col" then
      self:pop_back_to(TABLE_CONTEXT)
      self.mode = "in column group"
      if name == "colgroup" then
        self:insert_html(tag)
      else
        self:insert_named("colgroup")
        self:start(tag)
      end
    elseif TABLE_BODIES[name] == true then
      self:pop_back_to(TABLE_CONTEXT)
      self:insert_html(tag)
      self.mode = "in table body"
    elseif name == "tr" or CELLS[name] == true then
      self:pop_back_to(TABLE_CONTEXT)
      self:insert_named("tbody")
      self.mode = "in table body"
      self:start(tag)
    elseif name == "table" then
      if self:close_table() then self:start(tag) end
    elseif name == "style" or name == "script" or name == "template" then
      self:start_head(tag)
    elseif name == "input" and has_type_hidden(tag.attributes) then
      self:insert_void(tag)
    elseif name == "form" then
      if self:in_template() then
        self:insert_void(tag)
      elseif self.form == nil then
        self.form = self:insert_html(tag)
        self:pop()
      end
    else
      self.fostering = true
      self:start_body(tag)
      self.fostering = false
    end
  end

  --- Closes the open caption, row or cell if one is in scope, and returns whether one was closed.
  function close_caption(self): boolean
    if not self:in_scope("caption", "table") then return false end
    self:imply()
    self:pop_until("caption")
    self:clear_to_marker()
    self.mode = "in table"
    return true
  end

  function close_row(self): boolean
    if not self:in_scope("tr", "table") then return false end
    self:pop_back_to(ROW_CONTEXT)
    self:pop()
    self.mode = "in table body"
    return true
  end

  function close_table_body(self): boolean
    if not self:any_in_scope(TABLE_BODIES, "table") then return false end
    self:pop_back_to(BODY_CONTEXT)
    self:pop()
    self.mode = "in table"
    return true
  end

  function close_cell(self)
    self:imply()
    self:pop_to(CELLS)
    self:clear_to_marker()
    self.mode = "in row"
  end

  --- Handles a start tag using the HTML rules.
  function start(self, tag: Tag)
    local mode = self.mode
    local name = tag.name
    if mode == "in body" then
      self:start_body(tag)
    elseif mode == "in cell" or mode == "in caption" then
      if TABLE_TAGS[name] ~= true then
        self:start_body(tag)
      elseif mode == "in cell" then
        self:close_cell()
        self:start(tag)
      elseif self:close_caption() then
        self:start(tag)
      end
    elseif mode == "in row" then
      if CELLS[name] == true then
        self:pop_back_to(ROW_CONTEXT)
        self:insert_html(tag)
        self.mode = "in cell"
        self:mark()
      elseif TABLE_TAGS[name] == true then
        if self:close_row() then self:start(tag) end
      else
        self:start_table(tag)
      end
    elseif mode == "in table body" then
      if name == "tr" then
        self:pop_back_to(BODY_CONTEXT)
        self:insert_html(tag)
        self.mode = "in row"
      elseif CELLS[name] == true then
        self:pop_back_to(BODY_CONTEXT)
        self:insert_named("tr")
        self.mode = "in row"
        self:start(tag)
      elseif TABLE_TAGS[name] == true then
        if self:close_table_body() then self:start(tag) end
      else
        self:start_table(tag)
      end
    elseif mode == "in table" then
      self:start_table(tag)
    elseif name == "html" and mode ~= "initial" and mode ~= "before html" and mode ~= "in template" then
      self:start_body(tag)
    elseif mode == "before html" and name == "html" then
      self:open_html(tag)
    elseif mode == "before head" and name == "head" then
      self:open_head(tag)
    elseif mode == "in head" and name == "noscript" then
      self:insert_html(tag)
      self.mode = "in head noscript"
    elseif mode == "in head" and START_RULES[name] == "head" then
      self:start_head(tag)
    elseif mode == "in head noscript" and START_RULES[name] == "head" and name ~= "base" and name ~= "script" and
        name ~= "template" and name ~= "title" then
      self:start_head(tag)
    elseif mode == "in head noscript" and name == "noscript" then
      return
    elseif (mode == "in head" or mode == "in head noscript" or mode == "after head") and name == "head" then
      return
    elseif mode == "after head" and name == "body" then
      self:insert_html(tag)
      self.frameset_ok = false
      self.mode = "in body"
    elseif mode == "after head" and name == "frameset" then
      self:insert_html(tag)
      self.mode = "in frameset"
    elseif mode == "after head" and START_RULES[name] == "head" then
      local head = self.head!
      self:push(head)
      self:start_head(tag)
      self:remove(head)
    elseif mode == "in template" then
      if START_RULES[name] == "head" then
        self:start_head(tag)
        return
      end
      local then_in: Mode = "in body"
      if name == "col" then
        then_in = "in column group"
      elseif name == "tr" then
        then_in = "in table body"
      elseif CELLS[name] == true then
        then_in = "in row"
      elseif TABLE_TAGS[name] == true then
        then_in = "in table"
      end
      table.remove(self.templates)
      self.templates[#self.templates + 1] = then_in
      self.mode = then_in
      self:start(tag)
    elseif mode == "in column group" then
      if name == "col" then
        self:insert_void(tag)
      elseif name == "template" then
        self:start_head(tag)
      elseif self:close_colgroup() then
        self:start(tag)
      end
    elseif mode == "in frameset" or mode == "after frameset" or mode == "after after frameset" then
      if name == "noframes" then
        self:start_head(tag)
      elseif mode == "in frameset" and name == "frameset" then
        self:insert_html(tag)
      elseif mode == "in frameset" and name == "frame" then
        self:insert_void(tag)
      end
    else
      self:leave()
      self:start(tag)
    end
  end

  function close_colgroup(self): boolean
    if not self:current().html or self:current().name ~= "colgroup" then return false end
    self:pop()
    self.mode = "in table"
    return true
  end

  -- End tags.

  function end_template(self)
    if self:count("template") == 0 then return end
    while self:current().html and IMPLIED_ALL[self:current().name] == true do self:pop() end
    self:pop_until("template")
    self:clear_to_marker()
    table.remove(self.templates)
    self:reset_mode()
  end

  function end_body(self, name: string)
    local rule = START_RULES[name]
    if name == "p" then
      if not self:in_scope("p", "button") then self:insert_named("p") end
      self:close_paragraph()
    elseif END_BLOCKS[name] == true or rule == "object" then
      if not self:in_scope(name, "any") then return end
      self:imply()
      self:pop_until(name)
      if rule == "object" then self:clear_to_marker() end
    elseif rule == "link" or rule == "format" or rule == "nobr" then
      self:adopt(name)
    elseif rule == "item" or rule == "definition" then
      if not self:in_scope(name, if rule == "item" then "item" else "any" end) then return end
      self:imply(name)
      self:pop_until(name)
    elseif rule == "heading" then
      if not self:any_in_scope(HEADINGS, "any") then return end
      self:imply()
      self:pop_to(HEADINGS)
    elseif name == "body" or name == "html" then
      if not self:in_scope("body", "any") then return end
      self.mode = "after body"
      if name == "html" then self:finish(name) end
    elseif name == "form" then
      if self:in_template() then
        if not self:in_scope("form", "any") then return end
        self:imply()
        self:pop_until("form")
        return
      end
      local form = self.form
      self.form = nil
      if form == nil or not form.open or not self:in_scope("form", "any") then return end
      self:imply()
      self:remove(form)
    elseif name == "br" then
      self:start_body({ name = "br", attributes = {}, closes = false })
    elseif name == "template" then
      self:end_template()
    else
      self:end_plain(name)
    end
  end

  function end_table(self, name: string)
    if name == "table" then
      self:close_table()
    elseif name == "template" then
      self:end_template()
    elseif TABLE_TAGS[name] ~= true and name ~= "body" and name ~= "html" then
      self.fostering = true
      self:end_body(name)
      self.fostering = false
    end
  end

  --- Handles an end tag using the HTML rules.
  function finish(self, name: string)
    local mode = self.mode
    if mode == "in body" then
      self:end_body(name)
    elseif mode == "initial" then
      self:leave()
      self:finish(name)
    elseif mode == "text" then
      self:pop()
      self.mode = self.original
    elseif mode == "in cell" then
      if CELLS[name] == true then
        if self:in_scope(name, "table") then
          self:imply()
          self:pop_until(name)
          self:clear_to_marker()
          self.mode = "in row"
        end
      elseif name == "table" or name == "tr" or TABLE_BODIES[name] == true then
        if self:in_scope(name, "table") then
          self:close_cell()
          self:finish(name)
        end
      elseif TABLE_TAGS[name] ~= true and name ~= "body" and name ~= "html" then
        self:end_body(name)
      end
    elseif mode == "in caption" then
      if name == "caption" then
        self:close_caption()
      elseif name == "table" then
        if self:close_caption() then self:finish(name) end
      elseif TABLE_TAGS[name] ~= true and name ~= "body" and name ~= "html" then
        self:end_body(name)
      end
    elseif mode == "in row" then
      if name == "tr" then
        self:close_row()
      elseif name == "table" or (TABLE_BODIES[name] == true and self:in_scope(name, "table")) then
        if self:close_row() then self:finish(name) end
      else
        self:end_table(name)
      end
    elseif mode == "in table body" then
      if TABLE_BODIES[name] == true then
        if self:in_scope(name, "table") then self:close_table_body() end
      elseif name == "table" then
        if self:close_table_body() then self:finish(name) end
      else
        self:end_table(name)
      end
    elseif mode == "in table" then
      self:end_table(name)
    elseif name == "template" and mode ~= "before html" and mode ~= "before head" and
        mode ~= "in head noscript" then
      if mode == "after body" or mode == "after after body" then
        self:leave()
        self:finish(name)
      elseif mode ~= "in frameset" and mode ~= "after frameset" and mode ~= "after after frameset" then
        self:end_template()
      end
    elseif mode == "in head" and name == "head" then
      self:pop()
      self.mode = "after head"
    elseif mode == "in head noscript" and name == "noscript" then
      self:leave()
    elseif mode == "after body" and name == "html" then
      if self.context == nil then self.mode = "after after body" end
    elseif mode == "after body" or mode == "after after body" then
      self:leave()
      self:finish(name)
    elseif mode == "in column group" then
      if name == "colgroup" then
        self:close_colgroup()
      elseif name ~= "col" and self:close_colgroup() then
        self:finish(name)
      end
    elseif mode == "in frameset" then
      if name == "frameset" and #self.stack > 1 then
        self:pop()
        if self.context == nil and self:current().name ~= "frameset" then
          self.mode = "after frameset"
        end
      end
    elseif mode == "after frameset" then
      if name == "html" then self.mode = "after after frameset" end
    elseif mode == "in template" or mode == "after after frameset" then
      return
    elseif name == "br" or (mode ~= "in head noscript" and (name == "body" or name == "html" or name == "head")) then
      if mode == "after head" and name == "head" then return end
      -- Creates the missing start-of-page elements and reads the tag again.
      self:leave()
      self:finish(name)
    end
  end

  -- Text.

  function text_body(self, text: string)
    if text:find("\0", 1, true) ~= nil then text = (text:gsub("%z", "")) end
    if text == "" then return end
    self:reconstruct()
    self:insert_text(text)
    if self.frameset_ok and text:find("[^ \t\n\f\r]") ~= nil then self.frameset_ok = false end
  end

  --- Handles text using the HTML rules.
  function text(self, text: string)
    local at = 1
    while at <= #text do
      local mode = self.mode
      if mode == "in body" or mode == "in cell" or mode == "in caption" or mode == "in template" then
        self:text_body(text:sub(at))
        return
      elseif mode == "text" then
        self:insert_text(text:sub(at))
        return
      elseif mode == "in table text" then
        self.pending[#self.pending + 1] = text:sub(at)
        return
      elseif mode == "in table" or mode == "in table body" or mode == "in row" then
        if self:current().html and TABLE_PARTS[self:current().name] == true then
          self.original = mode
          self.mode = "in table text"
        else
          self.fostering = true
          self:text_body(text:sub(at))
          self.fostering = false
          return
        end
      else
        -- The other modes tell spaces from the rest.
        local stop = text:find("[^ \t\n\f\r]", at) or (#text + 1)
        if stop > at then
          local spaces = text:sub(at, stop - 1)
          if mode == "after body" or mode == "after after body" or mode == "after after frameset" then
            self:text_body(spaces)
          elseif mode ~= "initial" and mode ~= "before html" and mode ~= "before head" then
            self:insert_text(spaces)
          end
          at = stop
        elseif mode == "in frameset" or mode == "after frameset" or mode == "after after frameset" or
            (mode == "in column group" and not self:close_colgroup()) then
          at = text:find("[ \t\n\f\r]", at) or (#text + 1)
        elseif mode ~= "in column group" then
          self:leave()
        end
      end
    end
  end

  --- Flushes pending table text, placing it before the table unless it is all spaces.
  function flush_table_text(self)
    if self.mode ~= "in table text" then return end
    self.mode = self.original
    local text = table.concat(self.pending):gsub("%z", "")
    self.pending = {}
    if text:find("[^ \t\n\f\r]") ~= nil then
      self.fostering = true
      self:text_body(text)
      self.fostering = false
    else
      self:insert_text(text)
    end
  end

  -- SVG and MathML.

  --- Returns the element that governs how the next token is read, using the context element when only the root is
  --- open.
  function adjusted(self): Open?
    if #self.stack == 1 and self.context ~= nil then return self.context end
    return self.stack[#self.stack]
  end

  function start_any(self, tag: Tag)
    local at = self:adjusted()
    local name = tag.name
    if at == nil or at.html or at.holds_html or (at.holds_text and name ~= "mglyph" and name ~= "malignmark") or
        (name == "svg" and at.node.namespace == "math" and at.name == "annotation-xml") then
      self:start(tag)
      return
    end
    if BREAKS_OUT[name] == true or (name == "font" and
        (tag.attributes["color"] ~= nil or tag.attributes["face"] ~= nil or tag.attributes["size"] ~= nil)) then
      self:break_out()
      self:start(tag)
      return
    end
    self:insert_foreign(tag, at.node.namespace)
  end

  function break_out(self)
    while #self.stack > 1 do
      local entry = self:current()
      if entry.html or entry.holds_html or entry.holds_text then return end
      self:pop()
    end
  end

  function end_any(self, name: string)
    local at = self:adjusted()
    if at == nil or at.html then
      self:finish(name)
      return
    end
    if name == "br" or name == "p" then
      self:break_out()
      self:finish(name)
      return
    end
    local stack = self.stack
    if #stack == 1 then return end
    local cost = 1 + #name // BYTES_A_STEP
    for i = #stack, 1, -1 do
      self.left = self.left - cost
      local entry = stack[i]!
      if entry.html then
        self:finish(name)
        return
      end
      if entry.lower == name then
        while #stack >= i do self:pop() end
        return
      end
    end
  end

  function text_any(self, text: string)
    local at = self:adjusted()
    if at == nil or at.html or at.holds_text or at.holds_html then
      self:text(text)
      return
    end
    if self.frameset_ok and text:find("[^ \t\n\f\r%z]") ~= nil then self.frameset_ok = false end
    self:insert_text((text:gsub("%z", "\u{FFFD}")))
  end

  -- The rest.

  --- Inserts a comment or processing instruction.
  function aside(self, node: HtmlTree.Node)
    local mode = self.mode
    local at = self:adjusted()
    if at ~= nil and not at.html then
      self:insert(node, self:place())
    elseif at == nil or mode == "after after body" or mode == "after after frameset" then
      self:insert(node, { parent = self.document })
    elseif mode == "after body" then
      self:insert(node, { parent = self.stack[1]!.node })
    else
      self:insert(node, self:place())
    end
  end

  function doctype(self, name: string?, public: string?, system: string?, forced: boolean)
    if self.mode ~= "initial" then return end
    self:insert({ kind = "doctype", name = name or "", public = public or "", system = system or "" },
      { parent = self.document })
    self.quirks = has_quirks(name, public, system, forced)
    self.mode = "before html"
  end

  --- Finishes the document at end of input, creating required page elements and closing open templates.
  function stop(self)
    if self.mode == "text" then
      self:pop()
      self.mode = self.original
    end
    while self:count("template") > 0 do
      self:pop_until("template")
      self:clear_to_marker()
      table.remove(self.templates)
      self:reset_mode()
    end
    local mode = self.mode
    while mode == "initial" or mode == "before html" or mode == "before head" or mode == "in head" or
        mode == "in head noscript" or mode == "after head" do
      self:leave()
      mode = self.mode
    end
    for text, pieces in pairs(self.pieces) do
      text.text = table.concat(pieces)
    end
  end

  --- Reads `text` and returns whether it stayed within the step budget.
  function read(self, text: string): boolean
    local at = if text:sub(1, 3) == "\u{FEFF}" then 4 else 1 end
    while true do
      local adjusted = self:adjusted()
      local reading = self.reading
      if reading == "data" and adjusted ~= nil and not adjusted.html then reading = "foreign" end
      local kind, after, name, flag, attributes, public, system = raw.next(text, at, reading, self.reading_tag)
      if kind == nil then break end
      at = after
      local skip = self.skip_newline
      if kind == "text" then
        local piece = name!
        if piece ~= "" then
          self.skip_newline = false
          if skip and piece:sub(1, 1) == "\n" then piece = piece:sub(2) end
          self:text_any(piece)
        end
      else
        self.skip_newline = false
        self:flush_table_text()
        if kind == "start" then
          self:start_any({ name = name!, attributes = attributes!, closes = flag! })
        elseif kind == "end" then
          self.reading = "data"
          self:end_any(name!)
        elseif kind == "comment" then
          self:aside({ kind = "comment", text = name! })
        elseif kind == "instruction" then
          self:aside({ kind = "instruction", target = name!, data = public! })
        else
          self:doctype(name, public, system, flag!)
        end
      end
      if self.left < 0 then return false end
    end
    self:flush_table_text()
    self:stop()
    return self.left >= 0
  end
end

--- Tokenizer mode for elements whose content is read as text.
local INSIDE <const>: {string: raw.Mode} = {
  title = "rcdata", textarea = "rcdata", style = "rawtext", xmp = "rawtext", iframe = "rawtext", noembed = "rawtext",
  noframes = "rawtext", script = "script", plaintext = "plaintext",
}

--- Reads `text` as an HTML page, or as the content of the element named by `inside`. Fails only when `text` takes far
--- more work than a normal page of its length.
function HtmlTree.read(text: string, opts?: HtmlTree.Options): (HtmlTree.Document) | (nil, Failure)
  local document: Document = { kind = "document", children = {} }
  local inside = if opts ~= nil then opts.inside else nil end
  local context: Open? = nil
  if inside ~= nil then
    local lower = inside:lower()
    local given = lower:match("^svg ") or lower:match("^math ") or ""
    local name = lower:sub(#given + 1)
    if name:find("^%l[^%s/>]*$") == nil then
      error(("HtmlTree.read: inside is %q, not the name of an element"):format(inside), 2)
    end
    local space: Namespace = "html"
    if given == "svg " or (given == "" and name == "svg") then
      space = "svg"
      name = SVG_ELEMENTS[name] or name
    elseif given == "math " or (given == "" and name == "math") then
      space = "math"
    end
    local node: Element = { kind = "element", name = name, attributes = {}, children = {}, namespace = space }
    context = open_of(node, document)
  end
  local builder: Builder = {
    document = document, context = context, stack = {}, counts = {}, formatting = {}, templates = {},
    mode = "initial", original = "initial", head = nil, form = nil, frameset_ok = true, quirks = false,
    fostering = false, skip_newline = false, reading = "data", reading_tag = "", pending = {}, pieces = {},
    left = STEPS + STEPS_A_BYTE * #text,
  }
  if context ~= nil then
    builder:open_html({ name = "html", attributes = {}, closes = false })
    if context.html then
      builder.reading = INSIDE[context.name] or "data"
      if context.name == "template" then builder.templates[1] = "in template" end
      if context.name == "form" then builder.form = context end
    end
    builder:reset_mode()
  end
  if not builder:read(text) then
    return nil, Failure.new("html: the text takes too much work to read for its length")
  end
  if context ~= nil then
    return { kind = "document", children = builder.stack[1]!.node.children }
  end
  return document
end

--- Returns the elements inside `node` in start-tag order, excluding `node` itself. If `name` is given, returns only
--- elements with that name; the first is `HtmlTree.elements(page, "main")[1]`. SVG shares some element names with
--- HTML, such as `<title>` and `<a>`, so check `namespace` to tell them apart.
function HtmlTree.elements(node: HtmlTree.Element | HtmlTree.Document, name?: string): {HtmlTree.Element}
  local found: mut {Element} = {}
  -- Elements left to visit, with the next one at the end.
  local rest: mut {Element} = {}
  local children = node.children
  while true do
    for i = #children, 1, -1 do
      local child = children[i]
      if child.kind == "element" then rest[#rest + 1] = child end
    end
    local element = table.remove(rest)
    if element == nil then return found end
    if name == nil or element.name == name then found[#found + 1] = element end
    children = element.children
  end
end

--- Writes text as a page shows it: spaces run together, and lines broken where a block begins or ends.
local class Writer
  out: mut {string}
  --- What goes ahead of the next words, where there are any: line feeds, else tabs, else a space.
  mut lines: integer
  mut tabs: integer
  mut space: boolean

  function add(self, words: string)
    if #self.out > 0 or self.tabs > 0 then
      local gap = if self.space then " " else "" end
      if self.tabs > 0 then gap = ("\t"):rep(self.tabs) end
      if #self.out > 0 and self.lines > 0 then
        gap = ("\n"):rep(self.lines) .. if self.tabs > 0 then gap else "" end
      end
      self.out[#self.out + 1] = gap
    end
    self.out[#self.out + 1] = words
    self.lines, self.tabs, self.space = 0, 0, false
  end

  --- Writes the words of `text` with collapsed spaces.
  function words(self, text: string)
    local from = text:find("[^ \t\n\f\r]")
    if from == nil then
      if text ~= "" then self.space = true end
      return
    end
    if from > 1 then self.space = true end
    local shown = text:sub(from):gsub("[ \t\n\f\r]+", " ")
    local ends = shown:sub(-1) == " "
    self:add(if ends then shown:sub(1, -2) else shown end)
    self.space = ends
  end

  --- Writes `text` preserving its spaces, turning trailing line feeds into pending line breaks.
  function verbatim(self, text: string)
    local stop = #text
    while stop > 0 and text:byte(stop) == 10 do stop = stop - 1 end
    if stop > 0 then self:add(text:sub(1, stop)) end
    self.lines = self.lines + #text - stop
  end

  --- Marks the boundary of a block element, ensuring at least `lines` line feeds before the next text.
  function edge(self, lines: integer)
    self.lines = math.max(self.lines, lines)
    self.tabs = 0
    self.space = false
  end
end

--- An element whose nodes are being shown.
local record Shown
  children: {HtmlTree.Node}
  name: string
  mut at: integer
end

--- Returns the visible text of `node`. Spaces and line feeds collapse as on a page, each block stands on its own
--- lines, paragraphs have an empty line between them, and a `<pre>` stays as it is. Each cell of a row after the
--- first gets a leading tab, unless it begins with a block. Pass the `<pre>` itself rather than a `<code>` inside it,
--- because a `<code>` collapses its lines.
---
--- Parts a page does not show are omitted: its head, scripts, styles, templates, what stands in for a film, and any
--- element with the `hidden` attribute. `node` itself is never omitted, so a `<title>` gives its text, and a
--- `<script>` or `<style>` gives its text as it is. No style is read, so text that a style hides is shown, along with
--- the contents of a closed `<details>`.
function HtmlTree.text(node: HtmlTree.Element | HtmlTree.Document): string
  if node.kind == "element" and (INSIDE[node.name] == "script" or INSIDE[node.name] == "rawtext") then
    local parts: mut {string} = {}
    for _, child in ipairs(node.children) do
      if child.kind == "text" then parts[#parts + 1] = child.text end
    end
    return table.concat(parts)
  end
  local writer: Writer = { out = {}, lines = 0, tabs = 0, space = false }
  local kept = if node.kind == "element" and ShownElements.KEEPS_SPACES[node.name] == true then 1 else 0 end
  local open: mut {Shown} = { { children = node.children, name = "", at = 0 } }
  while true do
    local shown = open[#open]
    if shown == nil then break end
    shown.at = shown.at + 1
    local child = shown.children[shown.at]
    local name = shown.name
    if child == nil then
      table.remove(open)
      if ShownElements.KEEPS_SPACES[name] == true then kept = kept - 1 end
      if name == "td" or name == "th" then
        writer.tabs = writer.tabs + 1
      elseif name == "p" or ShownElements.BLOCKS[name] == true then
        writer:edge(if name == "p" then 2 else 1 end)
      end
    elseif child.kind == "text" then
      if kept > 0 then writer:verbatim(child.text) else writer:words(child.text) end
    elseif child.kind == "element" then
      if child.name == "br" then
        writer.lines = writer.lines + 1
        writer.space = false
      elseif ShownElements.HIDDEN[child.name] ~= true and child.attributes["hidden"] == nil then
        if child.name == "p" or ShownElements.BLOCKS[child.name] == true then
          writer:edge(if child.name == "p" then 2 else 1 end)
        end
        if ShownElements.KEEPS_SPACES[child.name] == true then kept = kept + 1 end
        open[#open + 1] = { children = child.children, name = child.name, at = 0 }
      end
    end
  end
  return table.concat(writer.out)
end

return HtmlTree
