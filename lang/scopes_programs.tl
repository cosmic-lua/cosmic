--- Generates test programs for [`lang.scopes`]. The programs bind and use names in every way Lua's scoping allows:
--- nested blocks and functions, shadowing, `local x = x`, `repeat ... until`, loop variables, and assignments to
--- names from an enclosing function. They use the subset of the grammar that Teal shares, so the fork and the checker
--- read the same text. Names come from a small pool so a name is often bound twice and used inside a nested function,
--- with an occasional unbound name that acts as a global.
local record Programs
  record Options
    --- Whether a program may assign a loop's control variable, which Lua 5.5 refuses.
    loop_writes: boolean
    --- Whether a program may use a name that nothing declares.
    unknown: boolean
  end

  --- Generates a program from the integers `draw` returns, each within the requested range.
  generate: function(draw: function(min: integer, max: integer): integer, options: Options): string
end

local POOL <const>: {string} = { "a", "b", "c", "d", "e", "f", "g", "h" }

local record Gen
  draw: function(min: integer, max: integer): integer
  out: mut {string}
  --- The names in scope as the draw sees them, innermost last, and whether each is a loop's control variable.
  seen: mut {string}
  readonly: mut {boolean}
  options: Programs.Options
end

--- Generators called before they are defined.
local record Walk
end

local function pick(g: Gen, choices: {string}): string
  local choice = assert(choices[g.draw(1, #choices)], "the draw is within the choices")
  return choice
end

--- Returns true if a list with `have` of at most `max` elements takes another element. Draws before each element so a
--- shrinking input can drop any element.
local function more(g: Gen, have: integer, max: integer): boolean
  return have < max and g.draw(0, math.max(1, (max + 1) // 2)) ~= 0
end

local function add(g: Gen, ...: string)
  for _, appended in ipairs({ ... }) do
    g.out[#g.out + 1] = appended
  end
end

local function declare(g: Gen, name: string, readonly: boolean)
  g.seen[#g.seen + 1] = name
  g.readonly[#g.readonly + 1] = readonly
end

local function forget(g: Gen, mark: integer)
  for _ = #g.seen, mark + 1, -1 do
    g.seen[#g.seen] = nil
    g.readonly[#g.readonly] = nil
  end
end

--- Returns a name to read: usually one in scope, sometimes any name from the pool.
local function use(g: Gen): string
  local n = #g.seen
  if n > 0 and g.draw(1, 10) <= 8 then
    local name = assert(g.seen[g.draw(1, n)], "the draw is within the names in scope")
    return name
  end
  local name = pick(g, POOL)
  if not g.options.unknown then
    for i = n, 1, -1 do
      if g.seen[i] == name then
        return name
      end
    end
    return if n > 0 then g.seen[g.draw(1, n)] or "print" else "print" end
  end
  return name
end

local function gen_list(g: Gen, depth: integer, max: integer)
  local n = 0
  while n == 0 or more(g, n, max) do
    if n > 0 then
      add(g, ",")
    end
    n = n + 1
    Walk.gen_exp(g, depth)
  end
end

--- Generates a function literal or the rest of a `local function`: `(params) body end`.
local function gen_function(g: Gen, depth: integer)
  local mark = #g.seen
  add(g, "(")
  for i = 1, g.draw(0, 2) do
    local name = pick(g, POOL)
    add(g, if i > 1 then "," else "" end, name)
    declare(g, name, false)
  end
  add(g, ")", "\n")
  Walk.gen_block(g, depth - 1, false)
  add(g, "end")
  forget(g, mark)
end

function Walk.gen_exp(g: Gen, depth: integer)
  local k = g.draw(1, if depth > 0 then 9 else 3 end)
  if k <= 3 then
    add(g, use(g))
  elseif k == 4 then
    add(g, tostring(g.draw(0, 99)))
  elseif k == 5 then
    Walk.gen_exp(g, depth - 1)
    add(g, pick(g, { "+", "..", "==", "and", "or" }))
    Walk.gen_exp(g, depth - 1)
  elseif k == 6 then
    add(g, use(g), "(")
    gen_list(g, depth - 1, 2)
    add(g, ")")
  elseif k == 7 then
    add(g, "function")
    gen_function(g, depth)
  elseif k == 8 then
    add(g, "{")
    gen_list(g, depth - 1, 3)
    add(g, "}")
  else
    add(g, use(g), ".", "k")
  end
end

local function gen_statement(g: Gen, depth: integer, loop: boolean)
  local k = g.draw(1, if depth > 0 then 13 else 4 end)
  local mark = #g.seen
  if k <= 3 then
    local names: mut {string} = {}
    for _ = 1, g.draw(1, 3) do
      local picked = pick(g, POOL)
      names[#names + 1] = picked
    end
    -- `local x = x`, the copy that does not shadow.
    local copy = #g.seen > 0 and g.draw(1, 5) == 1
    if copy then
      local source_name = assert(g.seen[g.draw(1, #g.seen)], "the draw is within the names in scope")
      names = { source_name }
    end
    add(g, "local", table.concat(names, ", "), "=")
    if copy then
      local copied = assert(names[1], "the copy has a name")
      add(g, copied)
    else
      gen_list(g, depth, 3)
    end
    for _, name in ipairs(names) do
      declare(g, name, false)
    end
    return
  elseif k == 4 then
    local name = use(g)
    for i = #g.seen, 1, -1 do
      if g.seen[i] == name and g.readonly[i] == true and not g.options.loop_writes then
        add(g, "print", "(", name, ")")
        return
      end
    end
    -- A first target that is an index holding a function, which assigns names of its own.
    local indexed = depth > 0 and g.draw(1, 4) == 1
    if indexed then
      add(g, use(g), "[", "function")
      gen_function(g, depth)
      add(g, "]", ",")
    end
    add(g, name, "=")
    Walk.gen_exp(g, depth)
    if indexed then
      add(g, ",")
      Walk.gen_exp(g, depth)
    end
  elseif k == 5 then
    add(g, use(g), "(")
    gen_list(g, depth - 1, 2)
    add(g, ")")
  elseif k == 6 then
    local name = pick(g, POOL)
    add(g, "local", "function", name)
    declare(g, name, false)
    gen_function(g, depth)
    return
  elseif k == 7 then
    add(g, "do", "\n")
    Walk.gen_block(g, depth - 1, loop)
    add(g, "end")
  elseif k == 8 then
    add(g, "if")
    Walk.gen_exp(g, depth - 1)
    add(g, "then", "\n")
    Walk.gen_block(g, depth - 1, loop)
    if g.draw(1, 2) == 1 then
      add(g, "elseif")
      Walk.gen_exp(g, depth - 1)
      add(g, "then", "\n")
      Walk.gen_block(g, depth - 1, loop)
    end
    if g.draw(1, 2) == 1 then
      add(g, "else", "\n")
      Walk.gen_block(g, depth - 1, loop)
    end
    add(g, "end")
  elseif k == 9 then
    add(g, "while")
    Walk.gen_exp(g, depth - 1)
    add(g, "do", "\n")
    Walk.gen_block(g, depth - 1, true)
    add(g, "end")
  elseif k == 10 then
    local name = pick(g, POOL)
    add(g, "for", name, "=", "1", ",", "#", "{")
    Walk.gen_exp(g, depth - 1)
    add(g, "}", "do", "\n")
    declare(g, name, true)
    Walk.gen_block(g, depth - 1, true)
    add(g, "end")
  elseif k == 11 then
    local first, second = pick(g, POOL), pick(g, POOL)
    add(g, "for", first, ",", second, "in", "pairs", "(", "{")
    Walk.gen_exp(g, depth - 1)
    add(g, "}", ")", "do", "\n")
    declare(g, first, true)
    declare(g, second, false)
    Walk.gen_block(g, depth - 1, true)
    add(g, "end")
  elseif k == 12 then
    -- The `until` reads the names of the body.
    add(g, "repeat", "\n")
    Walk.gen_block(g, depth - 1, true, true)
    add(g, "until")
    Walk.gen_exp(g, depth - 1)
  elseif loop then
    add(g, "break")
  else
    add(g, "print", "(")
    Walk.gen_exp(g, depth - 1)
    add(g, ")")
  end
  forget(g, mark)
end

function Walk.gen_block(g: Gen, depth: integer, loop: boolean, keep?: boolean)
  local mark = #g.seen
  local n = 0
  while more(g, n, 5) do
    n = n + 1
    gen_statement(g, depth, loop)
    add(g, "\n")
  end
  if g.draw(1, 6) == 1 then
    add(g, "return")
    Walk.gen_exp(g, depth - 1)
    add(g, "\n")
  end
  if keep ~= true then
    forget(g, mark)
  end
end

function Programs.generate(draw: function(min: integer, max: integer): integer, options: Programs.Options): string
  local g: Gen = { draw = draw, out = {}, seen = {}, readonly = {}, options = options }
  Walk.gen_block(g, 3, false)
  return table.concat(g.out, " ")
end

return Programs
