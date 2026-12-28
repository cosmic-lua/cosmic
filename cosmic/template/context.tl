--- Decides where each interpolation of an `html` template lands (text, a quoted attribute value, or a quoted URL). It
--- walks the tree in output order and feeds each literal text segment to [`markup`]'s tokenizer. Private to
--- [`cosmic.template`].
---
--- A slot's place must not depend on which branch ran:
---
--- - The arms of an `if` or `with` (including the missing arm when there is no `else`) must leave the markup in the
---   same place, or at boundaries between one tag's attributes settled by the text after (see markup).
--- - The body of a `range` must leave the markup where it found it. It is walked a second time from the join of the
---   two places, as the loop runs again.
--- - A range's `else`, which runs instead of the first iteration, must leave the markup where the body does.
---
--- The next slot, or the next iteration of the loop, is judged from that joined place. For example,
--- `{{if .a}}<b class="{{else}}<i class="{{end}}` is refused at the `{{if}}` rather than guessed at.

local Failure = require("cosmic.failure")
local dialect = require("cosmic.template.dialect")
local markup = require("cosmic.template.markup")
local types = require("cosmic.template.types")

--- The place a walk last gave each interpolation it reached.
local type Marks = mut {types.Node: types.Slot}

--- The result of walking a block from one place: the place after the block or the refusal, and the place the walk
--- last gave each interpolation inside the block.
local record Outcome
  after?: markup.Place
  why: Failure?
  marks: Marks
end

--- State shared across the walks of one template: its name, and each block's outcome per starting place, keyed by
--- [`Markup.key`].
local record Walk
  name: string
  seen: mut {types.Node: mut {string: Outcome}}
end

--- Returns a message suffix describing how `a` and `b` differ when `same` returns false.
local function difference(a: markup.Place, b: markup.Place): string
  local raw = markup.differ(a, b)
  return if raw ~= "" then " (" .. raw .. ")" else " (a tag, attribute or comment is left open in one way and not another)" end
end

--- A body's walk, each node of which may hold a body.
local record Body
end

--- Returns the place after the `range` `node` starting at `from`.
local function range_after(w: Walk, node: types.Node, from: markup.Place, marks: Marks): (markup.Place) | (nil, Failure)
  local first = node.branches[1]
  if first == nil then
    return nil, Failure.at("this {{range}} has no body", node.line, node.col, w.name)
  end
  local body = first.body
  local walked, why = Body.walk(w, body, from, marks)
  if walked == nil then
    return nil, why
  end
  local loop: markup.Place = walked
  local function differs(place: markup.Place): Failure
    return Failure.at("the body of this {{range}} ends where it did not begin" ..
        difference(place, from), node.line, node.col, w.name)
  end
  if not markup.same(loop, from) then
    return nil, differs(loop)
  end
  -- The body runs again from where it ended: a URL value begun in the first pass is not fresh on the next, and text
  -- that ended after a URL slot is still watched. Walking from the joined places finds what a third pass would.
  markup.join(loop, from)
  local again, again_why = Body.walk(w, body, loop, marks)
  if again == nil then
    return nil, again_why
  end
  if not markup.same(again, from) then
    return nil, differs(again)
  end
  markup.join(loop, again)
  local other = node.branches[2]
  if other ~= nil then
    -- The else arm runs once, in place of the first time round.
    local alternative, other_why = Body.walk(w, other.body, from, marks)
    if alternative == nil then
      return nil, other_why
    end
    if not markup.same(alternative, from) then
      return nil, Failure.at("the arms of this {{range}} end in different places in the HTML" ..
          difference(alternative, from), node.line, node.col, w.name)
    end
    markup.join(loop, alternative)
  end
  return loop
end

--- Returns the place after the `if` or `with` `node` whose arms start at `from`.
local function arms_after(w: Walk, node: types.Node, from: markup.Place, marks: Marks): (markup.Place) | (nil, Failure)
  local ends: mut {markup.Place} = {}
  local closed = false
  for _, arm in ipairs(node.branches) do
    local after, why = Body.walk(w, arm.body, from, marks)
    if after == nil then
      return nil, why
    end
    ends[#ends + 1] = after
    closed = closed or arm.pipeline == nil
  end
  if not closed then
    ends[#ends + 1] = from
  end
  local settled = ends[1]
  if settled == nil then
    return nil, Failure.at("this {{" .. node.kind .. "}} has no arm", node.line, node.col, w.name)
  end
  for _, place in ipairs(ends) do
    if not markup.same(place, settled) then
      return nil, Failure.at("the arms of this {{" .. node.kind ..
          "}} end in different places in the HTML" .. difference(place, settled), node.line, node.col, w.name)
    end
    markup.join(settled, place)
  end
  return settled
end

--- Returns the place after the block `node` starting at `from`. Each block is walked once per starting place. Because
--- a range walks its body twice, re-walking a seen place would take time exponential in range nesting depth. A cached
--- walk still applies the places it recorded on its interpolations, as a fresh walk would.
local function block(w: Walk, node: types.Node, from: markup.Place, marks: Marks): (markup.Place) | (nil, Failure)
  if w.seen[node] == nil then w.seen[node] = {} end
  local outcomes = assert(w.seen[node])
  -- The key holds fields `same` ignores (the tag and attribute outside the
  -- phases that read them), so two places that would judge alike can be
  -- walked apart: a walk too many, never a wrong one.
  local at = markup.key(from)
  local outcome = outcomes[at]
  if outcome == nil then
    local own: Marks = {}
    local after: markup.Place?
    local why: Failure?
    if node.kind == "range" then
      after, why = range_after(w, node, from, own)
    else
      after, why = arms_after(w, node, from, own)
    end
    outcome = { after = after, why = why, marks = own }
    outcomes[at] = outcome
  end
  for interp, ctx in pairs(outcome.marks) do
    interp.ctx = ctx
    marks[interp] = ctx
  end
  if outcome.after == nil then
    local refused = assert(outcome.why, "a block with no place has its reason")
    return nil, refused
  end
  return markup.copy(outcome.after)
end

function Body.walk(w: Walk, body: {types.Node}, from: markup.Place, marks: Marks): (markup.Place) | (nil, Failure)
  local name = w.name
  local at = markup.copy(from)
  for _, node in ipairs(body) do
    if node.kind == "text" then
      markup.feed(at, node.text, node.line, node.col)
      if at.colon then
        return nil, Failure.at(
          "text after a URL slot, before its first / ? or #, holds a ':' and could complete a scheme",
          node.line, node.col, name)
      elseif at.rooted then
        return nil, Failure.at(
          "text after a URL slot begins with '/' or '\\': the value and that text could make a protocol-relative URL (//host)",
          node.line, node.col, name)
      elseif at.sole_trail then
        return nil, Failure.at(markup.sole_trouble(at), node.line, node.col, name)
      elseif at.late ~= "" then
        return nil, Failure.at(at.late, at.late_line, at.late_col, name)
      end
    elseif node.kind == "interp" then
      local slot, why = markup.slot(at)
      if slot == nil then
        return nil, Failure.at(why, node.line, node.col, name)
      end
      node.ctx = slot
      marks[node] = slot
      markup.wrote(at, slot, node.line, node.col)
    else
      local after, why = block(w, node, at, marks)
      if after == nil then
        return nil, why
      end
      at = after
    end
  end
  return at
end

local record Context
end

--- Sets `ctx` on every interpolation in `template` (its body and each `{{define}}`), or refuses the first slot that
--- has no escaping. Both the body and each `{{define}}` start where a template starts and must end there, because
--- their output is inserted elsewhere as markup. `template` is modified in place, `name` is used in messages, and
--- `attributes` holds the dialect rules for the template's attributes. Returns true when every slot has a place, or
--- nil and a failure (`name:line:col: ...`) on refusal.
function Context.annotate(template: types.Template, name: string, attributes: dialect.Table): (true) | (nil, Failure)
  if template.mode == "text" then
    return true
  end
  local w: Walk = { name = name, seen = {} }
  local function whole(body: {types.Node}, end_line: integer, end_col: integer, what: string): Failure?
    local after, why = Body.walk(w, body, markup.start(attributes), {})
    if after == nil then
      return why
    end
    local open = markup.ending(after)
    if open ~= "" then
      return Failure.at(
        what .. " ends " .. open .. ": it would put what follows it in another template into that place",
        end_line, end_col, name)
    end
    return nil
  end
  local why = whole(template.body, template.body_end_line, template.body_end_col, "the template")
  if why ~= nil then
    return nil, why
  end
  for _, define in ipairs(template.defines) do
    why = whole(define.body, define.end_line, define.end_col, "{{define " .. define.name .. "}}")
    if why ~= nil then
      return nil, why
    end
  end
  return true
end

return Context
