--- What to change in a page so that it shows newer HTML, and the script that does it there. What a person has open,
--- selected, typed or scrolled in the rest of the page stays.
---
---     local Html = require("cosmic.html")
---     local HtmlPatch = require("cosmic.html.patch")
---     local was = { Html.trust("<h1>Tea</h1>"), Html.trust("<p>It is</p>") }
---     local now = { was[1]!, Html.trust("<p>It is <b>hot</b>.</p>") }
---     local changes = HtmlPatch.changes(was, now)
---     -- as JSON: [{"from":5,"gone":0,"path":[1,0],"text":" "},{"nodes":[1,"<b>hot</b>."],"path":[1]}]
---
--- A program holds what a page shows as a list of pieces. Each piece is the HTML of one element, such as a paragraph or a
--- message. The program keeps the list that it sent last, makes the next one, and sends the page the changes between the
--- two as JSON. The first time it compares with `{}`. In the page, the element that shows the pieces holds nothing else.
--- It is an HTML element that such pieces may stand in: a `<tbody>` for pieces that are a `<tr>`.
---
---
---     import {apply} from './patch.js'; // HtmlPatch.SCRIPT
---     source.onmessage = event => apply(document.querySelector('main'), JSON.parse(event.data));
---
--- To show something else in the same place, empty the element and compare with `{}`. Do the same if `apply` throws,
--- which it does when something else changed the element.
---
--- A piece that is the same [`Html.SafeHtml`] value as before costs almost nothing. So keep the pieces that did not
--- change. [`Markdown.read`] with `before` says which blocks of a text those are.
---
--- An element stays the same element in the page when it has the same name and about the same place among its siblings. An
--- element that may move, or that stands among others like it, needs a `data-key`: a name of its own among its siblings.
--- The one with that key stays the same element, wherever it goes.
---
--- Only what differs in the HTML is changed. So a `<details>` that a person opened stays open until the program changes
--- its `open`. A field with the focus keeps what is typed in it, unless `keeps`, an option of `apply`, says otherwise: a
--- function that gets a field and returns whether its value stays.
---
--- The script needs no inline script and no inline style, so a strict Content-Security-Policy holds. A `<script>` in a
--- piece does not run.
--- @public
--- @computes

local Html = require("cosmic.html")
local HtmlTree = require("cosmic.html.tree")
local ShownElements = require("cosmic.html.shown")
local json = require("internal.cosmic.json")
local raw = require("internal.cosmic.tags")

local record HtmlPatch
  --- One change, for the script in the page. All that [`HtmlPatch.changes`] returned go there in one call: each `path` is
  --- that of the page before the first of them.
  record Change
    --- Where the node to change is: the number of its piece, then the number of a child in each node, all from 0. Not
    --- there for a change of the list of pieces.
    path?: {integer}
    --- For an element, the attributes to set. One that is false goes away.
    attributes?: {string: string | false}
    --- For a text, what comes in.
    text?: string
    --- For a text, where that comes in, from 0 in UTF-16 units.
    from?: integer
    --- For a text, how many units there go away.
    gone?: integer
    --- For an element, its children from the first on, or the pieces: a number `n` for the next `n` that stay, `-n` for
    --- the next `n` that leave their place, HTML for new ones, and `{ i }` for the one that was number `i`, from 0, and
    --- comes here. All that stand after those stay.
    nodes?: {integer | string | {integer}}
  end

  --- The script for the page, a JavaScript module that exports `apply(element, changes, options)`. Serve it as a file
  --- of type `text/javascript`.
  SCRIPT: string
end

local type Change = HtmlPatch.Change
local type Element = HtmlTree.Element
local type Node = HtmlTree.Node
local type Arranged = integer | string | {integer}

HtmlPatch.SCRIPT = [==[
// Makes the changes of HtmlPatch.changes (cosmic.html.patch) in a page.

let inert;

/** The nodes of `html` as the content of an element like `parent`. */
function read(parent, html) {
  // Nothing in this document loads or runs before it is in the page.
  inert ??= document.implementation.createHTMLDocument('');
  const box = inert.createElementNS(parent.namespaceURI, parent.localName);
  // Or the first new option would be chosen here, and stay so in the page.
  if (parent.localName === 'select') box.multiple = true;
  box.innerHTML = html;
  // Some browsers cut a long text in several.
  box.normalize();
  return [...box.childNodes];
}

/** The one element that the piece `html` is. Blanks may stand around it. */
function readPiece(root, html) {
  const [piece, ...more] = read(root, html).filter(node => node.nodeType !== Node.TEXT_NODE || /[^ \t\n\f\r]/.test(node.data));
  if (piece?.nodeType !== Node.ELEMENT_NODE || more.length) throw new Error(`a piece has to be one element: ${html.slice(0, 200)}`);
  return piece;
}

/** Whether something in `nodes` is or holds `other`. */
const within = (nodes, other) => nodes.some(node => node.contains(other));

/** Does `change`, which moves `moved`, and has the focus and the selection in them be as before. */
function moving(moved, change) {
  const at = getSelection(), {anchorNode, anchorOffset, focusNode, focusOffset} = at, active = document.activeElement, {selectionStart, selectionEnd, selectionDirection} = active;
  // While a text field has the focus, the selection of the page is only where the field stands.
  const selected = !active.matches('input, textarea') && (within(moved, anchorNode) || within(moved, focusNode));
  change();
  if (document.activeElement !== active && active.isConnected) {
    active.focus({preventScroll: true});
    if (typeof selectionStart === 'number') active.setSelectionRange(selectionStart, selectionEnd, selectionDirection);
  }
  if (selected && anchorNode.isConnected && focusNode.isConnected) {
    // An end outside of what moved may count children that are fewer now.
    const most = (node, offset) => Math.min(offset, (node.data ?? node.childNodes).length);
    at.setBaseAndExtent(anchorNode, most(anchorNode, anchorOffset), focusNode, most(focusNode, focusOffset));
  }
}

/** Has `children` of `parent` be as `nodes` says. `make` gives the nodes of new HTML. */
function arrange(parent, children, nodes, moved, make) {
  // A list of the page itself is slow to read after each change of it.
  const taken = new Set(moved), old = nodes.length > 8 || moved.length || nodes.some(one => one < -8) ? [...children] : children;
  let n = nodes.reduce((sum, one) => typeof one === 'number' ? sum + Math.abs(one) : sum, 0), next = old[n] ?? null;
  // From the end, so that the numbers of the nodes ahead stay right.
  for (const one of nodes.toReversed()) {
    if (typeof one === 'string') {
      const some = make(one);
      for (const node of some) parent.insertBefore(node, next);
      next = some[0];
    } else if (Array.isArray(one)) {
      const node = old[one[0]];
      if (parent.moveBefore) parent.moveBefore(node, next); else parent.insertBefore(node, next);
      next = node;
    } else if (one > 0) { n -= one; next = old[n]; }
    else for (let left = -one; left > 0; left--) { n--; if (!taken.has(old[n])) old[n].remove(); }
  }
}

/** Sets or takes away an attribute, and has a field show its new value unless it is `kept`. */
function set(element, name, value, kept) {
  const {localName} = element;
  if (!kept && localName === 'input') {
    if (name === 'checked') element.checked = value !== false;
    if (name === 'value' && element.type !== 'file') element.value = value || '';
  }
  if (!kept && localName === 'option' && name === 'selected') element.selected = value !== false;
  // Last, because a field such as a box writes its value to the attribute.
  if (value === false) element.removeAttribute(name); else element.setAttribute(name, value);
}

/**
 * Makes `changes` in `root`, whose children are the pieces and nothing else. What did not change stays the same element.
 * `keeps(field)` says whether a field keeps the value that it shows: by default the one with the focus does.
 */
export function apply(root, changes, {keeps = field => field.matches(':focus')} = {}) {
  const children = node => node === root ? node.children : node.childNodes;
  // The children of a node change after all that is in them, so each path is that of the page as it is now.
  const all = changes.map(change => {
    const node = (change.path ?? []).reduce((node, n) => children(node)[n], root), old = children(node);
    return {...change, node, moved: (change.nodes ?? []).filter(Array.isArray).map(([n]) => old[n])};
  });
  // The page is laid out to read these, so all are read before the first change and written after the last.
  const moved = all.flatMap(one => one.moved), scrolled = [];
  if (!Element.prototype.moveBefore) for (const node of moved) for (const one of node.querySelectorAll ? [node, ...node.querySelectorAll('*')] : []) if (one.scrollTop || one.scrollLeft) scrolled.push([one, one.scrollTop, one.scrollLeft]);
  // Read once, because that takes a time in proportion to the page after each change.
  const {anchorNode, focusNode} = moved.length ? getSelection() : {}, active = document.activeElement;
  /** What was chosen in each list that keeps it. */
  const choices = new Map();
  const choice = element => {
    const select = element.closest('select');
    if (select && !choices.has(select)) choices.set(select, select.options.length > 0 && keeps(select) && new Set(select.selectedOptions));
    return Boolean(choices.get(select));
  };
  for (const {node, attributes, text, from, gone, nodes, moved} of all) {
    if (attributes) for (const [name, value] of Object.entries(attributes)) {
      set(node, name, value, node.localName === 'input' ? keeps(node) : node.localName === 'option' && name === 'selected' && choice(node));
    }
    if (text !== undefined) node.replaceData(from, gone, text);
    if (nodes) {
      if (node !== root) choice(node);
      const change = () => arrange(node, children(node), nodes, moved, html => node === root ? [readPiece(root, html)] : read(node, html));
      if ([anchorNode, focusNode, active].some(one => within(moved, one))) moving(moved, change); else change();
    }
    const field = nodes ? node : node.parentNode;
    if (!attributes && field.localName === 'textarea' && !keeps(field)) field.value = field.defaultValue;
  }
  for (const [select, chosen] of choices) {
    if (chosen && !chosen.size) select.selectedIndex = -1;
    else if (chosen && [...chosen].some(one => one.isConnected)) for (const one of select.options) one.selected = chosen.has(one);
  }
  for (const [one, top, left] of scrolled) { one.scrollTop = top; one.scrollLeft = left; }
}
]==]

--- The deepest that a piece is compared. A browser makes no tree deeper than about 500, and has other parents there.
local MAX_DEPTH <const> = 200

--- What stands around the pieces that are parts of a table. A browser reads them nowhere else.
local AROUND <const>: {string: string} = {
  caption = "table", col = "colgroup", colgroup = "table", tbody = "table", td = "tr", tfoot = "table", th = "tr", thead = "table", tr = "tbody",
}

--- The elements whose text is written as it is.
local RAW <const> = ShownElements.set("iframe noembed noframes plaintext script style xmp")
--- The elements with no end tag.
local VOID <const> = ShownElements.set(
  "area base basefont bgsound br col embed frame hr img input keygen link meta param source track wbr")
--- Those that lose a line feed at their start.
local DROPS_LINE <const> = ShownElements.set("listing pre textarea")

--- One of the old or the new children to match: nodes with the same `id` are alike, and one can become another of the same
--- `sort`. One with a `key` has it in its `sort`.
local record Item
  id: string
  sort: string
  key: boolean
  --- Whether it is worth a move where it has no key.
  moves: boolean
end

--- Where a new child comes from: the number of the old one that it is, or 0, and whether that one stays where it is.
local record Origin
  mut from: integer
  mut stays: boolean
end

--- Marks as staying the longest run of `origins` whose old numbers go up.
local function mark_staying(origins: {Origin})
  -- `last[n]` ends the best run of n, and `ahead` has the one ahead of each in its run.
  local last: mut {integer: Origin} = {}
  local ahead: mut {Origin: Origin} = {}
  local longest = 0
  for _, origin in ipairs(origins) do
    if origin.from == 0 then continue end
    local low, high = 0, longest
    while low < high do
      local middle = (low + high + 1) // 2
      if last[middle]!.from < origin.from then low = middle else high = middle - 1 end
    end
    if low > 0 then ahead[origin] = last[low]! end
    last[low + 1] = origin
    longest = math.max(longest, low + 1)
  end
  local origin = last[longest]
  while origin ~= nil do
    origin.stays = true
    origin = ahead[origin]
  end
end

--- The numbers of the items of `old` from `low` to `high` by what `name` calls each, the lowest last. One that it calls
--- nil is left out.
local function by_name(old: {Item}, low: integer, high: integer, name: function(i: integer, one: Item): string?): mut {string: mut {integer}}
  local out: mut {string: mut {integer}} = {}
  for i = high, low, -1 do
    local called = name(i, old[i]!)
    if called ~= nil then
      local list = out[called]
      if list == nil then
        out[called] = { i }
      else
        list[#list + 1] = i
      end
    end
  end
  return out
end

--- Finds which of the `old` children each of the `new` ones is.
local function match_items(old: {Item}, new: {Item}): {Origin}
  local function name(_: integer, one: Item): string
    return if one.key then "k" .. one.sort else "i" .. one.id end
  end
  local free = by_name(old, 1, #old, name)
  local origins: mut {Origin} = {}
  for _, one in ipairs(new) do
    local list = free[name(0, one)]
    local from = if list ~= nil then table.remove(list) else nil end
    origins[#origins + 1] = { from = from or 0, stays = false }
  end
  mark_staying(origins)
  local used: mut {integer: boolean} = {}
  for j, origin in ipairs(origins) do
    if not origin.stays and not new[j]!.key and not new[j]!.moves then origin.from = 0 end
    used[origin.from] = true
  end
  -- Between two that stay, one that is left becomes the next old one of its sort.
  local start, low = 1, 1
  while start <= #new + 1 do
    local stop = start
    while stop <= #new and not origins[stop]!.stays do stop = stop + 1 end
    local high = if stop <= #new then origins[stop]!.from else #old + 1 end
    if stop > start and high > low then
      local left = by_name(old, low, high - 1, function(i: integer, one: Item): string?
        return if used[i] == true then nil else one.sort end
      end)
      local after = low - 1
      for j = start, stop - 1 do
        local origin = origins[j]!
        local list = if origin.from == 0 then left[new[j]!.sort] else nil end
        while list ~= nil and #list > 0 do
          local i = table.remove(list)!
          if i > after then
            origin.from, origin.stays, after = i, true, i
            break
          end
        end
      end
    end
    start, low = stop + 1, high + 1
  end
  return origins
end

--- What [`Change.nodes`] is for `origins`, or nil where all stay. `ahead` more stay ahead of the first of the `count` old
--- ones. `html` adds the HTML of the new ones from number `j` to number `last`, which stand side by side.
local function arranged(origins: {Origin}, count: integer, ahead: integer, html: function(out: mut {Arranged}, j: integer, last: integer)): {Arranged}?
  local out: mut {Arranged} = {}
  local run = 0
  --- Adds `n` nodes that stay, or `-n` that go.
  local function add(n: integer)
    if n == 0 then return end
    if run ~= 0 and (run > 0) ~= (n > 0) then
      out[#out + 1] = run
      run = 0
    end
    run = run + n
  end
  add(ahead)
  local at, other, j = 1, false, 1
  while j <= #origins do
    local origin = origins[j]!
    if origin.stays then
      if origin.from > at then other = true end
      add(at - origin.from)
      add(1)
      at = origin.from + 1
    else
      other = true
      if run ~= 0 then out[#out + 1] = run end
      run = 0
      if origin.from > 0 then
        out[#out + 1] = { ahead + origin.from - 1 }
      else
        local first = j
        while j < #origins and origins[j + 1]!.from == 0 do j = j + 1 end
        html(out, first, j)
      end
    end
    j = j + 1
  end
  add(at - 1 - count)
  if run ~= 0 then out[#out + 1] = run end
  return if other or at <= count then out else nil end
end

--- How many bytes `a` and `b` have alike at their start, or at their end, but at most `most`.
local function alike(a: string, b: string, most: integer, at_end: boolean): integer
  local same, high = 0, most
  while same < high do
    local middle = (same + high + 1) // 2
    local equal: boolean
    if at_end then
      equal = a:sub(#a - middle + 1, #a - same) == b:sub(#b - middle + 1, #b - same)
    else
      equal = a:sub(same + 1, middle) == b:sub(same + 1, middle)
    end
    if equal then same = middle else high = middle - 1 end
  end
  return same
end

--- Whether byte `at` of `text` is inside a character.
local function is_inside(text: string, at: integer): boolean
  local byte = text:byte(at)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

--- How many UTF-16 units `text` has.
local function units(text: string): integer
  local _, more = text:gsub("[\x80-\xBF]", "")
  local _, wide = text:gsub("[\xF0-\xF7]", "")
  return #text - more + wide
end

--- The change that makes the text `was` be `now`.
local function text_change(path: {integer}, was: string, now: string): Change
  local most = math.min(#was, #now)
  local first = alike(was, now, most, false)
  while first > 0 and (is_inside(was, first + 1) or is_inside(now, first + 1)) do
    first = first - 1
  end
  local last = alike(was, now, most - first, true)
  while last > 0 and (is_inside(was, #was - last + 1) or is_inside(now, #now - last + 1)) do
    last = last - 1
  end
  return { path = path, text = now:sub(first + 1, #now - last), from = units(was:sub(1, first)),
    gone = units(was:sub(first + 1, #was - last)) }
end

--- A node and its children, with a number that is the same for all nodes that are alike.
local record Shape
  node: Node
  number: integer
  children: {Shape}
end

--- What an element has in common with those that it can become. A field of another type is another field.
local function sort_of(node: Element): string
  local type_ = if node.name == "input" then (node.attributes["type"] or ""):lower() else "" end
  return table.concat({ node.namespace, node.name, type_, node.attributes["data-key"] or "" }, " ")
end

--- Compares two pieces.
local class Comparison
  --- The changes found.
  changes: mut {Change}
  --- The number of each different node, by what it is.
  numbers: mut {string: integer}
  mut count: integer
  --- Whether the piece can only be replaced as a whole.
  mut fails: boolean

  --- Reads what `node`, which is `depth` deep, is.
  function shape(self, node: Node, depth: integer): Shape
    local parts: mut {string} = { node.kind }
    local children: mut {Shape} = {}
    if depth > MAX_DEPTH then
      self.fails = true
    elseif node.kind == "text" or node.kind == "comment" then
      parts[#parts + 1] = node.text
    elseif node.kind == "element" then
      parts[#parts + 1] = node.namespace .. " " .. node.name
      local names: mut {string} = {}
      for name in pairs(node.attributes) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        local value = node.attributes[name]!
        parts[#parts + 1] = ("%d %d "):format(#name, #value) .. name .. value
      end
      parts[#parts + 1] = ">"
      for _, child in ipairs(node.children) do
        local its = self:shape(child, depth + 1)
        children[#children + 1] = its
        -- A lone `</p>` or `</br>` in a `<foreignObject>` makes one of these there, but in Firefox it ends the `<svg>`.
        if node.namespace ~= "html" and child.kind == "element" and (child.name == "p" or child.name == "br") and #child.children == 0 then
          self.fails = true
        end
        parts[#parts + 1] = tostring(its.number)
      end
    else
      -- A browser may make something else of it.
      self.fails = true
    end
    local all = table.concat(parts, "\0")
    local known = self.numbers[all]
    if known == nil then
      known = self.count + 1
      self.count = known
      self.numbers[all] = known
    end
    return { node = node, number = known, children = children }
  end

  --- What `html` holds inside an element, or nil.
  function read(self, html: string, within: string): {Shape}?
    if utf8.len(html) == nil then return nil end
    local tree = HtmlTree.read(html, { inside = within })
    if tree == nil then return nil end
    local out: mut {Shape} = {}
    for _, node in ipairs(tree.children) do
      local its = self:shape(node, 1)
      out[#out + 1] = its
    end
    return out
  end

  --- The one element that the piece `html` is, or nil. Blanks may stand around it.
  function piece(self, html: string, within: string): Shape?
    local found: Shape? = nil
    for _, one in ipairs(self:read(html, within) or {}) do
      local node = one.node
      if node.kind == "text" and node.text:find("[^ \t\n\f\r]") == nil then continue end
      if found ~= nil then return nil end
      found = one
    end
    return found
  end

  --- Adds the HTML of `node` to `out`.
  function write(self, out: mut {string}, node: Node, within: string)
    if node.kind == "text" then
      local text = if RAW[within] == true then node.text else Html.raw(Html.escape(node.text)) end
      out[#out + 1] = text
    elseif node.kind == "comment" then
      out[#out + 1] = "<!--" .. node.text .. "-->"
    elseif node.kind == "element" then
      local name = node.name
      out[#out + 1] = "<" .. name
      for attribute, value in pairs(node.attributes) do
        local text = Html.raw_attr(Html.escape_attr(value))
        out[#out + 1] = " " .. attribute .. '="' .. text .. '"'
      end
      out[#out + 1] = ">"
      local html = node.namespace == "html"
      if html and VOID[name] == true then return end
      local first = node.children[1]
      if html and DROPS_LINE[name] == true and first ~= nil and first.kind == "text" and first.text:sub(1, 1) == "\n" then
        out[#out + 1] = "\n"
      end
      for _, child in ipairs(node.children) do
        self:write(out, child, if html then name else "" end)
      end
      out[#out + 1] = "</" .. name .. ">"
    end
  end

  --- The HTML of `children`, new ones of `parent` that stand side by side. Not each tree has HTML that reads as that
  --- tree, such as a text with a carriage return: the piece fails then.
  function html(self, parent: Element, children: {Shape}): string
    local html = parent.namespace == "html"
    local out: mut {string} = {}
    for _, child in ipairs(children) do
      self:write(out, child.node, if html then parent.name else "" end)
    end
    local text = table.concat(out)
    local within = if html then parent.name else parent.namespace .. " " .. parent.name end
    local again = if within:find("^%l[%w ]*$") ~= nil then self:read(text, within) else nil end
    if again == nil or #again ~= #children then
      self.fails = true
      return text
    end
    for i, child in ipairs(children) do
      if again[i]!.number ~= child.number then self.fails = true end
    end
    return text
  end

  --- Finds what makes the node `was`, which is at `path`, be `now`. Returns false for two that are of different sorts.
  function compare(self, path: {integer}, was: Shape, now: Shape): boolean
    local before, after = was.node, now.node
    if before.kind == "text" and after.kind == "text" then
      local change = text_change(path, before.text, after.text)
      self.changes[#self.changes + 1] = change
      return true
    end
    if before.kind ~= "element" or after.kind ~= "element" or sort_of(before) ~= sort_of(after) then
      return false
    end
    -- What a template holds is no child of it in a browser.
    if before.name == "template" then self.fails = true end
    local attributes: mut {string: string | false} = {}
    for name, value in pairs(after.attributes) do
      if before.attributes[name] ~= value then attributes[name] = value end
    end
    for name in pairs(before.attributes) do
      if after.attributes[name] == nil then attributes[name] = false end
    end
    for name in pairs(attributes) do
      -- `xlink:href` has a namespace, and a script cannot set each name that HTML can.
      if name:find("^[%a_][%w_.-]*$") == nil then self.fails = true end
    end
    if next(attributes) ~= nil then
      self.changes[#self.changes + 1] = { path = path, attributes = attributes }
    end

    local first, old_last, new_last = 1, #was.children, #now.children
    while first <= old_last and first <= new_last and was.children[first]!.number == now.children[first]!.number do
      first = first + 1
    end
    while old_last >= first and new_last >= first and was.children[old_last]!.number == now.children[new_last]!.number do
      old_last, new_last = old_last - 1, new_last - 1
    end
    local function items(children: {Shape}, last: integer): {Item}
      local out: mut {Item} = {}
      for i = first, last do
        local node = children[i]!.node
        local id = tostring(children[i]!.number)
        if node.kind == "element" then
          local sort = sort_of(node)
          out[#out + 1] = { id = id, sort = sort, key = node.attributes["data-key"] ~= nil, moves = true }
        else
          out[#out + 1] = { id = id, sort = node.kind, key = false, moves = false }
        end
      end
      return out
    end
    local old = items(was.children, old_last)
    local origins = match_items(old, items(now.children, new_last))
    for j, origin in ipairs(origins) do
      if origin.from == 0 then continue end
      local one, other = was.children[first + origin.from - 1]!, now.children[first + j - 1]!
      if one.number == other.number then continue end
      local there: mut {integer} = table.move(path, 1, #path, 1, {})
      there[#there + 1] = first + origin.from - 2
      if not self:compare(there, one, other) then origin.from, origin.stays = 0, false end
    end
    local nodes = arranged(origins, #old, first - 1, function(out: mut {Arranged}, j: integer, last: integer)
      local new: mut {Shape} = {}
      for i = first + j - 1, first + last - 1 do
        new[#new + 1] = now.children[i]!
      end
      local text = self:html(after, new)
      out[#out + 1] = text
    end)
    if nodes ~= nil then self.changes[#self.changes + 1] = { path = path, nodes = nodes } end
    return true
  end
end

--- What makes the piece `was`, number `at` from 0, be `now`, or nil where only the whole of it can be replaced.
local function piece_changes(at: integer, was: string, now: string): {Change}?
  local inside = AROUND[(was:match("^%s*<([^%s/>]+)") or ""):lower()] or "div"
  local comparison: Comparison = { changes = {}, numbers = {}, count = 0, fails = false }
  local before, after = comparison:piece(was, inside), comparison:piece(now, inside)
  if before == nil or after == nil or comparison.fails then return nil end
  if before.number ~= after.number and not comparison:compare({ at }, before, after) then
    return nil
  end
  return if comparison.fails then nil else comparison.changes end
end

--- The piece `html` for [`match_items`], by its first tag.
local function piece_item(html: string): Item
  local kind, _, name, _, attributes = raw.next(html, html:find("%S") or 1, "data", "")
  if kind ~= "start" or name == nil or attributes == nil then
    error(("HtmlPatch.changes: a piece has to be one element, and this begins with no tag: %q"):format(html:sub(1, 100)), 3)
  end
  local key = attributes["data-key"]
  return { id = html, sort = name .. " " .. (key or ""), key = key ~= nil, moves = true }
end

--- Returns what to change in a page that shows the pieces `was` so that it shows `now`, for `apply` of
--- [`HtmlPatch.SCRIPT`]. Each piece is the HTML of one element: raises for one that begins with no tag. The result has
--- no items where nothing changed.
function HtmlPatch.changes(was: {Html.SafeHtml}, now: {Html.SafeHtml}): {HtmlPatch.Change}
  local function same(a: Html.SafeHtml, b: Html.SafeHtml): boolean
    return a == b or Html.raw(a) == Html.raw(b)
  end
  local first, old_last, new_last = 1, #was, #now
  while first <= old_last and first <= new_last and same(was[first]!, now[first]!) do
    first = first + 1
  end
  while old_last >= first and new_last >= first and same(was[old_last]!, now[new_last]!) do
    old_last, new_last = old_last - 1, new_last - 1
  end
  local old: mut {Item} = {}
  for i = first, old_last do
    local one = piece_item(Html.raw(was[i]!))
    old[#old + 1] = one
  end
  local new: mut {Item} = {}
  for j = first, new_last do
    local one = piece_item(Html.raw(now[j]!))
    new[#new + 1] = one
  end
  local out: mut {Change} = {}
  local origins = match_items(old, new)
  for j, origin in ipairs(origins) do
    if origin.from == 0 then continue end
    local before, after = old[origin.from]!, new[j]!
    if before.id == after.id then continue end
    local changes = piece_changes(first + origin.from - 2, before.id, after.id)
    if changes == nil then
      origin.from, origin.stays = 0, false
    else
      table.move(changes, 1, #changes, #out + 1, out)
    end
  end
  local nodes = arranged(origins, #old, first - 1, function(html: mut {Arranged}, j: integer, last: integer)
    for i = j, last do
      html[#html + 1] = new[i]!.id
    end
  end)
  if nodes ~= nil then out[#out + 1] = { nodes = nodes } end
  -- So that no changes are `[]` in JSON, and not `{}`.
  return json.array(out)
end

return HtmlPatch
