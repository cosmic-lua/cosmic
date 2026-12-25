--- The review checklist's mechanical items, checked over a C file's
--- syntax tree ([`internal.build.c.tree`]) rather than by a reader.
---
--- Each rule is a promise doc/c.md's checklist makes, narrowed to what
--- can be decided from one function's tree in source order:
---
--- - "narrowed-integer": an integer taken from Lua is cast to a narrower
---   type without first being compared against a bound. A `lua_Integer`
---   that does not fit wraps silently; `cosmic_checkint` and
---   `cosmic_optint` (core/check.h) refuse it.
--- - "above-buffer": a value sits above an open `luaL_Buffer` when a
---   buffer call other than `luaL_addvalue` is made. Every other buffer
---   call needs the buffer's own slot on top.
--- - "held-across-raise": a resource held in a C local -- memory, a
---   descriptor, a stream, a directory, a statement -- is still held at a
---   call that can raise. The raise unwinds past the C frame, and nothing
---   releases what it held; a guard (core/guard.h) does.
--- - "string-after-pop": a pointer into a Lua string, taken from a slot
---   counted from the top, is read after the string has left the stack.
---   Nothing keeps a popped string alive; copy it first.
--- - "returned-shape": a binding of the syscall table returns a count of
---   values its declaration in core/syscalls.h (or core/process.h) does
---   not, or a fallible one returns two -- a failure without its errno
---   (core/fail.h).
--- - "failure-shape": a fallible binding fails in the other shape than
---   its declaration's: one declared `boolean`, an effect, fails through
---   `cosmic_fail_effect` (false, error, errno); one declared a value
---   fails through `cosmic_fail` (nil, error, errno) and never returns a
---   bare true -- directly, or through a helper of the file that returns
---   only that shape. internal/build/gen_syscalls.tl refuses `boolean|nil`, which is
---   neither.
--- - "pass-fail-int": a function a header declares to return `int` (a
---   file's own helpers are not held to it, only its header's promises)
---   returns only 0, 1 or a truth -- a comparison, a bool, a call of a
---   helper of the file that returns only truths, a local given only
---   truths. It is a pass or a fail, and returns `bool`. One that forwards
---   a library's status stays `int`, its contract said at its declaration.
--- - "constant-return": a function of external linkage returns the same
---   constant on every path, which tells its caller nothing: it returns
---   void. `main`, and a function handed the state first, whose `int`
---   may be a count of the values it left, are not.
--- - "true-alone": a `lua_CFunction` returns `true` and nothing else on
---   every path (`lua_pushboolean(L, 1); return 1;` or `cosmic_ok`), so
---   it returns no values.
--- - "descriptor-argument": either a binding of the syscall table whose
---   declaration takes a descriptor (internal.build.gen_syscalls's `descriptor`)
---   does not take it through `cosmic_checkfd` or `cosmic_argfd`
---   (core/check.h), directly or through a helper of the file it hands
---   the argument's position to; or any function takes a descriptor --
---   a local named `fd`, `dirfd`, `sock`, `*_fd` or `fd_*`, declared
---   with or assigned -- straight from `cosmic_checkint` or the like.
---   Either would pass the descriptor a portable start retains on the
---   artifact, through which every module the program carries could be
---   read.
--- - "single-file": a function a header declares is referred to by no
---   translation unit but the one defining it, so it belongs to that file,
---   static, out of the header. It is decided over a whole tree at once,
---   under every variant the core is built for
---   ([`rules.unit`], [`rules.single_file`]), so `internal.build.c` finds it only when
---   every C file is checked together.
---
--- "pass-fail-int", "constant-return" and "true-alone" read the code
--- one platform's preprocessor leaves (internal.build.c compiles for
--- x86_64-linux-musl): a function whose returns differ under an `#ifdef`
--- is judged by the branch compiled, and one the other branch makes a
--- real result is exempted in `exempt`, with the reason.
---
--- The walk is source order, not a flow analysis. A branch that ends --
--- in a `return`, a `goto`, or a call that never returns -- leaves what
--- it did behind it; one that falls through joins the other, holding
--- whatever either holds. A test of a local against NULL, or of a
--- descriptor against 0, says it holds nothing on the side where it is
--- absent. A loop body is walked once, as if it might not run. What this
--- cannot see is said in `exempt`, with the reason, rather than worked
--- around in the code it checks.

local String = require("cosmic.string")
local tree = require("internal.build.c.tree")
local plural = require("internal.build.plural")

local type Node = tree.Node

local record rules
  --- One broken promise.
  record Finding
    file: string
    line: integer
    --- Which rule: "narrowed-integer", "above-buffer",
    --- "held-across-raise", "string-after-pop", "returned-shape",
    --- "failure-shape", "pass-fail-int", "constant-return", "true-alone",
    --- "descriptor-argument", "single-file".
    rule: string
    --- The function it is in.
    within: string
    message: string
    --- The names of the variants ([`internal.build.c`]'s `variants`) whose syntax
    --- tree it was found in; nil from `check`, which sees one tree.
    mut variants?: mut {string}
  end

  --- Where a declaration is: the file it is written in and its line (0 where the dump gives none), so that a unit
  --- can be kept as text and read back without the tree it was read from.
  record Place
    file: string
    line: integer
  end

  --- What one translation unit defines that a header declares, and
  --- every function it refers to: what "single-file" is read from, once
  --- every unit of the tree has been.
  record Unit
    file: string
    --- The functions it defines that a header declares, neither static
    --- nor inline, to where that declaration is.
    defines: mut {string: rules.Place}
    --- The names of the functions it refers to anywhere.
    refers: mut {string: boolean}
  end

  --- What core/syscalls.h or core/process.h declares a binding returns:
  --- how many values, and whether the last is an errno or a code, so
  --- that a failure is three of them.
  record Declared
    count: integer
    fallible: boolean
    --- Whether what it returns on success is `boolean`: an effect, whose
    --- failure is `false`, rather than a value, whose failure is `nil`.
    effect: boolean
    --- The positions of the arguments that are descriptors of this
    --- process (internal.build.gen_syscalls's `descriptor`), or nil for none.
    descriptors: {integer}
  end
end

--- The findings a rule cannot see past, and why each is not one, by
--- `"<file> <function> <rule>"`.
local exempt: {string: string} = {
  ["core/spawn.c cosmic_sys_relaunch descriptor-argument"] =
    "its artifact_fd and core_fd are the numbers the child is to see its " ..
    "descriptors as, 3 to 255, not descriptors of this process",
  ["core/wasm/compat.h cosmic_wasm_getpid single-file"] =
    "the core for wasm calls it by the name `getpid`, for which that header puts it, in files this check reads as native",
  ["core/wasm/compat.h cosmic_wasm_fchmod single-file"] =
    "the core for wasm calls it by the name `fchmod`, for which that header puts it, in files this check reads as native",
  ["core/wasm/compat.h cosmic_wasm_fchmodat single-file"] =
    "the core for wasm calls it by the name `fchmodat`, for which that header puts it, in files this check reads as native",
  ["core/wasm/compat.h cosmic_wasm_has_child single-file"] =
    "core/syscalls_basic.c calls it in the core for wasm, in a branch this check, which reads it as native, leaves out",
  ["core/wasm/compat.h cosmic_wasm_without single-file"] =
    "core/syscalls_fs.c calls it in the core for wasm, in a branch this check, which reads it as native, leaves out",
  ["core/wasm/process.c cosmic_sys_relaunch descriptor-argument"] =
    "its arguments are the numbers a native child holds the artifact and the core by, which a child in a page is not handed",
  ["core/wasm/process.c cosmic_sys_ignore_sigpipe true-alone"] =
    "the native one can fail, and a page sends no such signal to ignore",
  ["core/boot.c slurp held-across-raise"] =
    "boot runs outside any protected call: a raise there ends the process, " ..
    "which releases everything",
  ["core/syscalls.c exec_arrays held-across-raise"] =
    "every argv and environment value it reads once argv is taken was checked " ..
    "to be a string before the calloc, so lua_tolstring converts nothing and " ..
    "cannot raise",
  ["core/spawn.c cosmic_sys_spawn held-across-raise"] =
    "every value it reads once argv is taken was checked to be a string first, " ..
    "so lua_tolstring converts nothing and cannot raise",
  ["core/syscalls.c cosmic_sys_openpty held-across-raise"] =
    "the answer table and interned keys are made before either descriptor: " ..
    "the remaining integer pushes and rawsets into its two reserved slots allocate nothing",
  ["core/syscalls.c cosmic_sys_pipe held-across-raise"] =
    "the answer table and its interned keys are made before the pipe: " ..
    "the integer pushes and rawsets into its two reserved slots allocate nothing",
  ["core/syscalls_fs.c cosmic_sys_open_temporary held-across-raise"] =
    "its answer, and the answer's \"fd\" key, exist before the file is opened, " ..
    "so setting the descriptor into it allocates nothing",
  ["core/syscalls.h cosmic_sys_sandbox_platform true-alone"] =
    "its other branch, compiled off Linux, answers false with ENOSYS, which " ..
    "the check's Linux compile does not see",
  ["core/promises.c cosmic_promises_apply constant-return"] =
    "its Linux branch answers an errno or 0; the macOS compile, where no " ..
    "seccomp filter exists, answers ENOSYS on every path, which is the " ..
    "function's contract there",
  ["core/promises.c cosmic_no_x_apply constant-return"] =
    "as cosmic_promises_apply: an errno or 0 on Linux, ENOSYS on every path " ..
    "of the macOS compile, which has no seccomp filter",
  ["core/shortest.h cosmic_read_double single-file"] =
    "Lua's own lobject.c calls it (patch/lua/80-float-read-fast.txt), which this check does not read",
  ["core/startup_hook.c cosmic_startup_test_pause constant-return"] =
    "a link-time seam: the product hook always lets startup go on, and " ..
    "test/portable/startup_hook.c, linked in its place, answers whether it may",
}

--- The calls that take a resource, and the argument that receives it
--- when it is not the call's value: `sqlite3_prepare_v2(db, sql, n,
--- &statement, tail)` hands its statement back through its fourth, and
--- `pipe(ends)` its two descriptors through its first, an array held as
--- one: the first `close` of either end releases it. `fcntl` is one only
--- for its duplicating commands ([`fcntl_duplicates`]).
local acquires: {string: integer} = {
  malloc = 0, calloc = 0, realloc = 0, strdup = 0, strndup = 0,
  fopen = 0, fdopen = 0, opendir = 0, fdopendir = 0,
  open = 0, openat = 0, mkstemp = 0, mkostemp = 0, dup = 0, socket = 0,
  pipe = 1, pipe2 = 1,
  sqlite3_prepare = 4, sqlite3_prepare_v2 = 4, sqlite3_prepare_v3 = 5,
  sqlite3_open = 2, sqlite3_open_v2 = 2,
}

--- `fcntl`'s commands that hand back a new descriptor, by their values
--- (the dump holds a macro's value, not its name): F_DUPFD, and
--- F_DUPFD_CLOEXEC, which sys.dup calls, as Linux (1030) and macOS (67)
--- number it; neither system has the other's as a command.
local fcntl_duplicates: {integer: boolean} = { [0] = true, [1030] = true, [67] = true }

--- The calls that take nothing when they fail, telling it by an answer
--- other than 0: SQLite leaves a statement it could not prepare NULL, and
--- a pipe that fails opens no end. A connection SQLite could not open is
--- not, and must still be closed.
local absent_on_failure: {string: boolean} = {
  sqlite3_prepare = true, sqlite3_prepare_v2 = true, sqlite3_prepare_v3 = true,
  pipe = true, pipe2 = true,
}

--- The calls that release a resource passed to them.
local releases: {string: boolean} = {
  free = true, realloc = true, fclose = true, closedir = true, close = true,
  sqlite3_finalize = true, sqlite3_close = true, sqlite3_close_v2 = true,
}

--- The calls that take a `lua_State *` and still cannot raise: they
--- neither allocate nor run a metamethod or a finalizer. Every other
--- call handed the state is taken to raise, the tree's own included.
local quiet: {string: boolean} = {
  lua_absindex = true, lua_gettop = true, lua_settop = true, lua_rotate = true,
  lua_copy = true, lua_checkstack = true, lua_xmove = true,
  lua_type = true, lua_typename = true, lua_isnumber = true, lua_isstring = true,
  lua_iscfunction = true, lua_isinteger = true, lua_isuserdata = true,
  lua_rawlen = true, lua_rawequal = true, lua_toboolean = true,
  lua_tointegerx = true, lua_tonumberx = true, lua_touserdata = true,
  lua_tothread = true, lua_topointer = true, lua_tocfunction = true,
  lua_pushnil = true, lua_pushboolean = true, lua_pushinteger = true,
  lua_pushnumber = true, lua_pushlightuserdata = true, lua_pushvalue = true,
  lua_rawget = true, lua_rawgeti = true, lua_rawgetp = true, lua_next = true,
  lua_status = true, lua_getallocf = true, lua_setallocf = true,
  -- Pushes a light userdata, which allocates nothing.
  luaL_buffinit = true,
  -- Protected: a failure, memory included, comes back as a status.
  lua_load = true, luaL_loadbufferx = true, luaL_loadstring = true,
  luaL_loadfilex = true, lua_pcallk = true,
}

--- The calls that never return to their caller.
local ending: {string: boolean} = {
  luaL_error = true, lua_error = true, luaL_argerror = true,
  luaL_typeerror = true, abort = true, exit = true, _exit = true,
}

--- The calls past `lua_push*`, `lua_new*`, `lua_get*` and `lua_rawget*`
--- that leave a value on the stack.
local pushing: {string: boolean} = {
  lua_createtable = true, luaL_tolstring = true, luaL_newmetatable = true,
  luaL_getmetafield = true, luaL_getsubtable = true, luaL_gsub = true,
  luaL_traceback = true, luaL_loadbufferx = true, luaL_loadstring = true,
  luaL_requiref = true,
}

--- Whether a call leaves a value on the stack, as far as a buffer is
--- concerned.
local function pushes(name: string): boolean
  if name:match("^lua_push") or name:match("^lua_new") or name:match("^lua_rawget") then
    return true
  end
  if name:match("^lua_get") ~= nil and name ~= "lua_gettop" and name ~= "lua_getallocf" then
    return true
  end
  return pushing[name] == true
end

--- The narrow integer types a `lua_Integer` does not always fit.
local narrow: {string: boolean} = {
  ["int"] = true, ["unsigned int"] = true, ["short"] = true,
  ["unsigned short"] = true, ["char"] = true, ["signed char"] = true,
  ["unsigned char"] = true,
}

--- The name `decl` declares: the whole word right before its type's quote,
--- so `f$` and `$g` are read as written. A function may be called `used`,
--- the word clang prints before a name too, so the word is taken as it is.
--- Nil when no word comes before the quote.
local function name_of(decl: Node): string?
  return decl.text:match("^(%S+) '") or decl.text:match("%s(%S+) '")
end

--- Visits `node` and everything under it, children first: the order an
--- expression's calls are made in.
local function after(node: Node, visit: function(Node))
  for _, child in ipairs(node.children) do
    after(child, visit)
  end
  visit(node)
end

--- The arguments of a call, its callee left out.
local function arguments(call: Node): {Node}
  local out: mut {Node} = {}
  for i, child in ipairs(call.children) do
    if i >= 2 then out[#out + 1] = child end
  end
  return out
end

--- Child `position` of `node` once conversions and parentheses are seen through, or nil where `node` has no such child.
local function bare_child(node: Node, position: integer): Node?
  local child = node.children[position]
  return if child ~= nil then tree.bare(child) else nil end
end

--- What `node` refers to once conversions and an `&` are seen through:
--- a variable's address, or nil.
local function referenced(node: Node): string?
  local bare = tree.bare(node)
  if bare == nil then return nil end -- checked: compare_disjoint
  if bare.kind == "UnaryOperator" and bare.text:match("'&'") ~= nil and #bare.children == 1 then
    bare = tree.bare(bare.children[1])
  end
  local r = tree.referent(bare)
  if r ~= nil and (r.kind == "Var" or r.kind == "ParmVar") then return r.id end
  return nil
end

--- The local array an element of which `node` names (`ends[0]`), or nil:
--- closing an end of a pipe releases the pair, and nothing else an
--- element is handed releases its array.
local function subscripted(node: Node): string?
  local bare = tree.bare(node)
  if bare.kind ~= "ArraySubscriptExpr" then return nil end
  local base = bare.children[1]
  return if base ~= nil then referenced(base) else nil end
end

--- Whether a call is handed the state, directly or through a buffer,
--- which allocates through the state it was opened on.
local function takes_state(call: Node): boolean
  for _, argument in ipairs(arguments(call)) do
    local t = tree.canonical_type(argument)
    if t == "lua_State *" or t == "struct lua_State *" or t == "luaL_Buffer *" or
        t == "struct luaL_Buffer *" then
      return true
    end
  end
  return false
end

--- Whether a call is one that never returns: by name, or by the
--- `noreturn` its callee's type carries.
local function ends(call: Node): boolean
  local name = tree.callee(call)
  if name ~= nil and ending[name] == true then return true end
  local callee = bare_child(call, 1)
  return callee ~= nil and callee.text:find("noreturn", 1, true) ~= nil
end

local record Function
  name: string
  params: {Node}
  body: Node
  --- Its definition.
  decl: Node
  --- Its type as written: `int (lua_State *)`.
  type: string
  --- Whether it is `static`, and whether it is `inline`.
  static: boolean
  inline: boolean
  --- A declaration of it in a header, or nil when no header declares it.
  prototype?: Node
  --- The nodes of its body of a kind `indexed` names, children first
  --- (`after`'s order): a pass visits these, not the whole body, so a
  --- pass that reads another kind adds it to `indexed`.
  nodes: {Node}
  --- Every `return` in its body, in the same order.
  returns: {Node}
end

local record Context
  file: string
  mut within: string
  findings: mut {rules.Finding}
  --- What the tree's own functions release, by name and argument index.
  releasing: {string: {integer: boolean}}
  --- The functions of the file that return `int` and only truths.
  truthful: {string: boolean}
  --- The failure shape each function of the file returns in.
  shapes: {string: string}
end

local function report(ctx: Context, node: Node, rule: string, message: string)
  local at = tree.placed(node)
  ctx.findings[#ctx.findings + 1] = {
    file = (if at ~= nil then at.file else nil end) or ctx.file, line = (if at ~= nil then at.line else nil end) or 0, rule = rule,
    within = ctx.within, message = message,
  }
end

-- narrowed-integer -----------------------------------------------------

local function narrowed(ctx: Context, fn: Function)
  -- A variable compared against a bound before it is cast has had its
  -- range checked: `value > INT_MAX` then `(int)value`.
  local bounded: mut {string: boolean} = {}
  for _, node in ipairs(fn.nodes) do
    local kind = node.kind
    if kind == "BinaryOperator" then
      if #node.children == 2 then
        local op = tree.operator(node)
        if op == "<" or op == ">" or op == "<=" or op == ">=" then
          for _, side in ipairs(node.children) do
            local id = referenced(side)
            if id ~= nil then bounded[id] = true end
          end
        end
      end
    elseif kind == "CStyleCastExpr" and node.text:find("<IntegralCast>", 1, true) ~= nil then
      local to = tree.canonical_type(node)
      local operand = bare_child(node, 1)
      if to ~= nil and narrow[to] == true and operand ~= nil and
          (tree.type_of(operand) or ""):find("lua_Integer", 1, true) ~= nil then
        local id = referenced(operand)
        if id == nil or bounded[id] ~= true then
          report(ctx, node, "narrowed-integer", "casts a lua_Integer to " .. to ..
              " without checking its range first, which wraps one that does not fit: " ..
              "take it with cosmic_checkint or cosmic_optint (core/check.h)")
        end
      end
    end
  end
end

-- above-buffer ---------------------------------------------------------

local function is_buffer(node: Node): boolean
  local t = tree.canonical_type(node) or ""
  return t == "struct luaL_Buffer" or t == "struct luaL_Buffer *" or t == "luaL_Buffer *"
end

--- The buffer a call is handed, by address, or nil.
local function buffer_of(call: Node): string?
  for _, argument in ipairs(arguments(call)) do
    local bare = tree.bare(argument)
    local inner = bare
    if bare ~= nil and bare.kind == "UnaryOperator" and #bare.children == 1 then -- checked: compare_disjoint
      inner = tree.bare(bare.children[1])
    end
    if inner ~= nil and inner.kind == "DeclRefExpr" and is_buffer(inner) then -- checked: compare_disjoint
      local r = tree.referent(inner)
      return if r ~= nil then r.id else nil end
    end
  end
  return nil
end

local function above_buffer(ctx: Context, fn: Function)
  local open: mut {string: boolean} = {}
  -- A buffer handed in is open for as long as this function has it.
  for _, param in ipairs(fn.params) do
    local param_id = param.id
    if param_id ~= nil and is_buffer(param) then open[param_id] = true end
  end
  local above = 0
  for _, node in ipairs(fn.nodes) do
    local name = if node.kind == "CallExpr" then tree.callee(node) else nil end
    if name ~= nil then
      local buffer = buffer_of(node)
      if name == "luaL_buffinit" or name == "luaL_buffinitsize" then
        if buffer ~= nil then open[buffer] = true end
        above = 0
      elseif name == "luaL_addvalue" then
        above = math.max(above - 1, 0)
      elseif buffer ~= nil and open[buffer] == true then
        if above > 0 then
          report(ctx, node, "above-buffer", name .. " finds a value above the open buffer: " ..
              "only luaL_addvalue may, so add it with luaL_addvalue or pop it first")
          above = 0
        end
        if name == "luaL_pushresult" or name == "luaL_pushresultsize" then
          open[buffer] = nil
        end
      elseif name == "lua_settop" then
        above = 0
      elseif next(open) ~= nil and pushes(name) then
        above = above + 1
      end
    end
  end
end

-- held-across-raise ----------------------------------------------------

local record Held
  name: string
  from: string
  line: integer
end

--- A pointer into a string on the stack, and how many values sit above
--- that string -- or where it left the stack.
local record Pointer
  name: string
  line: integer
  mut above: integer
  --- The line the string was popped on, or 0 while it is on the stack.
  mut gone: integer
end

local record State
  mut held: mut {string: Held}
  --- The locals of this function, by address: only they can hold.
  locals: mut {string: boolean}
  --- What has been reported, so each resource is reported once.
  reported: mut {string: boolean}
  --- The local each status was stored in, to the resource that status
  --- says was never taken when it is a failure.
  status: mut {string: string}
  --- The locals pointing into a string on the stack, by address.
  mut strings: mut {string: Pointer}
end

local function copy(state: State): State
  local held: mut {string: Held} = {}
  for id, h in pairs(state.held) do
    held[id] = h
  end
  local strings: mut {string: Pointer} = {}
  for id, s in pairs(state.strings) do
    strings[id] = { name = s.name, line = s.line, above = s.above, gone = s.gone }
  end
  return { held = held, locals = state.locals, reported = state.reported,
    status = state.status, strings = strings }
end

--- A local variable of the function read: its id, and its name where the
--- tree names it.
local record Local
  id: string
  name: string
end

--- The local a call's value is given to: the variable it initializes,
--- or the one it is assigned to; nil where it is given to none.
local function receiver(state: State, call: Node): Local?
  local child = call
  local at = call.parent
  while at ~= nil and (at.kind == "ImplicitCastExpr" or at.kind == "CStyleCastExpr" or
      at.kind == "ParenExpr") do
    child = at
    at = at.parent
  end
  if at == nil then return nil end
  local at_id = at.id
  if at.kind == "VarDecl" and at_id ~= nil and state.locals[at_id] == true then
    return { id = at_id, name = assert(name_of(at), "a variable declaration names its variable") }
  end
  if at.kind == "BinaryOperator" and tree.operator(at) == "=" and at.children[2] == child then
    local target = bare_child(at, 1)
    local r = if target ~= nil then tree.referent(target) else nil end
    if r ~= nil and r.kind == "Var" and state.locals[r.id] == true then
      return { id = r.id, name = r.name }
    end
  end
  return nil
end

--- The local a call hands a resource back through, as its `slot`th
--- argument (`&statement`), or nil where it hands it through none.
local function given(call: Node, slot: integer, state: State): Local?
  local argument = call.children[slot + 1]
  if argument == nil then return nil end
  local id = referenced(argument)
  if id == nil or state.locals[id] ~= true then return nil end
  local bare = tree.bare(argument)
  if bare.kind == "UnaryOperator" and #bare.children == 1 then
    bare = tree.bare(bare.children[1])
  end
  local r = tree.referent(bare)
  -- A reference that `referenced` read has a referent.
  return { id = id, name = assert(r, "a referenced local has a referent").name }
end

--- The value of an integer constant expression, or nil: `-1`, `-(1)-1`.
local function constant(node: Node): integer?
  local bare = tree.bare(node)
  if bare == nil then return nil end -- checked: compare_disjoint
  if bare.kind == "IntegerLiteral" then
    return math.tointeger(tonumber(bare.text:match("(%d+)$")))
  end
  local only, second = bare.children[1], bare.children[2]
  if bare.kind == "UnaryOperator" and bare.text:match("'%-'") ~= nil and #bare.children == 1 and only ~= nil then
    local v = constant(only)
    return if v ~= nil then -v else nil end
  end
  if bare.kind == "BinaryOperator" and #bare.children == 2 and only ~= nil and second ~= nil then
    local op = bare.text:match("'([^']*)'$")
    local a, b = constant(only), constant(second)
    if a == nil or b == nil then return nil end
    if op == "+" then return a + b end
    if op == "-" then return a - b end
  end
  return nil
end

--- The constant argument `position` of a call's `args` is, or nil where it is not one or the call has no such argument.
local function constant_at(args: {Node}, position: integer): integer?
  local argument = args[position]
  return if argument ~= nil then constant(argument) else nil end
end

--- The calls that pop the value on top and push nothing, by how many.
local popping: {string: integer} = {
  lua_setfield = 1, lua_seti = 1, lua_rawseti = 1, lua_rawsetp = 1,
  lua_setglobal = 1, lua_setmetatable = 1, lua_setiuservalue = 1, luaL_ref = 1,
  lua_settable = 2, lua_rawset = 2,
}

--- What a call does to the stack above what is already there: how many
--- values it leaves (negative for what it takes), or nil when that cannot
--- be told from the call, and whether it may take everything (a
--- `lua_settop` to a height no constant says).
local function stack_effect(name: string, call: Node): integer?, boolean
  local args = arguments(call)
  local popped = popping[name]
  if name == "lua_settop" then
    local n = constant_at(args, 2)
    if n ~= nil and n < 0 then return n + 1, false end
    return nil, true
  elseif name == "lua_callk" or name == "lua_pcallk" then
    local nargs, nresults = constant_at(args, 2), constant_at(args, 3)
    if nargs == nil or nresults == nil or nresults < 0 then return nil, false end
    return nresults - nargs - 1, false
  elseif name == "lua_concat" then
    local n = constant_at(args, 2)
    if n == nil then return nil, false end
    return 1 - n, false
  elseif name == "lua_next" then
    return nil, false
  elseif popped ~= nil then
    return -popped, false
  elseif pushes(name) then
    return 1, false
  end
  return 0, false
end

--- The calls that hand back a pointer into a string on the stack, and
--- whether they push that string themselves.
local string_pointers: {string: boolean} = {
  lua_tolstring = false, luaL_checklstring = false, luaL_optlstring = false,
  luaL_tolstring = true,
}

--- What one call does to the pointers into strings on the stack: moves
--- them up or down, marks the ones whose string it takes, and takes a
--- new one.
local function track_strings(state: State, call: Node, name: string)
  local pushed = string_pointers[name]
  -- Nothing followed and nothing taken: most calls.
  if pushed == nil and next(state.strings) == nil then return end
  local placed = tree.placed(call)
  local line = (if placed ~= nil then placed.line else nil end) or 0
  local delta, clears = stack_effect(name, call)
  for id, p in pairs(state.strings) do
    if p.gone == 0 then
      if clears then
        p.gone = line
      elseif delta == nil then
        -- What the call does to the stack cannot be told: the pointer
        -- is no longer followed, rather than reported on a guess.
        state.strings[id] = nil
      else
        p.above = p.above + delta
        if p.above < 0 then p.gone = line end
      end
    end
  end
  if pushed == nil then return end
  local received = receiver(state, call)
  if received == nil then return end
  local id = received.id
  local var = received.name
  if pushed then
    state.strings[id] = { name = var, line = line, above = 0, gone = 0 }
    return
  end
  local index = arguments(call)[2]
  local at = index and constant(index)
  if at ~= nil and at < 0 then
    state.strings[id] = { name = var, line = line, above = -at - 1, gone = 0 }
  else
    -- An argument's slot, or one counted from the bottom, stays.
    state.strings[id] = nil
  end
end

--- Reads what one expression does to `state`: what it takes, releases,
--- hands on, and whether it calls something that can raise while a
--- resource is held.
local function expression(ctx: Context, node: Node, state: State)
  after(node, function(n: Node)
    if n.kind == "CallExpr" then
      local name = tree.callee(n)
      -- Released first: `realloc(buffer, n)` gives up the old buffer
      -- before it takes the new one.
      local released_at = if name ~= nil then ctx.releasing[name] else nil end
      local always_released = name ~= nil and releases[name] == true
      if always_released or released_at ~= nil then
        for i, argument in ipairs(arguments(n)) do
          local id = referenced(argument)
          local array = if id == nil then subscripted(argument) else nil end
          local pair = if array ~= nil then state.held[array] else nil end
          if pair ~= nil and (pair.from == "pipe" or pair.from == "pipe2") then id = array end
          if id ~= nil and (always_released or (released_at ~= nil and released_at[i] == true)) then
            state.held[id] = nil
          end
        end
      end
      if name ~= nil then track_strings(state, n, name) end
      if takes_state(n) and not (name ~= nil and quiet[name] == true) then
        for id, h in pairs(state.held) do
          if state.reported[id] ~= true then
            state.reported[id] = true
            report(ctx, n, "held-across-raise", "holds " .. h.name .. " (from " .. h.from ..
                " on line " .. tostring(h.line) .. ") across " .. (name or "a call") ..
                ", which can raise and would leak it: hold it in a guard (core/guard.h), " ..
                "or acquire it after everything that allocates")
          end
        end
      end
      local slot: integer? = nil
      if name ~= nil then slot = acquires[name] end
      if name == "fcntl" then
        local command = constant_at(arguments(n), 2)
        if command ~= nil and fcntl_duplicates[command] == true then slot = 0 end
      end
      if name ~= nil and slot ~= nil then
        local held: Local?
        if slot == 0 then
          held = receiver(state, n)
        else
          held = given(n, slot, state)
          local status = receiver(state, n)
          if held ~= nil and status ~= nil and absent_on_failure[name] == true then
            state.status[status.id] = held.id
          end
        end
        if held ~= nil then
          local at = tree.placed(n)
          state.held[held.id] = { name = held.name, from = name,
            line = (if at ~= nil then at.line else nil end) or 0 }
        end
      end
    elseif n.kind == "DeclRefExpr" then
      local r = tree.referent(n)
      local id = if r ~= nil then r.id else nil end
      local p = if id ~= nil then state.strings[id] else nil end
      local parent = n.parent
      local assigned = parent ~= nil and parent.kind == "BinaryOperator" and
        tree.operator(parent) == "=" and parent.children[1] == n
      if id ~= nil and p ~= nil and p.gone ~= 0 and not assigned and state.reported["s" .. id] ~= true then
        state.reported["s" .. id] = true
        report(ctx, n, "string-after-pop", "reads " .. p.name .. " (from line " .. tostring(p.line) ..
            "), which points into a string that left the stack on line " .. tostring(p.gone) ..
            ": copy it first, or keep the string on the stack while it is read")
      end
    elseif n.kind == "BinaryOperator" and tree.operator(n) == "=" then
      -- A pointer given another value points into nothing on the stack.
      local target = bare_child(n, 1)
      local rhs = bare_child(n, 2)
      local assigned = n.children[2]
      if target ~= nil and rhs ~= nil and assigned ~= nil then
        local lhs = tree.referent(target)
        if lhs ~= nil and lhs.kind == "Var" and state.strings[lhs.id] ~= nil and not (
            rhs.kind == "CallExpr" and string_pointers[tree.callee(rhs) or ""] ~= nil) then
          state.strings[lhs.id] = nil
        end
        -- A held resource stored anywhere but in a local has been handed
        -- on: to a record, a guard, an array that owns it.
        local id = referenced(assigned)
        local t = tree.referent(target)
        if id ~= nil and state.held[id] ~= nil and
            not (t ~= nil and t.kind == "Var" and state.locals[t.id] == true) then
          state.held[id] = nil
        end
      end
    end
  end)
end

--- What a condition says is absent: the local on its true side and the
--- one on its false side; a side it says nothing of is nil.
local record Absent
  yes?: string
  no?: string
end

--- The locals a condition says are absent on each side.
local function tested(cond: Node, state: State): Absent
  local bare = tree.bare(cond)
  if bare == nil then return {} end -- checked: compare_disjoint
  local operand = bare.children[1]
  if bare.kind == "UnaryOperator" and bare.text:match("'!'") ~= nil and operand ~= nil then
    return { yes = referenced(operand) }
  end
  local left, right = bare.children[1], bare.children[2]
  if bare.kind ~= "BinaryOperator" or #bare.children ~= 2 or left == nil or right == nil then
    if bare.kind == "DeclRefExpr" then return { no = referenced(bare) } end
    return {}
  end
  local op = bare.text:match("'([^']*)'$")
  -- A failed status says what the call that returned it never took.
  if op == "!=" or op == "==" then
    for i, side in ipairs({ left, right }) do
      local b = tree.bare(side)
      local other = if i == 1 then right else left end
      local absent: string? = nil
      if b.kind == "CallExpr" then
        local name = tree.callee(b)
        local slot = if name ~= nil then acquires[name] else nil end
        if name ~= nil and absent_on_failure[name] == true and slot ~= nil then
          local handed = given(b, slot, state)
          absent = if handed ~= nil then handed.id else nil end
        end
      else
        local id = referenced(b)
        if id ~= nil then absent = state.status[id] end
      end
      -- Only against 0, SQLITE_OK's value and a pipe's success: `pipe(ends)
      -- == -1` is a failure where it holds, which this does not read.
      if absent ~= nil and constant(other) == 0 then
        if op == "!=" then return { yes = absent } end
        return { no = absent }
      end
    end
  end
  local function nothing(n: Node): boolean
    local b = tree.bare(n)
    if b == nil then return false end -- checked: compare_disjoint
    if b.kind == "CStyleCastExpr" and b.text:find("<NullToPointer>", 1, true) ~= nil then
      return true
    end
    if b.kind == "CStyleCastExpr" and #b.children == 1 then b = tree.bare(b.children[1]) end
    return b ~= nil and b.kind == "IntegerLiteral" and b.text:match(" 0$") ~= nil -- checked: compare_disjoint
  end
  local id: string? = nil
  if nothing(right) then
    id = referenced(left)
  elseif nothing(left) then
    id = referenced(right)
  end
  if id == nil then return {} end
  if op == "==" or op == "<" then return { yes = id } end
  if op == "!=" or op == ">=" then return { no = id } end
  return {}
end

local function merge(into: State, from: {State})
  local held: mut {string: Held} = {}
  local strings: mut {string: Pointer} = {}
  for _, s in ipairs(from) do
    for id, h in pairs(s.held) do
      held[id] = h
    end
    for id, p in pairs(s.strings) do
      local seen = strings[id]
      if seen == nil then
        strings[id] = { name = p.name, line = p.line, above = p.above, gone = p.gone }
      else
        -- Gone on either side is gone; otherwise the nearer the top.
        seen.gone = math.max(seen.gone, p.gone)
        seen.above = math.min(seen.above, p.above)
      end
    end
  end
  into.held = held
  into.strings = strings
end

local function statement(ctx: Context, node: Node, state: State): boolean
  local kind = node.kind
  if kind == "CompoundStmt" then
    for _, child in ipairs(node.children) do
      if statement(ctx, child, state) then return true end
    end
    return false
  elseif kind == "IfStmt" then
    local cond = node.children[1]
    local yes = node.children[2]
    local no: Node? = node.children[3]
    if cond == nil or yes == nil then return false end
    expression(ctx, cond, state)
    local absent = tested(cond, state)
    local a = copy(state)
    local absent_yes = absent.yes
    if absent_yes ~= nil then a.held[absent_yes] = nil end
    local ended_a = statement(ctx, yes, a)
    local b = copy(state)
    local absent_no = absent.no
    if absent_no ~= nil then b.held[absent_no] = nil end
    local ended_b = no ~= nil and statement(ctx, no, b)
    local open: mut {State} = {}
    if not ended_a then open[#open + 1] = a end
    if not ended_b then open[#open + 1] = b end
    merge(state, open)
    return ended_a and ended_b
  elseif kind == "ForStmt" or kind == "WhileStmt" or kind == "DoStmt" or kind == "SwitchStmt" then
    local body = copy(state)
    for _, child in ipairs(node.children) do
      statement(ctx, child, body)
    end
    merge(state, { state, body })
    return false
  elseif kind == "ReturnStmt" then
    for _, child in ipairs(node.children) do
      expression(ctx, child, state)
      after(child, function(n: Node)
        local id = if n.kind == "DeclRefExpr" then referenced(n) else nil end
        if id ~= nil then state.held[id] = nil end
      end)
    end
    return true
  elseif kind == "GotoStmt" then
    return true
  elseif kind == "DeclStmt" then
    for _, decl in ipairs(node.children) do
      local decl_id = decl.id
      if decl.kind == "VarDecl" and decl_id ~= nil and not decl.text:find(" static", 1, true) then
        state.locals[decl_id] = true
      end
      expression(ctx, decl, state)
    end
    return false
  elseif kind == "LabelStmt" or kind == "CaseStmt" or kind == "DefaultStmt" then
    for _, child in ipairs(node.children) do
      if statement(ctx, child, state) then return true end
    end
    return false
  elseif kind == "<<<NULL>>>" or kind == "NullStmt" or kind == "BreakStmt" or
      kind == "ContinueStmt" then
    return false
  end
  expression(ctx, node, state)
  local bare = tree.bare(node)
  return bare ~= nil and bare.kind == "CallExpr" and ends(bare) -- checked: compare_disjoint
end

-- over a whole file ----------------------------------------------------

--- Whether a function declaration says `static`, or `inline`: the words
--- after its type.
local function storage(decl: Node): boolean, boolean
  local words = decl.text:match("'([^']*)$") or ""
  return words:find("static", 1, true) ~= nil, words:find("inline", 1, true) ~= nil
end

--- The kinds of node the passes over a function read; every other kind
--- is only a place to descend through.
local indexed: {string: boolean} = {
  CallExpr = true, ReturnStmt = true, VarDecl = true, BinaryOperator = true,
  CStyleCastExpr = true, UnaryOperator = true, CompoundAssignOperator = true,
}

--- Appends to `nodes` the indexed nodes at and under `node`, children
--- first, and to `returns` the `return`s among them.
local function collect(node: Node, nodes: mut {Node}, returns: mut {Node})
  for _, child in ipairs(node.children) do
    collect(child, nodes, returns)
  end
  local kind = node.kind
  if indexed[kind] == true then
    nodes[#nodes + 1] = node
    if kind == "ReturnStmt" then returns[#returns + 1] = node end
  end
end

--- The functions of each translation unit read, by its declarations,
--- while they are held: `check` and `unit` read each one's functions,
--- and the second reuses what the first indexed.
local read: mut {{Node}: {Function}} = setmetatable({}, { __mode = "k" }) -- declared: key_type

local function functions(decls: {Node}): {Function}
  local known = read[decls]
  if known ~= nil then return known end
  -- The first header declaration of each function, by name. A `_wuffs.h` is no header in this: it is the C that the
  -- Wuffs compiler made for the one file that includes it ([`internal.build.wuffs_parsers`]).
  local prototypes: mut {string: Node} = {}
  for _, decl in ipairs(decls) do
    local file = decl.file or ""
    if decl.kind == "FunctionDecl" and String.ends_with(file, ".h") and not String.ends_with(file, "_wuffs.h") then
      local name = name_of(decl)
      if name ~= nil and prototypes[name] == nil then prototypes[name] = decl end
    end
  end
  local out: mut {Function} = {}
  for _, decl in ipairs(decls) do
    if decl.kind == "FunctionDecl" then
      local params: mut {Node} = {}
      local body: Node?
      for _, child in ipairs(decl.children) do
        if child.kind == "ParmVarDecl" then params[#params + 1] = child end
        if child.kind == "CompoundStmt" then body = child end
      end
      -- A body whose name is not read is refused by [`rules.unreadable`],
      -- never skipped; its rules still run under a placeholder.
      local name = name_of(decl) or "<unnamed>"
      if body ~= nil then
        local static, inline = storage(decl)
        local prototype: Node? = prototypes[name]
        if prototype == decl then prototype = nil end
        local nodes: mut {Node} = {}
        local returns: mut {Node} = {}
        collect(body, nodes, returns)
        out[#out + 1] = {
          nodes = nodes, returns = returns,
          name = name, params = params, body = body, decl = decl,
          type = tree.canonical_type(decl) or "", static = static, inline = inline,
          prototype = prototype,
        }
      end
    end
  end
  read[decls] = out
  return out
end

--- Which of its parameters each function releases, directly.
local function releasing(fns: {Function}): {string: {integer: boolean}}
  local out: mut {string: mut {integer: boolean}} = {}
  for _, fn in ipairs(fns) do
    local positions: mut {string: integer} = {}
    for i, param in ipairs(fn.params) do
      local param_id = param.id
      if param_id ~= nil then positions[param_id] = i end
    end
    for _, n in ipairs(fn.nodes) do
      local name = if n.kind == "CallExpr" then tree.callee(n) else nil end
      if name ~= nil and releases[name] == true then
        for _, argument in ipairs(arguments(n)) do
          local i = positions[referenced(argument) or ""]
          if i ~= nil then
            local own = out[fn.name] or {}
            out[fn.name] = own
            own[i] = true
          end
        end
      end
    end
  end
  return out
end

-- constant-return, pass-fail-int, true-alone ---------------------------

--- Whether a function is a `lua_CFunction`: its `int` is how many values
--- it leaves on the stack, not a status.
local function lua_facing(fn: Function): boolean
  return fn.type == "int (lua_State *)" or fn.type == "int (struct lua_State *)"
end

--- Whether a function is handed the state first: its `int` may be a
--- count of values it left, as a lua_CFunction's is.
local function state_first(fn: Function): boolean
  return fn.type:match("^int %(lua_State %*") ~= nil or
    fn.type:match("^int %(struct lua_State %*") ~= nil
end

--- The operators whose value is a truth.
local truths: {string: boolean} = {
  ["=="] = true, ["!="] = true, ["<"] = true, [">"] = true, ["<="] = true,
  [">="] = true, ["&&"] = true, ["||"] = true,
}

--- What an expression may be read as a truth through: the functions of
--- the file that return only truths, and the locals of the function
--- that are only ever given one, by address.
local record Truths
  functions: mut {string: boolean}
  locals: {string: boolean}
end

--- Whether an expression is a truth: the literal 0 or 1, a comparison,
--- a logical operator, a value of type bool, a call of a function that
--- returns only truths, or a local only ever given one.
local function truth(node: Node, known: Truths): boolean
  local bare = tree.bare(node)
  if bare == nil then return false end -- checked: compare_disjoint
  local v = constant(bare)
  if v ~= nil then return v == 0 or v == 1 end
  if bare.kind == "BinaryOperator" and truths[bare.text:match("'([^']*)'$") or ""] == true then
    return true
  end
  if bare.kind == "UnaryOperator" and bare.text:find("'!'", 1, true) ~= nil then
    return true
  end
  if bare.kind == "CallExpr" and known.functions[tree.callee(bare) or ""] == true then
    return true
  end
  local r = tree.referent(bare)
  if r ~= nil and r.kind == "Var" and known.locals[r.id] == true then return true end
  local t = tree.canonical_type(bare)
  return t == "_Bool" or t == "bool"
end

--- The locals of `body` given only truths: at their declaration, and at
--- every assignment.
local function truth_locals(fn: Function, known: Truths): {string: boolean}
  local offered: mut {string: boolean} = {}
  local refused: mut {string: boolean} = {}
  for _, n in ipairs(fn.nodes) do
    if n.kind == "VarDecl" then
      local init = n.children[#n.children]
      local own_id = n.id
      if own_id ~= nil then
        if init ~= nil and init.kind ~= "ParmVarDecl" and truth(init, known) then
          offered[own_id] = true
        else
          refused[own_id] = true
        end
      end
    elseif n.kind == "BinaryOperator" and tree.operator(n) == "=" then
      local target = bare_child(n, 1)
      local value = n.children[2]
      local r = if target ~= nil then tree.referent(target) else nil end
      if r ~= nil and r.kind == "Var" and value ~= nil and not truth(value, known) then
        refused[r.id] = true
      end
    elseif n.kind == "CompoundAssignOperator" or (n.kind == "UnaryOperator" and
        (n.text:find("'++'", 1, true) or n.text:find("'--'", 1, true) or
            n.text:find("'&'", 1, true)) ~= nil) then
      -- Changed in place, or handed out by address to be written
      -- anything at all: `fetch(&status)`.
      local target = bare_child(n, 1)
      local r = if target ~= nil then tree.referent(target) else nil end
      if r ~= nil and r.kind == "Var" then refused[r.id] = true end
    end
  end
  local out: mut {string: boolean} = {}
  for id in pairs(offered) do
    if refused[id] ~= true then out[id] = true end
  end
  return out
end

--- Whether every `return` of `fn` returns a truth, of which there is at
--- least one.
local function returns_truths(fn: Function, known: Truths): boolean
  local returns = fn.returns
  if #returns == 0 then return false end
  local mine: Truths = { functions = known.functions, locals = truth_locals(fn, known) }
  for _, r in ipairs(returns) do
    if #r.children ~= 1 or not truth(r.children[1], mine) then return false end
  end
  return true
end

--- The functions of a file that return `int` and only truths, found
--- until no more are: a helper that returns 0 on every failure makes the
--- function returning it one too.
local function truthful(fns: {Function}): {string: boolean}
  local known: Truths = { functions = {}, locals = {} }
  local changed = true
  while changed do
    changed = false
    for _, fn in ipairs(fns) do
      if known.functions[fn.name] ~= true and fn.type:match("^int %(") ~= nil and not lua_facing(fn) and
          returns_truths(fn, known) then
        known.functions[fn.name] = true
        changed = true
      end
    end
  end
  return known.functions
end

--- Reports a function of external linkage whose every `return` is one
--- constant ("constant-return"), and one declared in a header to return
--- `int` that returns only truths ("pass-fail-int").
local function returned_constant(ctx: Context, fn: Function)
  if fn.static or fn.name == "main" or state_first(fn) then return end
  -- What this file defines stands in for functions with a real answer elsewhere, and says one thing on every path.
  if ctx.file == "core/wasm/system.c" then return end
  local returns = fn.returns
  if #returns == 0 then return end
  local same: integer? = nil
  local all_same = true
  for _, r in ipairs(returns) do
    local v = if #r.children == 1 then constant(r.children[1]) else nil end
    if v == nil or (same ~= nil and v ~= same) then all_same = false end
    same = same or v
  end
  if all_same and same ~= nil then
    report(ctx, fn.decl, "constant-return", fn.name .. " returns " .. tostring(same) ..
        " on every path, which tells its caller nothing: return void")
  elseif fn.prototype ~= nil and fn.type:match("^int %(") ~= nil and ctx.truthful[fn.name] == true then
    report(ctx, fn.decl, "pass-fail-int", fn.name .. " returns only 0, 1 or a truth, " ..
        "a pass or a fail: return bool (<stdbool.h>), true for success, rather than int")
  end
end

--- Whether a `return` leaves `true` alone on the stack: `return
--- cosmic_ok(L)`, or `return 1` just after `lua_pushboolean(L, 1)`.
local function returns_true_alone(r: Node): boolean
  local value = if #r.children == 1 then tree.bare(r.children[1]) else nil end
  if value == nil then return false end
  if value.kind == "CallExpr" and tree.callee(value) == "cosmic_ok" then return true end
  if constant(value) ~= 1 then return false end
  local block = r.parent
  if block == nil or block.kind ~= "CompoundStmt" then return false end
  local before: Node? = nil
  for i, child in ipairs(block.children) do
    if child == r then
      before = block.children[i - 1]
      break
    end
  end
  local call = before and tree.bare(before)
  if call == nil or call.kind ~= "CallExpr" or tree.callee(call) ~= "lua_pushboolean" then
    return false
  end
  local flag = arguments(call)[2]
  local v = flag and constant(flag)
  return v ~= nil and v ~= 0
end

--- A `lua_CFunction` that, whenever it returns, returns `true` and
--- nothing else tells its caller nothing: it returns no values.
local function true_alone(ctx: Context, fn: Function)
  -- A header's inline helper is a piece of a binding's return, such as
  -- cosmic_ok (core/fail.h), not a binding.
  if not lua_facing(fn) or fn.inline then return end
  local any = false
  for _, r in ipairs(fn.returns) do
    local value = if #r.children == 1 then tree.bare(r.children[1]) else nil end
    if value ~= nil and value.kind == "CallExpr" and ends(value) then
      -- A raise is no return.
    elseif returns_true_alone(r) then
      any = true
    else
      return
    end
  end
  if any then
    report(ctx, fn.decl, "true-alone", fn.name .. " returns true and nothing else " ..
        "on every path, which tells its caller nothing: return no values")
  end
end

-- returned-shape -------------------------------------------------------

--- The failure shape each function of a file returns in: "fail" for one
--- whose every shaped `return` is `cosmic_fail` (nil, error, errno) or a
--- helper of that shape, "effect" for `cosmic_fail_effect`, "ok" for
--- `cosmic_ok`; a function with no shaped return, or more than one
--- shape, has none. Found until no more are, so a wrapper of a wrapper
--- is seen through.
local function failure_shapes(fns: {Function}): {string: string}
  local shapes: mut {string: string} = {
    cosmic_fail = "fail", cosmic_fail_effect = "effect", cosmic_ok = "ok",
  }
  local changed = true
  while changed do
    changed = false
    for _, fn in ipairs(fns) do
      if shapes[fn.name] == nil and not fn.name:match("^cosmic_sys_") then
        local shape: string? = nil
        local mixed = false
        for _, r in ipairs(fn.returns) do
          local value = if #r.children == 1 then tree.bare(r.children[1]) else nil end
          local helper = if value ~= nil and value.kind == "CallExpr" then tree.callee(value) else nil end
          local this = if helper ~= nil then shapes[helper] else nil end
          if this ~= nil then
            if shape ~= nil and shape ~= this then mixed = true end
            shape = shape or this
          end
        end
        if shape ~= nil and not mixed then
          shapes[fn.name] = shape
          changed = true
        end
      end
    end
  end
  return shapes
end

--- Every `return` of a count in a binding of the syscall table, against
--- what the binding is declared to return. A count is what a binding
--- returns only when it returns a literal: `return cosmic_fail(...)` is
--- the shape fail.h makes.
local function returned_shape(ctx: Context, fn: Function, declared: {string: rules.Declared})
  local call = fn.name:match("^cosmic_sys_(.+)$")
  local d = if call ~= nil then declared[call] else nil end
  if call == nil or d == nil then return end
  for _, n in ipairs(fn.returns) do
    local only = n.children[1]
    if #n.children == 1 and only ~= nil then
      local value = tree.bare(only)
      local helper = if value ~= nil and value.kind == "CallExpr" then tree.callee(value) else nil end -- checked: compare_disjoint
      local shape = if helper ~= nil then ctx.shapes[helper] else nil end
      local through = if helper ~= nil and ctx.shapes[helper] ~= nil and not helper:match("^cosmic_") then
        " (through " .. helper .. ")" else "" end
      if d.fallible and d.effect and shape == "fail" then
        report(ctx, n, "failure-shape", "cosmic.sys." .. call .. " is declared an effect " ..
            "(boolean), whose failure is false, a message and an errno: return " ..
            "cosmic_fail_effect, not cosmic_fail" .. through .. " (core/fail.h)")
      elseif d.fallible and not d.effect and (shape == "effect" or shape == "ok") then
        report(ctx, n, "failure-shape", "cosmic.sys." .. call .. " is declared to return " ..
            "a value, whose failure is nil, a message and an errno, and never a bare true: " ..
            "return the value, or cosmic_fail" .. through .. " (core/fail.h)")
      end
      local count = constant(only)
      if count ~= nil then
        if count > d.count then
          report(ctx, n, "returned-shape", "returns " .. plural.count(count, "value") ..
              " where binding " .. call .. " is declared to return " .. tostring(d.count) ..
              " (core/syscalls.h or core/process.h)")
        elseif d.fallible and count == 2 then
          report(ctx, n, "returned-shape", "returns 2 values where a failure of binding " ..
              call .. " is nil or false, a message and an errno: return cosmic_fail or " ..
              "cosmic_fail_effect (core/fail.h)")
        end
      end
    end
  end
end

-- descriptor-argument ---------------------------------------------------

--- The calls that take a descriptor argument, refusing the artifact's.
local descriptor_checks: {string: boolean} = {
  cosmic_checkfd = true, cosmic_argfd = true,
}

--- The calls that take an integer argument as it is. One read out of a
--- table (`lua_tointeger`) is not an argument's position, and is left
--- to the binding's own check below.
local integer_takers: {string: boolean} = {
  cosmic_checkint = true, cosmic_optint = true, luaL_checkinteger = true,
  luaL_optinteger = true,
}

--- Into `out`, the argument positions `fn` takes through a descriptor
--- check, where `bound` says which of its parameters hold which constant
--- position: directly, or through a function of the file it hands the
--- state and a position to (`byname`), followed once per binding.
local function checked_positions(fn: Function, bound: {integer: integer},
                                 byname: {string: Function}, out: mut {integer: boolean},
                                 seen: mut {string: boolean})
  local index: mut {string: integer} = {}
  for i, param in ipairs(fn.params) do
    local param_id = param.id
    if param_id ~= nil then index[param_id] = i end
  end
  local function value(node: Node): integer?
    local c = constant(node)
    if c ~= nil then return c end
    local id = referenced(node)
    local at = if id ~= nil then index[id] else nil end
    return if at ~= nil then bound[at] else nil end
  end
  for _, n in ipairs(fn.nodes) do
    local name = if n.kind == "CallExpr" then tree.callee(n) else nil end
    if name ~= nil then
      local args = arguments(n)
      if descriptor_checks[name] == true then
        local second = args[2]
        local at = if second ~= nil then value(second) else nil end
        if at ~= nil then out[at] = true end
      else
        local callee = byname[name]
        if callee ~= nil and takes_state(n) then
          local passed: mut {integer: integer} = {}
          local key: mut {string} = { name }
          for i, argument in ipairs(args) do
            local v = value(argument)
            if v ~= nil then
              passed[i] = v
              key[#key + 1] = tostring(i) .. "=" .. tostring(v)
            end
          end
          local visit = table.concat(key, " ")
          if seen[visit] ~= true then
            seen[visit] = true
            checked_positions(callee, passed, byname, out, seen)
          end
        end
      end
    end
  end
end

local function descriptor_arguments(ctx: Context, fn: Function, byname: {string: Function},
                                    declared: {string: rules.Declared})
  -- Any function but the checks themselves: a descriptor taken as a
  -- bare integer, declared with it or assigned it.
  local function descriptor_name(name: string): boolean
    return name == "fd" or name == "dirfd" or name == "sock" or name:match("_fd$") ~= nil or
      name:match("^fd_") ~= nil
  end
  local function bare_taker(node: Node?): string?
    local bare = if node ~= nil then tree.bare(node) else nil end
    local taker = if bare ~= nil and bare.kind == "CallExpr" then tree.callee(bare) else nil end
    if taker ~= nil and integer_takers[taker] == true then return taker end
    return nil
  end
  local function flag(at: Node, name: string, taker: string)
    report(ctx, at, "descriptor-argument", "takes descriptor " .. name .. " through " ..
        taker .. ", which passes the artifact's retained descriptor: take it through " ..
        "cosmic_checkfd (core/check.h)")
  end
  if descriptor_checks[fn.name] ~= true then
    for _, n in ipairs(fn.nodes) do
      if n.kind == "VarDecl" then
        local name = name_of(n) or ""
        local taker = bare_taker(n.children[#n.children])
        if descriptor_name(name) and taker ~= nil then flag(n, name, taker) end
      elseif n.kind == "BinaryOperator" and #n.children == 2 and tree.operator(n) == "=" then
        local target = bare_child(n, 1)
        local r = if target ~= nil then tree.referent(target) else nil end
        local taker = bare_taker(n.children[2])
        if r ~= nil and r.name ~= nil and descriptor_name(r.name) and taker ~= nil then -- checked: compare_disjoint
          flag(n, r.name, taker)
        end
      end
    end
  end
  local call = fn.name:match("^cosmic_sys_(.+)$")
  local d = if call ~= nil then declared[call] else nil end
  if call == nil or d == nil or d.descriptors == nil or #d.descriptors == 0 then return end -- checked: compare_disjoint
  local out: mut {integer: boolean} = {}
  checked_positions(fn, {}, byname, out, {})
  for _, at in ipairs(d.descriptors) do
    if out[at] ~= true then
      report(ctx, fn.body, "descriptor-argument", "cosmic.sys." .. call .. "'s argument " ..
          tostring(at) .. " is a descriptor (core/syscalls.h or core/process.h) it takes through " ..
          "neither cosmic_checkfd nor cosmic_argfd (core/check.h), which " ..
          "refuse the artifact's retained descriptor")
    end
  end
end

-- single-file ----------------------------------------------------------

--- What the translation unit `file`, whose own declarations are `decls`,
--- defines for others and refers to.
function rules.unit(decls: {Node}, file: string,
                    declared?: {string: rules.Declared}): rules.Unit
  local u: rules.Unit = { file = file, defines = {}, refers = {} }
  for _, fn in ipairs(functions(decls)) do
    -- A binding's declaration in core/syscalls.h or core/process.h
    -- carries the annotation the Teal declaration is made from, whoever
    -- refers to it.
    local call = fn.name:match("^cosmic_sys_(.+)$")
    local binding = call ~= nil and declared ~= nil and declared[call] ~= nil
    if fn.prototype ~= nil and not fn.static and not fn.inline and not binding then
      local at = tree.placed(fn.prototype)
      u.defines[fn.name] = { file = (if at ~= nil then at.file else nil end) or file, line = (if at ~= nil then at.line else nil end) or 0 }
    end
  end
  local function refer(n: Node)
    for _, child in ipairs(n.children) do
      refer(child)
    end
    local r = tree.referent(n)
    if r ~= nil and r.kind == "Function" then u.refers[r.name] = true end
  end
  for _, decl in ipairs(decls) do
    refer(decl)
  end
  return u
end

--- The functions a header declares that the file at `position` defines and no other translation unit needs: under no
--- variant does a file refer to one that it does not define there itself. Such a function is the file's own, and belongs
--- in it as `static`, out of the header. `variants` holds, for each variant, the unit of every file of the tree, in one
--- order. What `exempt` excuses is left out.
function rules.single_file(position: integer, variants: {{rules.Unit}}): {rules.Finding}
  local places: mut {string: rules.Place} = {}
  local file = ""
  for _, units in ipairs(variants) do
    local own = units[position]
    if own ~= nil then
      file = own.file
      for name, place in pairs(own.defines) do
        if places[name] == nil then places[name] = place end
      end
    end
  end
  local shared: mut {string: boolean} = {}
  for _, units in ipairs(variants) do
    for i, other in ipairs(units) do
      if i ~= position then
        for name in pairs(places) do
          if other.refers[name] == true and other.defines[name] == nil then shared[name] = true end
        end
      end
    end
  end
  local out: mut {rules.Finding} = {}
  for name, place in pairs(places) do
    if shared[name] ~= true and exempt[place.file .. " " .. name .. " single-file"] == nil then
      out[#out + 1] = {
        file = place.file, line = place.line, rule = "single-file", within = name,
        message = name .. " is used only by " .. file .. ", which defines it: " ..
          "make it static there and take it out of the header",
      }
    end
  end
  table.sort(out, function(a: rules.Finding, b: rules.Finding): boolean
    if a.file ~= b.file then return a.file < b.file end
    return a.line < b.line
  end)
  return out
end

--- Why `decls` cannot be checked: a function it defines whose name is not
--- read from clang's dump, named by the declaration's place. Nil when every
--- defined function has one.
function rules.unreadable(decls: {Node}): string?
  for _, decl in ipairs(decls) do
    if decl.kind == "FunctionDecl" and name_of(decl) == nil then
      for _, child in ipairs(decl.children) do
        if child.kind == "CompoundStmt" then
          local at = tree.placed(decl)
          local where = "?"
          local line = 0
          if at ~= nil then
            where = at.file or "?"
            line = at.line or 0
          end
          return "a function is defined at " .. where .. ":" ..
            tostring(line) .. " whose name is not read from clang's dump: " ..
            decl.text
        end
      end
    end
  end
  return nil
end

--- Every finding in `decls`, a translation unit's own declarations, that
--- `exempt` does not excuse, sorted by place. `declared` is what
--- core/syscalls.h and core/process.h declare each binding returns, by
--- the binding's name.
function rules.check(decls: {Node}, file: string,
                     declared: {string: rules.Declared}): mut {rules.Finding}
  local fns = functions(decls)
  local findings: mut {rules.Finding} = {}
  local ctx: Context = { file = file, within = "", findings = findings,
    releasing = releasing(fns), truthful = truthful(fns),
    shapes = failure_shapes(fns) }
  local byname: mut {string: Function} = {}
  for _, fn in ipairs(fns) do
    byname[fn.name] = fn
  end
  for _, fn in ipairs(fns) do
    ctx.within = fn.name
    narrowed(ctx, fn)
    descriptor_arguments(ctx, fn, byname, declared)
    above_buffer(ctx, fn)
    returned_shape(ctx, fn, declared)
    returned_constant(ctx, fn)
    true_alone(ctx, fn)
    local state: State = { held = {}, locals = {}, reported = {}, status = {}, strings = {} }
    statement(ctx, fn.body, state)
  end
  local out: mut {rules.Finding} = {}
  for _, f in ipairs(findings) do
    if exempt[f.file .. " " .. f.within .. " " .. f.rule] == nil then
      out[#out + 1] = f
    end
  end
  table.sort(out, function(a: rules.Finding, b: rules.Finding): boolean
    if a.file ~= b.file then return a.file < b.file end
    if a.line ~= b.line then return a.line < b.line end
    return a.rule < b.rule
  end)
  return out
end

return rules
