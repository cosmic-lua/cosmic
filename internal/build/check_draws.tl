--- Draws programs for the checker's fuzz properties ([`lang.check_flow_fuzz_test`], [`lang.check_total_fuzz_test`]).
--- Those properties specify what the checker does with them.
local Fuzz = require("cosmic.fuzz")

--- What the program can name at a point in the draw: locals of type `integer?` (`ints`), locals of type `R?`
--- (`recs`), functions that take no arguments and write fields (`procs`), and functions that take an `integer?` and
--- return an `integer` (`funs`). `focus` lists the places that an enclosing guard says are not nil, and `rfocus` does
--- the same for `recs`. Both bias the draw toward uses the checker must decide; they do not claim those uses are
--- accepted.
local record Vis
  ints: mut {string}
  recs: mut {string}
  procs: mut {string}
  funs: mut {string}
  mut focus: mut {string}
  mut rfocus: mut {string}
  --- The locals in `ints` declared outside the function being drawn. The function may read them, but not assign to
  --- them.
  mut outer: {string}
  --- Globals of type `integer?` (`G`, in a program that draws shapes), which any function may assign to.
  mut globals: {string}
  mut in_loop: boolean
  --- True when a `continue` may be drawn, in the body of some loops.
  mut continues: boolean
  mut ret: string
end

local record Gen
  src: Fuzz.Source
  lines: mut {string}
  mut id: integer
  mut fuel: integer
  mut depth: integer
  --- When true, the program never uses a place that its guards do not name and never clears a place it tests, so most
  --- drawn programs are accepted and exercise the constructs.
  mut calm: boolean
  --- A loop that may continue draws a `continue` first.
  mut want_continue: boolean
  --- Depth of the function bodies the draw is inside.
  mut fn: integer
  --- When true, the program declares a global, metamethods, and closers that write, and draws shapes from `shape`
  --- alongside ordinary statements: narrowing tests on strings, new bindings of a name whose fields are narrowed,
  --- writes through `_G`, and loops that read a fact and drop it. Each shape clears a place to test the checker and
  --- is mostly refused, so the rest of the program is mostly calm.
  mut shapes: boolean
  --- How many shapes the program may still draw (`budget`) and how many it has drawn (`drawn`). Each shape is mostly
  --- refused, as intended, and a program that draws many is refused for a shape the checker was right to refuse.
  mut budget: integer
  mut drawn: integer
end

--- A guard drawn: its text, and the places it says are not nil when it
--- holds (`yes`) and when it does not (`no`).
local record Cond
  text: string
  yes: {string}
  no: {string}
  ryes: {string}
  rno: {string}
  --- True if the checker treats this test as a guard (false for a call or a comparison).
  guarded: boolean
end

local FIELDS <const>: {string} = { "r.a", "r.b", "s.a", "s.b" }

--- Returns the declarations that every program starts with. `count` starts at `seed`, which changes when `maybe`
--- returns nil.
local function header(seed: integer): string
  return table.concat({
    "local record R",
    "  mut a: integer?",
    "  mut b: integer?",
    "  mut n: integer",
    "end",
    "local r: R = { a = 1, b = nil, n = 0 }",
    "local s: R = { a = nil, b = 2, n = 0 }",
    "local record State",
    "  mut count: integer",
    "  mut sink: integer",
    "end",
    "local st: State = { count = " .. tostring(seed) .. ", sink = 0 }",
    "local nums: {integer} = { 1, 2, 3 }",
    "local opts: {integer} = { 1, 2, 3 }",
    "local function maybe(): integer?",
    "  st.count = st.count + 1",
    "  if st.count % 3 == 0 then return nil end",
    "  return st.count",
    "end",
    "local function pick(): R?",
    "  st.count = st.count + 1",
    "  if st.count % 3 == 0 then return nil end",
    "  if st.count % 2 == 0 then return r end",
    "  return s",
    "end",
    "local function touch(t: R)",
    "  t.a = nil",
    "  t.b = nil",
    "end",
    "local function id(v: integer?): integer?",
    "  return v",
    "end",
    "",
  }, "\n")
end

local function dup(list: {string}): mut {string}
  local out: mut {string} = {}
  for i, s in ipairs(list) do
    out[i] = s
  end
  return out
end

local function has(list: {string}, s: string): boolean
  for _, e in ipairs(list) do
    if e == s then return true end
  end
  return false
end

--- Returns a scope nested inside `v`. What its block declares or learns is discarded when the block ends.
local function nest(v: Vis): Vis
  return {
    ints = dup(v.ints), recs = dup(v.recs), procs = dup(v.procs), funs = dup(v.funs),
    focus = dup(v.focus), rfocus = dup(v.rfocus), outer = dup(v.outer), globals = v.globals,
    in_loop = v.in_loop, continues = v.continues, ret = v.ret,
  }
end

local function add(g: Gen, text: string)
  table.insert(g.lines, ("  "):rep(g.depth) .. text)
  g.fuel = g.fuel - 1
end

local function fresh(g: Gen, prefix: string): string
  g.id = g.id + 1
  return prefix .. tostring(g.id)
end

local function places(v: Vis): {string}
  local out = dup(v.ints)
  for _, f in ipairs(FIELDS) do
    out[#out + 1] = f
  end
  for _, name in ipairs(v.globals) do
    out[#out + 1] = name
  end
  return out
end

--- Returns the places a function may assign regardless of where it is defined: the fields of `r` and `s`, and the
--- globals.
local function shared(v: Vis): {string}
  local out = dup(FIELDS)
  for _, name in ipairs(v.globals) do
    out[#out + 1] = name
  end
  return out
end

--- Returns a place of type `integer?`, biased toward places named by a guard.
local function place(g: Gen, v: Vis): string
  if #v.focus > 0 and g.src:int(0, 2) > 0 then
    return Fuzz.pick(g.src, v.focus)
  end
  return Fuzz.pick(g.src, places(v))
end

--- Returns a writable place: a field, or a local declared by the function being drawn (a function may not assign to a
--- local it does not declare).
local function target(g: Gen, v: Vis): string
  local choices: mut {string} = {}
  for _, p in ipairs(places(v)) do
    if not has(v.outer, p) then choices[#choices + 1] = p end
  end
  return Fuzz.pick(g.src, choices)
end

--- Returns `p` if the function being drawn may assign to it, otherwise a field.
local function writable(g: Gen, v: Vis, p: string): string
  if has(v.outer, p) then return Fuzz.pick(g.src, shared(v)) end
  return p
end

local function opt_expr(g: Gen, v: Vis): string
  local k = g.src:int(0, 8)
  if k == 0 then return "nil" end
  if k == 1 then return tostring(g.src:int(0, 3)) end
  if k == 2 or k == 3 then return "maybe()" end
  if k == 4 then return place(g, v) end
  if k == 5 then return "id(" .. place(g, v) .. ")" end
  if k == 6 then return place(g, v) .. " and " .. place(g, v) end
  if k == 7 and #v.funs > 0 then return Fuzz.pick(g.src, v.funs) .. "(" .. place(g, v) .. ")" end
  return "(" .. place(g, v) .. " or nil)"
end

--- Returns an expression whose type is always `integer?`. A local declared from it without a type annotation gets
--- type `integer?`, whereas `nil` or a literal would give a type that nil is assignable to by the language's own
--- rule.
local function typed_expr(g: Gen, v: Vis): string
  local k = g.src:int(0, 2)
  if k == 0 then return "maybe()" end
  if k == 1 then return "id(" .. place(g, v) .. ")" end
  -- Not `(place or nil)`: a place narrowed to `integer` by a declaration gives type `integer`, which nil is
  -- assignable to by the language's own rule.
  return "(maybe() or nil)"
end

--- Returns a place as an operand of `integer` arithmetic: bare when a guard names it, otherwise mostly given a
--- default so that drawn programs are not all refused.
local function operand(g: Gen, v: Vis): string
  local p = place(g, v)
  if has(v.focus, p) then return p end
  if not g.calm and g.src:int(0, 1) == 0 then return p end
  return "(" .. p .. " or 0)"
end

--- Returns an expression of type `integer`. Some use a place that must have been narrowed.
local function int_expr(g: Gen, v: Vis): string
  local k = g.src:int(0, 12)
  if k == 0 then return tostring(g.src:int(0, 3)) end
  if k == 1 then return "st.count" end
  if k == 2 or k == 3 then return operand(g, v) .. " + 1" end
  if k == 4 then return "(" .. place(g, v) .. " or 0)" end
  if k == 5 or k == 6 then return operand(g, v) end
  if k == 7 then return operand(g, v) .. " * 2" end
  if k == 8 then
    local p = place(g, v)
    return "(" .. p .. " and " .. p .. " + 1 or 0)"
  end
  if k == 9 and #v.funs > 0 then return Fuzz.pick(g.src, v.funs) .. "(" .. place(g, v) .. ")" end
  if k == 10 and #v.recs > 0 and (#v.rfocus > 0 or (not g.calm and g.src:int(0, 2) == 0)) then
    local pool = if #v.rfocus > 0 and g.src:int(0, 2) > 0 then v.rfocus else v.recs end
    return Fuzz.pick(g.src, pool) .. ".n"
  end
  if k == 11 then return "-" .. operand(g, v) end
  return "r.n"
end

local function union_of(a: {string}, b: {string}): {string}
  local out = dup(a)
  for _, s in ipairs(b) do
    out[#out + 1] = s
  end
  return out
end

local NONE <const>: {string} = {}

local function atom(g: Gen, v: Vis): Cond
  local k = g.src:int(0, 14)
  if k <= 2 then
    local p = place(g, v)
    return { text = p, yes = { p }, no = NONE, ryes = NONE, rno = NONE, guarded = true }
  end
  if k == 3 or k == 4 then
    local p = place(g, v)
    return { text = p .. " ~= nil", yes = { p }, no = NONE, ryes = NONE, rno = NONE, guarded = true }
  end
  if k == 5 or k == 6 then
    local p = place(g, v)
    return { text = p .. " == nil", yes = NONE, no = { p }, ryes = NONE, rno = NONE, guarded = true }
  end
  if k == 7 then
    local p = place(g, v)
    return { text = "not " .. p, yes = NONE, no = { p }, ryes = NONE, rno = NONE, guarded = true }
  end
  if k == 8 then
    local p = place(g, v)
    return { text = "type(" .. p .. ") == \"number\"", yes = { p }, no = NONE, ryes = NONE, rno = NONE, guarded = true }
  end
  if k == 9 then
    return { text = "maybe()", yes = NONE, no = NONE, ryes = NONE, rno = NONE, guarded = false }
  end
  if k == 10 then
    return { text = "st.count % 2 == 0", yes = NONE, no = NONE, ryes = NONE, rno = NONE, guarded = false }
  end
  if k == 11 then
    local p = place(g, v)
    return { text = "(" .. p .. " or 0) > 0", yes = NONE, no = NONE, ryes = NONE, rno = NONE, guarded = false }
  end
  if #v.recs > 0 then
    local o = Fuzz.pick(g.src, v.recs)
    if k == 12 then
      return { text = o, yes = NONE, no = NONE, ryes = { o }, rno = NONE, guarded = true }
    end
    if k == 13 then
      return { text = o .. " ~= nil", yes = NONE, no = NONE, ryes = { o }, rno = NONE, guarded = true }
    end
    return { text = o .. " == nil", yes = NONE, no = NONE, ryes = NONE, rno = { o }, guarded = true }
  end
  local p = place(g, v)
  return { text = p .. " ~= nil", yes = { p }, no = NONE, ryes = NONE, rno = NONE, guarded = true }
end

--- Returns a test of up to `depth` levels. An `or` tells nothing when it holds, and tells what both sides tell when
--- it does not hold.
local function cond(g: Gen, v: Vis, depth: integer): Cond
  local k = if depth <= 0 then 0 else g.src:int(0, 5) end
  if k <= 2 then return atom(g, v) end
  if k == 3 then
    local a, b = cond(g, v, depth - 1), cond(g, v, depth - 1)
    return { text = a.text .. " and " .. b.text, yes = union_of(a.yes, b.yes), no = NONE,
      ryes = union_of(a.ryes, b.ryes), rno = NONE, guarded = a.guarded or b.guarded }
  end
  if k == 4 then
    local a, b = cond(g, v, depth - 1), cond(g, v, depth - 1)
    return { text = a.text .. " or " .. b.text, yes = NONE, no = union_of(a.no, b.no),
      ryes = NONE, rno = union_of(a.rno, b.rno), guarded = true }
  end
  local a = cond(g, v, depth - 1)
  return { text = "not (" .. a.text .. ")", yes = a.no, no = a.yes, ryes = a.rno, rno = a.ryes, guarded = a.guarded }
end

local function learn(v: Vis, places_: {string}, recs: {string})
  for _, p in ipairs(places_) do
    v.focus[#v.focus + 1] = p
  end
  for _, o in ipairs(recs) do
    v.rfocus[#v.rfocus + 1] = o
  end
end

--- Draws a statement; a block calls it, and it draws blocks in turn.
local record Statements
end

--- Draws statements in a new scope.
local function block(g: Gen, v: Vis, depth: integer, max: integer, facts?: Cond, negated?: boolean)
  local inner = nest(v)
  if facts then
    if negated == true then
      learn(inner, facts.no, facts.rno)
    else
      learn(inner, facts.yes, facts.ryes)
    end
  end
  g.depth = g.depth + 1
  local n = 0
  while g.fuel > 0 and Fuzz.more(g.src, n, max) do
    n = n + 1
    Statements.stmt(g, inner, depth)
  end
  g.depth = g.depth - 1
end

--- Draws a loop body: an optional jump out of the loop or to its next iteration, followed by statements that may
--- contain a `continue` if `continues` is true.
local function loop_body(g: Gen, v: Vis, depth: integer, continues: boolean, facts?: Cond)
  local inner = nest(v)
  inner.in_loop = true
  inner.continues = continues
  -- A test made before the loop may be undone by the body when the loop repeats. Only the loop's own test is carried
  -- in.
  inner.focus = {}
  inner.rfocus = {}
  if facts then learn(inner, facts.yes, facts.ryes) end
  g.depth = g.depth + 1
  if g.want_continue or g.src:int(0, 1) == 0 then
    local c = cond(g, inner, 1)
    add(g, "if " .. c.text .. " then " .. (if continues and (g.want_continue or g.src:int(0, 1) == 0) then "continue" else "break" end) .. " end")
  end
  local n = 0
  while g.fuel > 0 and Fuzz.more(g.src, n, 4) do
    n = n + 1
    Statements.stmt(g, inner, depth)
  end
  g.depth = g.depth - 1
end

--- Draws a function that writes nil or what `maybe` returns to fields. It may not assign a local it does not declare.
local function proc(g: Gen, outside: Vis)
  local name = fresh(g, "p")
  add(g, "local function " .. name .. "()")
  local v = nest(outside)
  v.outer = dup(outside.ints)
  g.depth = g.depth + 1
  g.fn = g.fn + 1
  local n = 0
  while Fuzz.more(g.src, n, 3) do
    n = n + 1
    if g.src:int(0, 3) == 0 then
      add(g, "touch(" .. Fuzz.pick(g.src, { "r", "s" }) .. ")")
    else
      add(g, target(g, v) .. " = " .. Fuzz.pick(g.src, { "nil", "maybe()", "1" }))
    end
  end
  add(g, "r.n = r.n + 1")
  g.fn = g.fn - 1
  g.depth = g.depth - 1
  add(g, "end")
  outside.procs[#outside.procs + 1] = name
end

--- Draws a function with an `integer?` parameter. Its body is drawn like the program's and calls only what was
--- declared before it.
local function fun(g: Gen, v: Vis, depth: integer)
  local name, param = fresh(g, "f"), fresh(g, "x")
  add(g, "local function " .. name .. "(" .. param .. ": integer?): integer")
  local inner = nest(v)
  inner.in_loop = false
  inner.continues = false
  inner.ret = "return st.sink"
  inner.outer = dup(v.ints)
  inner.ints[#inner.ints + 1] = param
  -- The body is checked where it is defined, though it runs wherever it is called. It begins without any surrounding
  -- tests that may change.
  g.depth = g.depth + 1
  g.fn = g.fn + 1
  if g.src:int(0, 2) == 0 then
    -- Tests the parameter, defines a function that reads it, assigns the parameter, and then calls the function after
    -- the write.
    local reader = fresh(g, "g")
    add(g, "if " .. param .. " == nil then return st.sink end")
    add(g, "local " .. reader .. " = function(): integer return " .. param .. " + 1 end")
    add(g, param .. " = " .. Fuzz.pick(g.src, { "nil", "maybe()", "1" }))
    add(g, "st.sink = st.sink + " .. reader .. "()")
  end
  local n = 0
  while g.fuel > 0 and Fuzz.more(g.src, n, 4) do
    n = n + 1
    Statements.stmt(g, inner, depth + 1)
  end
  add(g, "return st.sink")
  g.fn = g.fn - 1
  g.depth = g.depth - 1
  add(g, "end")
  v.funs[#v.funs + 1] = name
end

local function declare(g: Gen, v: Vis)
  local k = g.src:int(0, 12)
  local name = fresh(g, "x")
  if k == 12 and #v.ints > 0 then
    -- Copies a local under its own name. It has the original's current type, which a test of the original may have
    -- narrowed.
    local p = Fuzz.pick(g.src, v.ints)
    -- Usually picks a local narrowed by a surrounding test, in its declaring scope or an inner scope.
    local tested: mut {string} = {}
    for _, f in ipairs(v.focus) do
      if not f:find(".", 1, true) and not has(v.globals, f) then tested[#tested + 1] = f end
    end
    if #tested > 0 and g.src:int(0, 2) > 0 then p = Fuzz.pick(g.src, tested) end
    -- Explicitly typed: without a type, a copy of a narrowed local has type `integer`, to which a later nil can be
    -- assigned by the language's own rule.
    add(g, "local " .. p .. ": integer? = " .. p)
    return
  end
  if k == 0 then
    add(g, "local " .. name .. ": integer?")
  elseif k == 1 then
    -- Declares two names, each with its own type. The type list is positional, so one type would leave the second
    -- name with the type of its value.
    local other = fresh(g, "x")
    add(g, "local " .. name .. ", " .. other .. ": integer?, integer? = " .. opt_expr(g, v) .. ", " .. opt_expr(g, v))
    v.ints[#v.ints + 1] = other
  elseif k == 2 then
    -- A type for the first name only. The checker refuses it. An earlier checker raised an error on it.
    add(g, "local " .. name .. ": integer?, " .. fresh(g, "y") .. " = " .. opt_expr(g, v) .. ", 2")
    return
  elseif k == 3 then
    local other = fresh(g, "x")
    add(g, "local " .. name .. ", " .. other .. " = " .. typed_expr(g, v) .. ", " .. typed_expr(g, v))
    v.ints[#v.ints + 1] = other
  else
    add(g, "local " .. name .. ": integer? = " .. opt_expr(g, v))
  end
  v.ints[#v.ints + 1] = name
end

local function assign(g: Gen, v: Vis)
  local k = g.src:int(0, 7)
  if k == 0 then
    local a, b = target(g, v), target(g, v)
    add(g, a .. ", " .. b .. " = " .. b .. ", " .. a)
  elseif k == 1 then
    add(g, "r.n = r.n + " .. int_expr(g, v))
  elseif k == 2 and #v.recs > 0 then
    local o = Fuzz.pick(g.src, v.recs)
    add(g, o .. ".n = " .. int_expr(g, v))
  elseif k == 3 then
    add(g, target(g, v) .. " = nil")
  else
    add(g, target(g, v) .. " = " .. opt_expr(g, v))
  end
end

local function if_chain(g: Gen, v: Vis, depth: integer, min_arms?: integer)
  local first = cond(g, v, 2)
  add(g, "if " .. first.text .. " then")
  block(g, v, depth - 1, 4, first)
  local seen: mut {Cond} = { first }
  local arms = 0
  while g.fuel > 0 and (arms < (min_arms or 0) or Fuzz.more(g.src, arms, 2)) do
    arms = arms + 1
    local c = cond(g, v, 1)
    add(g, "elseif " .. c.text .. " then")
    -- A later arm holds what its own test says, plus the negation of earlier arms for what they fail as a nil test.
    local inner = nest(v)
    for _, e in ipairs(seen) do
      learn(inner, e.no, e.rno)
    end
    block(g, inner, depth - 1, 3, c)
    seen[#seen + 1] = c
  end
  if g.src:int(0, 2) > 0 then
    add(g, "else")
    local inner = nest(v)
    for _, e in ipairs(seen) do
      learn(inner, e.no, e.rno)
    end
    block(g, inner, depth - 1, 3)
  end
  add(g, "end")
  -- A branch that ends leaves its negation to what follows.
  if first.no ~= NONE and #first.no > 0 and g.src:int(0, 3) == 0 then
    learn(v, first.no, first.rno)
  end
end

--- Draws a guard that leaves the block when it fails, and the code that follows it.
local function early_exit(g: Gen, v: Vis)
  local c = cond(g, v, 1)
  local how = g.src:int(0, 3)
  local leave: string
  if how == 0 and v.in_loop then
    leave = "break"
  elseif how == 1 and v.continues then
    leave = "continue"
  else
    leave = v.ret
  end
  add(g, "if not (" .. c.text .. ") then " .. leave .. " end")
  learn(v, c.yes, c.ryes)
end

--- Returns what a function made to clear `p` writes: `p` itself if `p` is a field; otherwise either a field or `p`
--- (drawn only to be refused, because a function cannot assign a local).
local function cleared(g: Gen, v: Vis, p: string): string
  if p:find(".", 1, true) ~= nil or has(v.globals, p) then return p end
  if g.src:int(0, 1) == 0 then return p end
  return Fuzz.pick(g.src, shared(v))
end

--- Returns true if `p` names a field of `r` or `s`.
local function is_field(p: string): boolean
  return p:find(".", 1, true) ~= nil
end

--- Returns a statement that runs a metamethod of `mm` or `mm2`. Each metamethod writes a field or the global as drawn
--- by the prologue. The record declares all of them so the checker sees what runs; an undeclared metatable is a limit
--- of the checker.
local function meta_stmt(g: Gen): string
  local k = g.src:int(0, 5)
  if k == 0 then return "st.sink = st.sink + (mm + mm2).v" end
  if k == 1 then return "st.sink = st.sink + mm.zz" end
  if k == 2 then return "mm.zz = 1" end
  if k == 3 then return "st.sink = st.sink + #mm" end
  if k == 4 then return "if mm == mm2 then st.sink = st.sink + 1 end" end
  return "st.sink = st.sink + #(mm .. mm2)"
end

--- Returns lines for a block that closes a local whose `__close` clears the fields of `r`, the fields of `s`, or the
--- global (`clo_r`, `clo_s`, `clo_g`), followed by `leave` if given.
local function close_lines(g: Gen, who: string, leave?: string): mut {string}
  local name = fresh(g, "c")
  local out = { "do", "  local " .. name .. " <close> = clo_" .. who, "  local _ = " .. name }
  if leave then out[#out + 1] = "  " .. leave end
  out[#out + 1] = "end"
  return out
end

--- Lines to write before a test (`pre`) and the lines that clear `p` after
--- it (`body`).
local record Plan
  pre: {string}
  body: {string}
end

--- Returns a plan that clears `p` in a way a checker may miss: a write, a call, a write through an alias of the
--- record, a write to a global through `_G` (directly, through an alias, or by key), a local that hides the global
--- while a function sets it, a `__close`, or a metamethod. If `hoist` is true, a function or alias may be declared
--- before the test (a function declared after the test is dropped at the call for another reason).
local function drop_plan(g: Gen, v: Vis, p: string, hoist: boolean): Plan
  local pre: {string} = {}
  local body: mut {string} = {}
  local k = g.src:int(0, 11)
  -- A `<close>` local is a way to clear that has its own bias.
  if g.src:int(0, 2) == 0 then k = if is_field(p) then 7 else 8 end end
  local name = fresh(g, "d")
  if is_field(p) then
    local base, field = p:sub(1, 1), p:sub(3)
    if k <= 1 then
      body = { p .. " = nil" }
    elseif k == 2 then
      body = { "touch(" .. base .. ")" }
    elseif k == 3 and hoist then
      pre = { "local function " .. name .. "() " .. p .. " = nil end" }
      body = { name .. "()" }
    elseif k == 4 or k == 5 then
      -- A write through another name for the same table.
      local alias = "local " .. name .. ": R = " .. base
      if hoist and k == 4 then pre = { alias } else body = { alias } end
      body[#body + 1] = name .. "." .. field .. " = nil"
    elseif k == 6 then
      body = { p .. " = maybe()" }
    elseif k == 7 then
      body = close_lines(g, base)
    elseif k == 8 then
      body = { meta_stmt(g) }
    else
      body = { "touch(" .. base .. ")" }
    end
  elseif has(v.globals, p) then
    if k <= 1 then
      body = { p .. " = nil" }
    elseif k == 2 then
      body = { "_G." .. p .. " = nil" }
    elseif k == 3 then
      body = { "_G[\"" .. p .. "\"] = nil" }
    elseif k == 4 then
      -- An alias of `_G`, as the record it is or as a map.
      local cast = if g.src:int(0, 1) == 0 then "" else " as {string:any}" end
      body = { "local " .. name .. " = _G" .. cast, name .. "." .. p .. " = nil" }
    elseif k == 5 then
      body = { "local " .. name .. ": string = \"" .. p .. "\"", "(_G as {string:any})[" .. name .. "] = nil" }
    elseif k == 6 and hoist then
      pre = { "local function " .. name .. "() " .. p .. " = nil end" }
      body = { name .. "()" }
    elseif k == 7 and hoist then
      -- A local with the same name hides the global while a function sets it.
      pre = { "local function " .. name .. "() " .. p .. " = nil end" }
      body = { "do", "  local " .. p .. ": integer? = 1", "  local _ = " .. p, "  " .. name .. "()", "end" }
    elseif k == 8 then
      body = close_lines(g, "g")
    elseif k == 9 then
      body = { meta_stmt(g) }
    else
      body = { p .. " = nil" }
    end
  else
    -- The function being drawn cannot assign a local it does not declare.
    local w = writable(g, v, p)
    if k <= 3 then
      body = { w .. " = nil" }
    elseif k <= 5 then
      body = { w .. " = maybe()" }
    elseif k == 6 and hoist then
      pre = { "local function " .. name .. "() " .. cleared(g, v, p) .. " = nil end" }
      body = { name .. "()" }
    else
      body = { w .. " = nil" }
    end
  end
  return { pre = pre, body = body }
end

--- Draws code that may or may not clear `p`: a call that runs other code, a write, a function literal that is
--- immediately called, or a loop that writes `p`.
local function dropper(g: Gen, v: Vis, p: string)
  if g.shapes and g.src:int(0, 2) == 0 then
    local plan = drop_plan(g, v, p, false)
    for _, line in ipairs(plan.body) do
      add(g, line)
    end
    return
  end
  local k = g.src:int(0, 13)
  if k <= 2 then
    add(g, "touch(" .. Fuzz.pick(g.src, { "r", "s" }) .. ")")
  elseif k == 3 then
    add(g, writable(g, v, p) .. " = " .. opt_expr(g, v))
  elseif k == 4 then
    add(g, target(g, v) .. " = " .. opt_expr(g, v))
  elseif k == 5 then
    local name = fresh(g, "p")
    add(g, "local function " .. name .. "() " .. cleared(g, v, p) .. " = " .. Fuzz.pick(g.src, { "nil", "maybe()" }) .. " end")
    if g.src:int(0, 4) > 0 then add(g, name .. "()") end
    v.procs[#v.procs + 1] = name
  elseif k == 6 and #v.procs > 0 then
    add(g, Fuzz.pick(g.src, v.procs) .. "()")
  elseif k == 7 then
    add(g, "id(" .. place(g, v) .. ")")
  elseif k == 8 then
    add(g, "while maybe() and st.count % 5 ~= 0 do " .. writable(g, v, p) .. " = maybe() end")
  elseif k == 9 then
    add(g, "for _ = 1, 2 do " .. writable(g, v, p) .. " = " .. opt_expr(g, v) .. " end")
  elseif k == 10 and #v.funs > 0 then
    add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, v.funs) .. "(" .. place(g, v) .. ")")
  elseif k == 11 then
    add(g, "st.sink = st.sink + (maybe() or 0) + " .. p)
  elseif k == 12 then
    add(g, "local " .. fresh(g, "x") .. " = " .. place(g, v))
  else
    add(g, "r.n = r.n + 1")
  end
end

--- Draws a test of one place, code that may clear it, and then uses of that place. A narrowing must either survive
--- the intervening code or be refused.
local function guarded_use(g: Gen, v: Vis, depth: integer)
  local pool = if g.src:int(0, 1) == 0 or #v.ints == 0 then shared(v) else v.ints end
  local p = Fuzz.pick(g.src, pool)
  local form = g.src:int(0, 6)
  -- A function declared before the test that clears the place. A function declared inside the branch is dropped at a
  -- call for another reason.
  local helper: string? = nil
  if g.src:int(0, 1) == 0 then
    helper = fresh(g, "p")
    add(g, "local function " .. helper .. "() " .. cleared(g, v, p) .. " = " .. Fuzz.pick(g.src, { "nil", "maybe()", "1" }) .. " end")
    v.procs[#v.procs + 1] = helper
  end
  local inner = nest(v)
  inner.focus[#inner.focus + 1] = p
  local close = true
  if form <= 1 then
    add(g, "if " .. p .. " then")
  elseif form == 2 then
    add(g, "if " .. p .. " ~= nil then")
  elseif form == 3 then
    add(g, "if " .. p .. " == nil then")
    add(g, "  " .. inner.ret)
    add(g, "end")
    close = false
  elseif form == 4 then
    add(g, "assert(" .. p .. ")")
    close = false
  elseif form == 5 then
    add(g, "if type(" .. p .. ") == \"number\" then")
  else
    add(g, "if " .. p .. " and maybe() then")
  end
  if close then
    g.depth = g.depth + 1
  else
    -- What follows the test is held to it from here on.
    learn(v, { p }, NONE)
  end
  local drops = g.src:int(if helper ~= nil then 1 else 0 end, 2)
  for _ = 1, drops do
    if helper ~= nil and g.src:int(0, 3) > 0 then
      add(g, helper .. "()")
    else
      dropper(g, inner, p)
    end
  end
  local wrote = false
  if close and not has(v.outer, p) and g.src:int(0, 3) == 0 then
    -- A function that reads the place under the test, called after a write.
    local reader = fresh(g, "g")
    add(g, "local function " .. reader .. "(): integer return " .. p .. " + 1 end")
    add(g, p .. " = " .. Fuzz.pick(g.src, { "nil", "maybe()" }))
    add(g, "st.sink = st.sink + " .. reader .. "()")
    -- The write undid the test for what follows.
    inner.focus = {}
    wrote = true
  end
  local uses = if wrote then 0 else g.src:int(1, 2) end
  for _ = 1, uses do
    add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, { p .. " + 1", p, "(" .. p .. " or 0)", p .. " * 2" }))
  end
  if g.src:int(0, 2) == 0 and depth > 0 then Statements.stmt(g, inner, depth - 1) end
  if close then
    g.depth = g.depth - 1
    add(g, "end")
  else
    for _ = 1, drops do
      if helper ~= nil and g.src:int(0, 3) > 0 then
        add(g, helper .. "()")
      else
        dropper(g, v, p)
      end
    end
    add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, { p .. " + 1", p, "(" .. p .. " or 0)" }))
  end
end

local function assert_stmt(g: Gen, v: Vis)
  local c = cond(g, v, 1)
  add(g, "assert(" .. c.text .. ")")
  learn(v, c.yes, c.ryes)
end

local function loop(g: Gen, v: Vis, depth: integer, kind?: integer, continued?: boolean)
  local k = kind or g.src:int(0, 6)
  if k == 5 then k = 1 end
  if k == 6 then k = 2 end
  local i = fresh(g, "i")
  local continues = continued == true or g.src:int(0, 2) > 0
  if k == 0 then
    local c = cond(g, v, 1)
    add(g, "local " .. i .. " = 0")
    add(g, "while " .. i .. " < 3 and (" .. c.text .. ") do")
    g.depth = g.depth + 1
    add(g, i .. " = " .. i .. " + 1")
    g.depth = g.depth - 1
    loop_body(g, v, depth - 1, continues, c)
    add(g, "end")
  elseif k == 1 then
    local c = cond(g, v, 1)
    add(g, "local " .. i .. " = 0")
    add(g, "repeat")
    g.depth = g.depth + 1
    add(g, i .. " = " .. i .. " + 1")
    g.depth = g.depth - 1
    -- A `continue` would jump into the scope of the locals the condition of
    -- `until` can see.
    loop_body(g, v, depth - 1, false)
    add(g, "until " .. i .. " >= 3 or " .. c.text)
  elseif k == 2 then
    add(g, "for " .. i .. " = " .. Fuzz.pick(g.src, { "1, 3", "3, 1, -1", "1, 2", "0, 3, 2" }) .. " do")
    local inner = nest(v)
    local loopvar = fresh(g, "x")
    -- Not the index itself: nil is assignable to its type, `integer`, so a use after
    -- that write is no fault of the narrowing.
    add(g, "  local " .. loopvar .. ": integer? = " .. i)
    inner.ints[#inner.ints + 1] = loopvar
    loop_body(g, inner, depth - 1, continues)
    add(g, "end")
  else
    local value = fresh(g, "x")
    local inner = nest(v)
    if k == 3 then
      -- Elements have type `integer`, so use a copy typed `integer?`. Because nil is assignable to `integer`, a use
      -- after writing nil to it is not a fault of the checker.
      local element = fresh(g, "e")
      add(g, "for _, " .. element .. " in ipairs(nums) do")
      add(g, "  local " .. value .. ": integer? = " .. element)
    else
      add(g, "for _, " .. value .. " in ipairs(opts) do")
    end
    inner.ints[#inner.ints + 1] = value
    loop_body(g, inner, depth - 1, continues)
    add(g, "end")
  end
end

--- Draws a string test that narrows a local to a literal, followed by nested tests (including `or` and a copy of the
--- local) with an assignment inside that widens the local back for the code after that `if`. Then draws a use that is
--- only sound if the local is not nil, after an assignment that makes it nil.
local function str_nest(g: Gen)
  local a, b = "\"'\"", "\"!\""
  local var = fresh(g, "c")
  add(g, "local " .. var .. ": string? = " .. Fuzz.pick(g.src, { a, a, a, a, "mstr()", b }))
  if g.src:int(0, 3) == 0 then
    local copy = fresh(g, "c")
    -- Explicitly typed: a copy of a local that its declaration narrowed has that narrowed type, to which nil is
    -- assignable by the language's own rule.
    add(g, "local " .. copy .. ": string? = " .. var)
    var = copy
  end
  if g.src:int(0, 1) == 0 then
    add(g, "if " .. var .. " == " .. a .. " or " .. var .. " == " .. b .. " then")
  else
    add(g, "if " .. var .. " == " .. a .. " then")
  end
  g.depth = g.depth + 1
  local levels = g.src:int(1, 3)
  -- Cleared to nil, or set to a string that is none of the literals.
  local wipes = g.src:int(0, 3) == 0
  local function level(left: integer)
    -- A second test of the same literal, or a plain `do` block, and its body.
    if g.src:int(0, 3) == 0 then
      add(g, "do")
    else
      add(g, "if " .. var .. " == " .. a .. " then")
    end
    g.depth = g.depth + 1
    if left > 1 then
      level(left - 1)
    else
      add(g, var .. " = " .. (if wipes then Fuzz.pick(g.src, { "nil", "mstr()" }) else Fuzz.pick(g.src, { "\"z\"", "\"z\"", b }) end))
    end
    g.depth = g.depth - 1
    add(g, "end")
    if left < levels and g.src:int(0, 2) > 0 then return end
    -- Indexes a table that only accepts the narrowed literals as keys, so any other string reads as nil.
    local plain_use = "#(" .. var .. " or \"\")"
    local uses: {string}
    if wipes then
      uses = { "#" .. var, "#" .. var, "#(" .. var .. " .. \"x\")", "#" .. var .. ":upper()", plain_use }
    else
      uses = { "keyed[" .. var .. "]", "keyed[" .. var .. "]", "keyed[" .. var .. "]", "keyed[" .. var .. "]", plain_use }
    end
    add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, uses))
  end
  level(levels)
  g.depth = g.depth - 1
  add(g, "end")
end

--- Draws a test of a field of `r` or `s`, followed by a new binding of that name (a local, a loop variable, a
--- parameter, or a copy of itself) and a use of its field. The other record's field is nil while the tested record's
--- field was not.
local function rebind(g: Gen, v: Vis)
  local p = Fuzz.pick(g.src, if g.src:int(0, 1) == 0 then { "r.a", "s.b" } else FIELDS end)
  local base, other = p:sub(1, 1), "s"
  if base == "s" then other = "r" end
  local close = true
  local form = g.src:int(0, 2)
  if form == 0 then
    add(g, "if " .. p .. " then")
  elseif form == 1 then
    add(g, "if " .. p .. " ~= nil then")
  else
    add(g, "if " .. p .. " == nil then " .. v.ret .. " end")
    close = false
  end
  if close then g.depth = g.depth + 1 end
  local use = "st.sink = st.sink + " .. (if g.src:int(0, 2) == 0 then "(" .. p .. " or 0)" else p .. " + 1" end)
  local k = g.src:int(0, 7)
  if k <= 1 then
    add(g, "local " .. base .. " = " .. other)
    add(g, use)
  elseif k <= 3 then
    add(g, "do")
    add(g, "  local " .. base .. " = " .. other)
    add(g, "  " .. use)
    add(g, "end")
  elseif k <= 5 then
    add(g, "for _, " .. base .. " in ipairs({ " .. other .. " }) do")
    add(g, "  " .. use)
    add(g, "end")
  elseif k == 6 then
    -- A parameter with the same name, in a function defined where the field is narrowed.
    local name = fresh(g, "f")
    if g.src:int(0, 1) == 0 then
      add(g, "local function " .. name .. "(" .. base .. ": R): integer")
      add(g, "  return " .. p .. " + 1")
      add(g, "end")
    else
      add(g, "local " .. name .. " = function(" .. base .. ": R): integer return " .. p .. " + 1 end")
    end
    add(g, "st.sink = st.sink + " .. name .. "(" .. other .. ")")
  else
    -- The same value: what is known of its fields stands.
    add(g, "local " .. base .. " = " .. base)
    add(g, use)
  end
  if close then
    g.depth = g.depth - 1
    add(g, "end")
  end
end

--- Draws a test of `p` and returns true if it opened a block that the caller must close.
local function test_of(g: Gen, p: string): boolean
  local close = true
  local form = g.src:int(0, 3)
  if form == 0 then
    add(g, "if " .. p .. " then")
  elseif form == 1 then
    add(g, "if " .. p .. " ~= nil then")
  elseif form == 2 then
    add(g, "assert(" .. p .. ")")
    close = false
  else
    add(g, "if type(" .. p .. ") == \"number\" then")
  end
  if close then g.depth = g.depth + 1 end
  return close
end

--- Draws a loop that reads a place tested as non-nil before the loop, then clears it in the loop body so the next
--- pass reads nil. Other loop generators do not carry surrounding tests into the body, so this function exercises how
--- a loop handles facts held from before it.
local function loop_drop(g: Gen, v: Vis)
  local pool: mut {string} = {}
  for _, c in ipairs(places(v)) do
    if not has(v.outer, c) then pool[#pool + 1] = c end
  end
  local p = Fuzz.pick(g.src, pool)
  -- Usually clears the place being read, and occasionally another place (which the checker may accept when no write
  -- to it reaches the place being read).
  local plan = drop_plan(g, v, if g.src:int(0, 3) == 0 then Fuzz.pick(g.src, pool) else p end, true)
  for _, line in ipairs(plan.pre) do
    add(g, line)
  end
  local close = test_of(g, p)
  local i = fresh(g, "k")
  local kind = g.src:int(0, 3)
  local tail = "end"
  if kind == 0 then
    add(g, "local " .. i .. " = 0")
    add(g, "while " .. i .. " < 3 do")
  elseif kind == 1 then
    add(g, "local " .. i .. " = 0")
    add(g, "repeat")
    tail = "until " .. i .. " >= 3"
  elseif kind == 2 then
    add(g, "for " .. i .. " = 1, 3 do")
  else
    add(g, "for " .. i .. " in ipairs(nums) do")
  end
  g.depth = g.depth + 1
  if kind <= 1 then add(g, i .. " = " .. i .. " + 1") end
  add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, { p .. " + 1", p, p .. " * 2", "(" .. p .. " or 0)" }))
  local conditional = g.src:int(0, 2) == 0
  if conditional then
    add(g, "if " .. i .. " == 1 then")
    g.depth = g.depth + 1
  end
  for _, line in ipairs(plan.body) do
    add(g, line)
  end
  if conditional then
    g.depth = g.depth - 1
    add(g, "end")
  end
  if g.shapes and g.src:int(0, 3) == 0 then
    -- A `break` that leaves the block of a `<close>` local runs its `__close`.
    local who = "r"
    if has(v.globals, p) then
      who = "g"
    elseif is_field(p) then
      who = p:sub(1, 1)
    end
    add(g, "if " .. i .. " >= 2 then")
    g.depth = g.depth + 1
    for _, line in ipairs(close_lines(g, who, "break")) do
      add(g, line)
    end
    g.depth = g.depth - 1
    add(g, "end")
  elseif g.src:int(0, 4) == 0 then
    add(g, "if " .. i .. " >= 2 then break end")
  end
  g.depth = g.depth - 1
  add(g, tail)
  -- What follows the loop is held to the test too.
  if g.src:int(0, 2) == 0 then
    add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, { p .. " + 1", p }))
  end
  if close then
    g.depth = g.depth - 1
    add(g, "end")
  end
end

--- Draws a test of a global with a block where a local shadows the global while a function sets the global. The code
--- after the block reads the global.
local function shadow_global(g: Gen)
  local name = fresh(g, "d")
  local set = g.src:int(0, 3)
  if set <= 1 then add(g, "local function " .. name .. "() G = nil end") end
  add(g, "if G then")
  add(g, "  do")
  -- Initializes from a literal rather than a call, because a call already drops what is known about the global.
  add(g, "    local G: integer? = " .. Fuzz.pick(g.src, { "1", "2", "nil" }))
  add(g, "    local _ = G")
  if set <= 1 then
    add(g, "    " .. name .. "()")
  elseif set == 2 then
    add(g, "    _G.G = nil")
  else
    -- The local, not the global.
    add(g, "    G = nil")
  end
  add(g, "  end")
  add(g, "  st.sink = st.sink + " .. Fuzz.pick(g.src, { "G + 1", "G", "(G or 0)" }))
  add(g, "end")
end

--- Draws a test of `p`, code that clears `p`, and a use of `p`: the plain shape of a dropped narrowing, without a
--- loop.
local function test_drop_use(g: Gen, v: Vis, p: string)
  local plan = drop_plan(g, v, p, true)
  for _, line in ipairs(plan.pre) do
    add(g, line)
  end
  local close = test_of(g, p)
  for _, line in ipairs(plan.body) do
    add(g, line)
  end
  add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, { p .. " + 1", p .. " + 1", p, "(" .. p .. " or 0)" }))
  if close then
    g.depth = g.depth - 1
    add(g, "end")
  end
end

--- Draws one of the shapes that the program's other statements do not reach.
local function shape(g: Gen, v: Vis, depth: integer)
  local k = g.src:int(0, 17)
  if k <= 2 then return str_nest(g) end
  if k <= 6 then return rebind(g, v) end
  if k <= 8 then return loop_drop(g, v) end
  if k == 9 then return guarded_use(g, v, depth) end
  if k <= 11 then return shadow_global(g) end
  -- Code that runs a metamethod or writes the global another way, without a prior test of the place it clears.
  if k <= 13 then return add(g, meta_stmt(g)) end
  if k <= 15 then
    for _, line in ipairs(drop_plan(g, v, "G", false).body) do
      add(g, line)
    end
    return
  end
  return test_drop_use(g, v, if g.src:int(0, 2) > 0 then "G" else Fuzz.pick(g.src, places(v)) end)
end

function Statements.stmt(g: Gen, v: Vis, depth: integer)
  if g.shapes and g.drawn < g.budget then
    -- Mostly at top level where the program runs it; a block or a function may not run.
    local top = g.depth == 0 and g.fn == 0
    if g.src:int(0, if top then 1 else 5 end) == 0 then
      g.drawn = g.drawn + 1
      return shape(g, v, depth)
    end
  end
  local k = g.src:int(0, 39)
  if k >= 28 and not g.calm then return guarded_use(g, v, depth) end
  if k >= 28 and k <= 30 then k = 7 + k % 3 end
  if k >= 31 then k = 15 + k % 5 end
  if k <= 2 then return declare(g, v) end
  if k <= 5 then return assign(g, v) end
  if k == 6 then return add(g, "st.sink = st.sink + " .. int_expr(g, v)) end
  if k <= 10 and depth > 0 then return if_chain(g, v, depth) end
  if k <= 12 then return assert_stmt(g, v) end
  if k <= 14 then return early_exit(g, v) end
  if k <= 19 and depth > 0 then return loop(g, v, depth) end
  if k == 20 then
    local name = fresh(g, "o")
    add(g, "local " .. name .. ": R? = pick()")
    v.recs[#v.recs + 1] = name
    return
  end
  if k == 21 then return proc(g, v) end
  if k == 22 and #v.procs > 0 then return add(g, Fuzz.pick(g.src, v.procs) .. "()") end
  if k == 23 then return add(g, "touch(" .. Fuzz.pick(g.src, { "r", "s" }) .. ")") end
  if k == 24 and depth > 0 then return fun(g, v, depth) end
  if k == 25 and #v.funs > 0 then
    return add(g, "st.sink = st.sink + " .. Fuzz.pick(g.src, v.funs) .. "(" .. place(g, v) .. ")")
  end
  if k >= 26 and v.continues then
    return add(g, "if " .. cond(g, v, 1).text .. " then continue end")
  end
  if k >= 26 and v.in_loop then
    return add(g, "if " .. cond(g, v, 1).text .. " then break end")
  end
  return add(g, "st.sink = st.sink + " .. int_expr(g, v))
end

--- Draws the prologue for a program that uses shapes: a global `G`, a function that returns a string or nil, a record
--- whose metamethods each write a field or the global, and `<close>` locals whose `__close` does the same.
local function prologue(g: Gen)
  local lines = g.lines
  local function writes(): string
    return Fuzz.pick(g.src, { "r.a = nil", "touch(r)", "touch(s)", "G = nil", "s.b = nil", "r.b = nil" })
  end
  local function emit(text: string)
    lines[#lines + 1] = text
  end
  emit("global G: integer? = maybe()")
  emit("local function mstr(): string?")
  emit("  st.count = st.count + 1")
  emit("  if st.count % 3 == 0 then return nil end")
  emit("  if st.count % 2 == 0 then return \"'\" end")
  emit("  return \"!\"")
  emit("end")
  emit("local enum K")
  emit("  \"'\"")
  emit("  \"!\"")
  emit("end")
  emit("local keyed: {K:integer} = { [\"'\"] = 1, [\"!\"] = 2 }")
  emit("local record M")
  emit("  v: integer")
  emit("  __add: function(M, M): M")
  emit("  __index: function(M, string): integer")
  emit("  __newindex: function(M, string, integer)")
  emit("  __len: function(M): integer")
  emit("  __eq: function(M, M): boolean")
  emit("  __concat: function(M, M): string")
  emit("end")
  emit("local mmt = {")
  emit("  __add = function(a: M, _b: M): M " .. writes() .. " return a end,")
  emit("  __index = function(_t: M, _k: string): integer " .. writes() .. " return 0 end,")
  emit("  __newindex = function(_t: M, _k: string, _x: integer) " .. writes() .. " end,")
  emit("  __len = function(_t: M): integer " .. writes() .. " return 0 end,")
  emit("  __eq = function(_a: M, _b: M): boolean " .. writes() .. " return true end,")
  emit("  __concat = function(_a: M, _b: M): string " .. writes() .. " return \"\" end,")
  emit("} as metatable<M>")
  emit("local mm: M = setmetatable({ v = 1 } as M, mmt)")
  emit("local mm2: M = setmetatable({ v = 2 } as M, mmt)")
  emit("local record Closer")
  emit("  fire: function()")
  emit("  __close: function(Closer)")
  emit("end")
  emit("local close_mt = { __close = function(c: Closer) c.fire() end } as metatable<Closer>")
  emit("local function closer(f: function()): Closer")
  emit("  return setmetatable({ fire = f } as Closer, close_mt)")
  emit("end")
  emit("local clo_r = closer(function() touch(r) end)")
  emit("local clo_s = closer(function() touch(s) end)")
  emit("local clo_g = closer(function() G = nil end)")
end

--- Returns a program combining the header `text` with `body` wrapped in a `main` function that it calls.
local function whole(text: string, body: string): string
  return text .. "local function main(): integer\n" .. body .. "\nend\nlocal _ = main()\n"
end

--- Returns a header and well-formed statements to follow it, ending with a return of `st.sink`.
local function gen_parts(src: Fuzz.Source): string, string
  local g: Gen = { src = src, lines = {}, id = 0, fuel = 45, depth = 0, calm = src:int(0, 3) == 0, want_continue = false,
    fn = 0, shapes = false, budget = 0, drawn = 0 }
  g.shapes = src:int(0, 3) == 0
  -- The other statements of a program with shapes are mostly calm, so that
  -- a shape the checker takes is not hidden by a refusal elsewhere.
  if g.shapes and not g.calm then g.calm = src:int(0, 3) > 0 end
  g.budget = src:int(1, 3)
  local text = header(src:int(0, 2))
  local v: Vis = { ints = {}, recs = {}, procs = {}, funs = {}, focus = {}, rfocus = {}, outer = {}, globals = {},
    in_loop = false, continues = false, ret = "return st.sink" }
  if g.shapes then
    prologue(g)
    v.globals = { "G" }
  end
  -- Two locals to begin with, so that the draws have places to test.
  for _ = 1, 2 do
    local name = fresh(g, "x")
    add(g, "local " .. name .. ": integer? = " .. opt_expr(g, v))
    v.ints[#v.ints + 1] = name
  end
  local n = 0
  while g.fuel > 0 and Fuzz.more(src, n, 8) do
    n = n + 1
    Statements.stmt(g, v, 3)
  end
  if g.shapes and g.drawn == 0 then
    g.fuel = math.max(g.fuel, 20)
    shape(g, v, 3)
  end
  if g.calm then
    -- A calm program ends with the constructs the property wants to have run:
    -- a chain with an `elseif`, a loop, a guard that leaves.
    g.fuel = 20
    if_chain(g, v, 2, 1)
    g.want_continue = true
    loop(g, v, 2, 0, true)
    g.want_continue = false
    loop(g, v, 2, 2)
    loop(g, v, 2, 1)
    loop(g, v, 2, 3)
    loop(g, v, 2)
    early_exit(g, v)
    -- Draws constructs the property requires so a run of 64 draws reaches each construct regardless of how many draws
    -- include shapes.
    proc(g, v)
    add(g, assert(v.procs[#v.procs], "proc made one") .. "()")
    assert_stmt(g, v)
    -- A loop that leaves on a test of drawn places.
    local i = fresh(g, "i")
    local inner = nest(v)
    inner.in_loop = true
    inner.continues = false
    inner.focus = {}
    inner.rfocus = {}
    add(g, "for " .. i .. " = 1, 3 do")
    g.depth = g.depth + 1
    -- The loop exits if the place is nil, so the code after it knows the place is not nil.
    local p = place(g, inner)
    add(g, "if " .. Fuzz.pick(g.src, { "not " .. p, p .. " == nil", "not (type(" .. p .. ") == \"number\")" }) .. " then break end")
    inner.focus[#inner.focus + 1] = p
    add(g, "st.sink = st.sink + " .. p .. " + 1")
    Statements.stmt(g, inner, 1)
    g.depth = g.depth - 1
    add(g, "end")
  end
  g.lines[#g.lines + 1] = "return st.sink"
  return text, table.concat(g.lines, "\n")
end

--- Returns a well-formed program.
local function gen_program(src: Fuzz.Source): string
  local text, body = gen_parts(src)
  return whole(text, body)
end

--- Returns a program, with one in three edited at random bytes. Edits apply either to the whole program or to the
--- statements alone, so a cut between two statements is still a program.
local function gen_any(src: Fuzz.Source): string
  local text, body = gen_parts(src)
  local edited = src:int(0, 5)
  if edited == 0 then return Fuzz.mutate(src, whole(text, body), 3) end
  if edited == 1 then body = Fuzz.mutate(src, body, 3) end
  return whole(text, body)
end

local record programs
  --- Returns a well-formed program. Used as the generator for the soundness property.
  mut well_formed: function(Fuzz.Source): string
  --- Returns a well-formed program, with one in three edited at random bytes. Used as the generator for the totality
  --- property.
  mut any: function(Fuzz.Source): string
end

programs.well_formed = gen_program
programs.any = gen_any

return programs
