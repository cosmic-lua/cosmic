--- A C file's syntax tree, as clang's own text dump of it describes it.
---
--- `bin/zig cc` carries clang, and `-Xclang -ast-dump` has it print the
--- whole typed tree of a translation unit, one node to a line. That is
--- the only C parser this tree needs: it has already resolved every
--- include, expanded every macro and typed every expression, which no
--- parser written here could do without growing into a compiler.
---
--- The dump's own shape, which `parse` reads:
---
---     |-FunctionDecl 0x7f.. <core/surface.c:41:1, line:70:1> line:41:12 used print 'int (lua_State *)' static
---     | `-CompoundStmt 0x7f.. <col:40, line:70:1>
---
--- A node's depth is the width of the tree-drawing prefix before it, two columns a level. Its kind comes next, then
--- its address, then the source range it spans in angle brackets, then (for a declaration) the position of its name,
--- then whatever that kind prints: types in single quotes, a cast's kind in angle brackets, a referenced
--- declaration's kind, address and name.
---
--- A position is written only as far as it differs from the one printed just before it, in document order: `col:9`
--- keeps the last line and file, `line:12:3` keeps the last file. So every position on every line is read, including
--- those of declarations `parse` then drops, or the first position after a dropped header declaration would be read
--- against the wrong file. Positions are where a token was SPELLED: a node a macro expanded to sits in the header
--- that defines the macro, and its arguments back in the file that wrote them.
---
--- Only declarations whose own position is in this tree's own C are kept (see `own`): a translation unit's system and
--- vendored headers are most of its dump and none of them is checked here.
---
--- This uses the text dump rather than `-ast-dump=json`. The JSON names each field, but it also gives a position only
--- as far as it differs. It is 12 to 18 times the size (core/json.c's is 109 MB against 6 MB, core/vector.c's 245 MB
--- against 20 MB) and takes clang two to three times as long to print, before any of it is read.

local String = require("cosmic.string")

local record tree
  --- One node of the dump.
  record Node
    --- The node's kind, as clang names it: "CallExpr", "IfStmt".
    --- A child slot the kind leaves empty is a node of kind "<<<NULL>>>".
    kind: string
    --- Its address, which is how a reference names what it refers to. Nil if the dump gives no address, such as for a
    --- null slot.
    id?: string
    --- Where the node begins, as spelled. Nil if the dump gives no position.
    file?: string
    line?: integer
    col?: integer
    --- Everything the line prints after its range and position: types,
    --- names, a cast's kind, an operator.
    text: string
    children: mut {tree.Node}
    mut parent?: tree.Node
    --- What [`referent`], [`callee`], [`canonical_type`] and [`operator`]
    --- returned the first time, so a rule that asks again reads it.
    --- Each has a flag saying it was asked, since nil is a result.
    mut referent_cache?: tree.Referent
    mut referent_asked?: boolean
    mut callee_cache?: string
    mut callee_asked?: boolean
    mut canonical_cache?: string
    mut canonical_asked?: boolean
    mut operator_cache?: string
    mut operator_asked?: boolean
  end
  --- What a reference refers to, as the dump spells it.
  record Referent
    --- "Function", "Var", "ParmVar".
    kind: string
    --- The address of the declaration it refers to.
    id: string
    name: string
  end
end

--- Returns true if `file`, as the dump names it, is C of this tree's own rather than a system header, a vendored
--- library, or a position the compiler made up (`<built-in>`, `<scratch space>`).
local function own(file: string?): boolean
  if file == nil or file == "" then return false end
  local first = file:sub(1, 1)
  if first == "/" or first == "<" then return false end
  return file:sub(1, 7) ~= "vendor/"
end

--- Returns `file` as the tree names it, relative to `root` when `file` is under `root`.
local function normalized(file: string, root: string?): string
  while file:sub(1, 2) == "./" do
    file = file:sub(3)
  end
  if root ~= nil and String.starts_with(file, root .. "/") then
    file = file:sub(#root + 2)
  end
  return file
end

--- The running position of the dump: what an abbreviated position is
--- read against.
local record Cursor
  mut file: string
  mut line: integer
  root: string?
end

--- Reads one position against `at`, moves `at` to it, and returns it.
--- Anything that is not a position (`invalid sloc`) leaves `at` alone.
local function located(at: Cursor, s: string): string?, integer?, integer?
  -- Most positions are one of the two short forms, and the first byte
  -- says which one a position could be.
  local first = s:byte(1)
  if first == 99 then -- c
    local col = s:match("^col:(%d+)$")
    if col ~= nil then
      return at.file, at.line, math.tointeger(tonumber(col))
    end
  elseif first == 108 then -- l
    local line, lcol = s:match("^line:(%d+):(%d+)$")
    local line_number = if line ~= nil then math.tointeger(tonumber(line)) else nil end
    if line_number ~= nil then
      at.line = line_number
      return at.file, line_number, math.tointeger(tonumber(lcol))
    end
  end
  local file, fline, fcol = s:match("^(.+):(%d+):(%d+)$")
  local file_line = if fline ~= nil then math.tointeger(tonumber(fline)) else nil end
  if file ~= nil and file_line ~= nil then
    at.file = normalized(file, at.root)
    at.line = file_line
    return at.file, file_line, math.tointeger(tonumber(fcol))
  end
  return nil, nil, nil
end

--- Returns true if `word` is a position of the kind a declaration prints for its name after its range.
local function is_position(word: string): boolean
  return word:match("^col:%d+$") ~= nil or word:match("^line:%d+:%d+$") ~= nil or
    word:match("^[^']+:%d+:%d+$") ~= nil
end

--- What a node's line gives before its text; nil for what the dump leaves out.
local record Header
  id: string?
  file: string?
  line: integer?
  col: integer?
  --- Where the remaining text starts in the line.
  text_at: integer
end

--- Splits `rest`, what follows a node's kind, into its address, begin
--- position and the offset of the text after them, reading every position
--- against `at` on the way.
local function header(at: Cursor, rest: string): Header
  local id = rest:match("^ (0x%x+)")
  local pos = 1
  if id ~= nil then
    pos = #id + 2
  end
  -- `prev 0x..` and `parent 0x..` sit between an address and a range.
  while true do
    local skipped = rest:match("^ %a+ 0x%x+", pos)
    if skipped == nil then break end
    pos = pos + #skipped
  end
  local file, line, col: string?, integer?, integer?
  if rest:sub(pos, pos + 1) == " <" then
    -- The range is balanced: `<<built-in>:1:1, col:5>` nests one.
    local _, stop = rest:find("^%b<>", pos + 1)
    stop = stop or (pos + 1)
    local range = rest:sub(pos + 2, stop - 1)
    local from = 1
    while true do
      local comma = range:find(", ", from, true)
      local f, l, c = located(at, range:sub(from, (comma or (#range + 1)) - 1))
      if file == nil and f ~= nil then
        file, line, col = f, l, c
      end
      if comma == nil then break end
      from = comma + 2
    end
    pos = stop + 1
    local word = rest:match("^ (%S+)", pos)
    if word ~= nil and is_position(word) then
      -- A declaration that begins with a system header's macro, `bool`
      -- (<stdbool.h>) above all, is placed at its name, where this
      -- tree spelled it, rather than in the header.
      local f, l, c = located(at, word)
      if not own(file) and own(f) then
        file, line, col = f, l, c
      end
      pos = pos + #word + 1
    end
  end
  return { id = id, file = file, line = line, col = col, text_at = pos + 1 }
end

--- Moves the cursor `at` past the positions on one line of `dump`, which it reads as `header` does. The line's kind
--- ends at `kind_end` and the line ends before `stop`. A line of a dropped declaration needs no more than this.
local function moved(at: Cursor, dump: string, kind_end: integer, stop: integer)
  local _, id_end = dump:find("^ 0x%x+", kind_end)
  local pos = if id_end then id_end + 1 else kind_end end
  while true do
    local _, skipped = dump:find("^ %a+ 0x%x+", pos)
    if skipped == nil then break end
    pos = skipped + 1
  end
  if dump:byte(pos) ~= 32 or dump:byte(pos + 1) ~= 60 then return end
  local _, range_end = dump:find("^%b<>", pos + 1)
  if range_end == nil or range_end >= stop then range_end = pos + 1 end
  local range = dump:sub(pos + 2, range_end - 1)
  local from = 1
  while true do
    local comma = range:find(", ", from, true)
    local _, _, _ = located(at, range:sub(from, (comma or (#range + 1)) - 1))
    if comma == nil then break end
    from = comma + 2
  end
  local word = dump:match("^ (%S+)", range_end + 1)
  if word ~= nil and is_position(word) then
    local _, _, _ = located(at, word)
  end
end

--- Returns the text start position, address and first column of the line in `dump` whose kind ends at `kind_end`, if
--- every position on the line is a column alone. Most lines are, and they leave the cursor where it is. Returns 0 for
--- any other line, which `header` reads.
local function columns(dump: string, kind_end: integer): integer, string, string
  local id, col, past = dump:match("^ (0x%x+) <col:(%d+), col:%d+> ()", kind_end)
  if id == nil then
    id, col, past = dump:match("^ (0x%x+) <col:(%d+)> ()", kind_end)
  end
  if id == nil or col == nil or past == nil then return 0, "", "" end
  if dump:byte(past) == 39 then return past, id, col end -- a type's quote
  -- A declaration's name, placed on the same line.
  local named = dump:match("^col:%d+ ()", past)
  if named == nil then return 0, "", "" end
  return named, id, col
end

--- Returns the declarations of this tree's own C in `dump`, a translation unit's text dump, each with its whole
--- subtree. When `root` is given, a file under `root` is named relative to `root`, as a compile from the root names
--- it.
function tree.parse(dump: string, root?: string): {tree.Node}
  local at: Cursor = { file = "", line = 0, root = root }
  local out: mut {tree.Node} = {}
  -- The innermost open node at each depth. Depth 1 is a top-level declaration, or nil while a declaration that is not
  -- kept is skipped.
  local open: mut {integer: tree.Node} = {}
  local keeping = false
  local size = #dump
  local pos = 1
  -- Offset of the next position that names a line, at or after the last place it was searched from.
  local moves_at = 0
  while pos <= size do
    local stop = dump:find("\n", pos, true) or (size + 1)
    local from = pos
    pos = stop + 1
    if stop > from then
      local lead = dump:byte(from)
      local nested = lead == 124 or lead == 32 or lead == 96
      if not keeping and nested and dump:byte(from + 1) ~= 45 then
        -- A line of a dropped declaration only has to move the cursor. A position that moves the cursor holds a line
        -- and a column, `:4:12`. Most lines have no such position. The next one in the dump is found once for all the
        -- lines before it.
        if moves_at < from then moves_at = dump:find(":%d+:%d", from) or (size + 1) end
        if moves_at < stop then
          local dash = dump:find("-", from, true) or stop
          if dash < stop then moved(at, dump, dump:find("%s", dash) or stop, stop) end
        end
      else
        -- The prefix (the bars, spaces and backticks that nest the line, ended by `-`) is everything up to the line's
        -- first `-`.
        local first = from
        if nested then
          local dash = dump:find("-", from, true)
          if dash ~= nil and dash < stop then first = dash + 1 end
        end
        local depth = (first - from) // 2
        local kind_end = dump:find("%s", first) or stop
        local text_at, id, col = columns(dump, kind_end)
        local node: tree.Node
        if text_at > 0 then
          node = {
            kind = dump:sub(first, kind_end - 1), id = id, file = at.file, line = at.line,
            col = math.tointeger(tonumber(col)), text = dump:sub(text_at, stop - 1), children = {},
          }
        else
          local rest = dump:sub(kind_end, stop - 1)
          local head = header(at, rest)
          node = {
            kind = dump:sub(first, kind_end - 1), id = head.id, file = head.file, line = head.line, col = head.col,
            text = rest:sub(head.text_at), children = {},
          }
        end
        if depth == 1 then
          keeping = own(node.file)
          if keeping then out[#out + 1] = node end
        elseif depth > 1 then
          local parent = open[depth - 1]
          node.parent = parent
          if parent ~= nil then parent.children[#parent.children + 1] = node end
        end
        open[depth] = node
      end
    end
  end
  return out
end

--- Returns the first single-quoted string in `node.text`: an expression's type, or the type of a declaration's name,
--- as written (`'lua_Integer':'long long'` gives "lua_Integer"). Returns nil if `node.text` contains no single-quoted
--- string.
function tree.type_of(node: tree.Node): string?
  return node.text:match("'([^']*)'")
end

--- Returns the type of `node` with all typedefs resolved: the second type of a sugared pair
--- (`'lua_Integer':'long long'`), or the only quoted type. Returns nil if `node.text` contains no single-quoted
--- string.
function tree.canonical_type(node: tree.Node): string?
  if node.canonical_asked == true then return node.canonical_cache end
  local written, canonical = node.text:match("^[^']*'([^']*)':'([^']*)'")
  local answer: string? = canonical or written or tree.type_of(node)
  node.canonical_cache = answer
  node.canonical_asked = true
  return answer
end

--- Returns the operator of a unary or binary operator node: the last quoted word of `node.text`, such as `'='` or
--- `'<'`. Returns nil if `node.text` does not end with a quoted word.
function tree.operator(node: tree.Node): string?
  if node.operator_asked == true then return node.operator_cache end
  local op = node.text:match("'([^']*)'$")
  node.operator_cache = op
  node.operator_asked = true
  return op
end

--- Returns what a reference node refers to, or nil if `node` is not a reference.
function tree.referent(node: tree.Node): tree.Referent?
  if node.kind ~= "DeclRefExpr" then return nil end
  if node.referent_asked == true then return node.referent_cache end
  local kind, id, name = node.text:match(" (%a+) (0x%x+) '([^']*)'")
  local found: tree.Referent? = nil
  if kind ~= nil and id ~= nil and name ~= nil then
    found = { kind = kind, id = id, name = name }
  end
  node.referent_cache = found
  node.referent_asked = true
  return found
end

--- Returns `node` with all surrounding implicit conversions and parentheses stripped.
function tree.bare(node: tree.Node): tree.Node
  while (node.kind == "ImplicitCastExpr" or node.kind == "ParenExpr") and
      #node.children == 1 do
    node = node.children[1]!
  end
  return node
end

--- Returns the name of the function `call` calls directly, or nil for a call through a pointer.
function tree.callee(call: tree.Node): string?
  if call.kind ~= "CallExpr" or #call.children == 0 then return nil end
  if call.callee_asked == true then return call.callee_cache end
  local r = tree.referent(tree.bare(call.children[1]))
  local name: string? = nil
  if r ~= nil and r.kind == "Function" then name = r.name end
  call.callee_cache = name
  call.callee_asked = true
  return name
end

--- Returns the first node under `node`, including `node` itself, spelled in this tree's own C, or nil if no such node
--- exists.
local function own_within(node: tree.Node): tree.Node?
  if own(node.file) then return node end
  for _, child in ipairs(node.children) do
    local found = own_within(child)
    if found ~= nil then return found end
  end
  return nil
end

--- Returns the node in this tree's own C whose file and line `node` belongs to. If `node` was spelled in this tree's
--- own C, returns `node` itself. A node from a macro expansion is placed where the macro was used: at its first
--- argument written in this tree's own C, or else at the nearest enclosing node written there. Returns nil if no such
--- node exists.
function tree.placed(node: tree.Node): tree.Node?
  local within = own_within(node)
  if within ~= nil then return within end
  local at = node.parent
  while at ~= nil do
    if own(at.file) then return at end
    at = at.parent
  end
  return nil
end

return tree
