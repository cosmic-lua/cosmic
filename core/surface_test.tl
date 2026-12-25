--- The environment core/surface.c builds: `print` over the syscall
--- table, a traceback where `debug` used to be, and a name the surface
--- removed saying what took its place.

local Bench = require("cosmic.bench")
local Bigint = require("cosmic.bigint")
local Fs = require("cosmic.fs")
local Removed = require("cosmic.removed")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Compiled = require("internal.cosmic.compiled")
local errors = require("internal.cosmic.errors")
local Globals = require("internal.cosmic.globals")

--- What `fn` printed to descriptor 1, which it was pointed at a file of
--- `tmp` for, and restored after.
local function printed(tmp: string, fn: function()): string
  local path = tmp .. "/printed"
  local file = assert(sys.open(path, sys.O_CREAT | sys.O_WRONLY | sys.O_TRUNC, 420))
  local saved = assert(sys.dup(1))
  assert(sys.dup2(file, 1))
  local ok = pcall(fn) -- checked: alternatives_as_value
  assert(sys.dup2(saved, 1))
  assert(sys.close(saved))
  assert(sys.close(file))
  assert(ok, "the printing raised")
  return (assert(Fs.read(path)))
end

--- What the core calls for a program may wait: a page runs the program's
--- main as a coroutine, which gives the thread back at each wait.
local function test_a_call_made_from_c_yields_and_goes_on()
  local answer = ""
  local running = coroutine.create(function()
    answer = tostring(Compiled.call(function(...: any): (any...)
      coroutine.yield()
      return ...
    end, 7))
  end)
  assert(coroutine.resume(running))
  assert(answer == "" and coroutine.status(running) == "suspended")
  assert(coroutine.resume(running))
  assert(answer == "7", answer)
end

--- One line longer than a `luaL_Buffer` holds inline (1 KB on a 64-bit
--- build), from arguments whose text only exists once `print` converts
--- them: the path that once freed the buffer out from under itself. A
--- core built with Lua's API checks or AddressSanitizer fails here.
local function test_print_carries_a_line_past_the_inline_buffer(tmp: string)
  local long = string.rep(".", 1100)
  local shown = setmetatable({}, { -- checked: setmetatable_call
    __tostring = function(): string return "(a value that prints itself)" end,
  })
  local text = printed(tmp, function()
    print("surface_test: a long print ->", 42, shown, long, true, nil)
  end)
  assert(text == "surface_test: a long print ->\t42\t(a value that prints itself)\t" .. long ..
      "\ttrue\tnil\n", text)
end

local function test_print_with_nothing_writes_an_empty_line(tmp: string)
  assert(printed(tmp, function() print() end) == "\n")
end

--- `print` shows a table's fields, those of the values in it too, so a
--- secret must hold nothing a field shows.
local function test_print_shows_no_secret_a_table_holds(tmp: string)
  local secret = Bigint.hide("hunter2")
  local text = printed(tmp, function() print({ key = secret }, { secret }, secret) end)
  assert(text:find("hunter2", 1, true) == nil, text)
  assert(text:find("\tBigint.Secret (7 bytes)\n", 1, true) ~= nil, text)
end

--- The error a chunk of plain Lua raises, compiled past the checker by
--- `load` the way any Lua a program is handed would be.
local function raised(code: string): string
  local chunk = assert(load(code, "=plain.lua", "t", Globals.table()))
  local ok, trouble = pcall(chunk)
  assert(not ok, "expected " .. code .. " to raise")
  return tostring(trouble)
end

--- A removed library's field says what replaced that very field, at the
--- line that reached for it, in the words a refused compile uses too
--- ([`cosmic.removed`]'s `message`).
local function test_a_removed_field_says_what_replaced_it()
  local trouble = raised('return os.getenv("HOME")')
  assert(trouble == "plain.lua:1: " .. Removed.message("os", "getenv"), trouble)
  assert(trouble:find('use Env.get(name) (local Env = require("cosmic.env"))', 1, true) ~= nil,
    trouble)
  trouble = raised('io.stderr:write("x")')
  assert(trouble:find("Fs.stderr:write(text)", 1, true) ~= nil, trouble)
  trouble = raised("return debug.traceback()")
  assert(trouble:find("Errors.trace(message, level)", 1, true) ~= nil, trouble)
  trouble = raised("return os.frobnicate")
  assert(trouble:find("os.frobnicate is not available: time is cosmic.time", 1, true) ~= nil,
    trouble)
end

local function test_writing_or_calling_a_removed_library_says_what_replaced_it()
  local trouble = raised("os.exit = nil")
  assert(trouble:find("os.exit is not available: use Proc.exit(status)", 1, true) ~= nil,
    trouble)
  trouble = raised("io()")
  assert(trouble == "plain.lua:1: " .. Removed.message("io"), trouble)
  trouble = raised("return io[1]")
  assert(trouble == "plain.lua:1: " .. Removed.message("io"), trouble)
end

--- A removed function raises the moment it is read; nothing is left to
--- call it with.
local function test_a_removed_function_says_what_replaced_it()
  for name, replacement in pairs({ dofile = "require", loadfile = "require" }) do
    local trouble = raised("return " .. name)
    assert(trouble == "plain.lua:1: " .. Removed.message(name), trouble)
    assert(trouble:find(replacement, 1, true) ~= nil,
      name .. "'s refusal must name " .. replacement)
  end
end

--- The fields of `package` that are gone raise what replaced them,
--- read or written, rather than yielding a nil that fails somewhere
--- else; the fields that remain are untouched.
local function test_a_removed_package_field_says_what_replaced_it()
  for _, field in ipairs(Removed.package_fields) do
    local expected = "plain.lua:1: " .. Removed.message("package", field)
    local trouble = raised("return package." .. field)
    assert(trouble == expected, trouble)
    trouble = raised("package." .. field .. " = 'x'")
    assert(trouble == expected, trouble)
  end
  local trouble = raised('return package.path .. "x"')
  assert(trouble:find("there is no file search path", 1, true) ~= nil, trouble)
  assert(package.loaded ~= nil and package.preload ~= nil and package.searchers ~= nil) -- checked: compare_disjoint*3
  assert(package.config ~= nil) -- checked: compare_disjoint
  local other = assert(load("package.frobnicate = 1\nlocal seen = package.frobnicate\n" ..
      "package.frobnicate = nil\nreturn seen, package.frobnicate", "=other.lua", "t", Globals.table()))
  local seen, gone = other()
  assert(seen == 1 and gone == nil)
end

--- A `require` of a removed library says what replaced it, as the
--- checker's `module not found` does.
local function test_requiring_a_removed_library_says_what_replaced_it()
  for _, name in ipairs({ "io", "os", "debug" }) do
    local trouble = raised("return require('" .. name .. "')")
    assert(trouble:find("no module '" .. name .. "' in the store", 1, true) ~= nil, trouble)
    assert(trouble:find(Removed.message(name), 1, true) ~= nil, trouble)
  end
  local trouble = raised("return require('not_a_removed_library')")
  assert(trouble:find("is not available", 1, true) == nil, trouble)
end

local function test_a_name_that_never_existed_is_nil()
  local globals = _G as {string: any} -- checked: cast_refused, unchecked_binding
  assert(globals["cosmic_surface_test_never_defined"] == nil)
end

--- The state's allocator keeps freed big blocks for reuse. A buffer
--- that grows through its sizes moves between them, and one that ends
--- shorter than it grew shrinks: every string made that way, and every
--- one made after its blocks were freed and handed out again, holds
--- exactly its own bytes. A `gsub` that puts one byte for another grows its
--- buffer step by step: one for 30,000 bytes grows past the 32 KiB from
--- which blocks are kept, and ends below it.
local function test_big_strings_keep_their_bytes_through_reused_blocks()
  local sizes = { 30000, 33000, 40960, 40961, 65536, 65537, 100000, 1 << 20,
    (2 << 20) - 1, 2 << 20, (2 << 20) + 1, 3 << 20 }
  for round = 1, 3 do
    local made: mut {string} = {}
    for index, size in ipairs(sizes) do
      local byte = string.char(65 + (index + round) % 26)
      local pieces: mut {string} = {}
      for i = 1, size // 1000 do
        pieces[i] = string.rep(byte, 1000)
      end
      pieces[#pieces + 1] = string.rep(byte, size % 1000)
      local joined = table.concat(pieces)
      local repeated = string.rep(byte, size)
      assert(#joined == size and joined == repeated, "size " .. tostring(size))
      if size <= 100000 then
        local grown = (string.rep("-", size - 1) .. byte):gsub("-", byte)
        assert(grown == repeated, "grown to " .. tostring(size))
      end
      made[index] = joined:sub(2) .. "!"
    end
    collectgarbage("collect")
    for index, size in ipairs(sizes) do
      local byte = string.char(65 + (index + round) % 26)
      assert(made[index] == string.rep(byte, size - 1) .. "!", "size " .. tostring(size))
    end
  end
end

--- `math.floor` and `math.ceil` return an integer, as they are declared to, or raise.
local function test_floor_and_ceil_return_an_integer_or_raise()
  for name, round in pairs({ floor = math.floor, ceil = math.ceil }) do
    for _, x in ipairs({ 1e300, -1e300, 2.0 ^ 63, 1 / 0, -1 / 0, 0 / 0 }) do
      local why = Test.raises(function() round(x) end)
      assert(why:find("number has no integer representation", 1, true) ~= nil, name .. ": " .. why)
    end
    for _, whole in ipairs({ 0, 7, -7, math.maxinteger, math.mininteger }) do
      assert(round(whole) == whole and math.type(round(whole)) == "integer", name .. " " .. tostring(whole))
    end
    assert(round(-(2.0 ^ 63)) == math.mininteger and math.type(round(-(2.0 ^ 63))) == "integer")
  end
  assert(math.floor(1.5) == 1 and math.floor(-1.5) == -2 and math.ceil(1.5) == 2 and math.ceil(-1.5) == -1)
  assert(math.type(math.floor(1.5)) == "integer" and math.type(math.ceil(1.5)) == "integer")
  local function read(text: string): any
    return assert(load("return math.floor(" .. text .. ")"))()
  end
  assert(read("'2.5'") == 2)
  for _, wrong in ipairs({ "nil", "'x'", "1e300", "{}" }) do
    local why = Test.raises(function() read(wrong) end)
    assert(why:find("bad argument #1 to 'floor'", 1, true) ~= nil, why)
  end
end

--- `table.sort` sorts a short list on the stack and a longer one in a copy: a comparator sees neither, so one that
--- shortens the list is never given nil, and one that raises leaves the list as it was.
local function test_sort_gives_a_comparator_the_elements_alone()
  for _, n in ipairs({ 0, 1, 2, 3, 7, 16, 17, 100 }) do
    local up: mut {integer} = {}
    for i = 1, n do
      up[i] = (i * 37) % 101
    end
    local down: mut {integer} = { table.unpack(up) }
    local cut: mut {integer} = { table.unpack(up) }
    table.sort(up)
    table.sort(down, function(a: integer, b: integer): boolean return a > b end)
    table.sort(cut, function(a: integer, b: integer): boolean
      while #cut > 0 do table.remove(cut) end
      return a < b
    end)
    assert(#up == n and #down == n and #cut == n, tostring(n))
    for i = 1, n do
      assert(up[i] == down[n + 1 - i] and up[i] == cut[i] and (i == 1 or up[i - 1]! <= up[i]!), tostring(n) .. " at " .. tostring(i))
    end
  end
  for _, n in ipairs({ 5, 50 }) do
    local list: mut {integer} = {}
    for i = 1, n do
      list[#list + 1] = -i
    end
    Test.raises(function()
      table.sort(list, function(a: integer, b: integer): boolean
        if a < -3 or b < -3 then error("enough") end
        return a < b
      end)
    end, "enough")
    assert(list[1] == -1 and list[n] == -n)
  end
  -- an `__lt` is given the elements alone too, wherever in the list the first with one stands
  for _, n in ipairs({ 8, 50 }) do
    local seen = Test.raises(function()
      assert(load(([[
        local list = {}
        local metatable = { __lt = function(a, b)
          assert(a ~= nil and b ~= nil)
          for i = #list, 1, -1 do list[i] = nil end
          return false
        end }
        list[1] = 1
        for i = 2, %d do list[i] = setmetatable({}, metatable) end
        table.sort(list)
        error("sorted " .. #list, 0)
      ]]):format(n)))()
    end)
    assert(seen == "sorted " .. tostring(n), seen)
  end
  -- an order that says each is before the other ends, whatever it leaves
  for _, n in ipairs({ 16, 17 }) do
    local list: mut {integer} = {}
    for i = 1, n do
      list[#list + 1] = i
    end
    local _, _ = pcall(function() table.sort(list, function(_a: integer, _b: integer): boolean return true end) end)
    assert(#list == n)
  end
  local words: mut {string} = { "b", "a", "c" }
  table.sort(words)
  assert(table.concat(words) == "abc")
  local why = Test.raises(function() assert(load("table.sort({ 1, 'a' })"))() end)
  assert(why:find("attempt to compare", 1, true) ~= nil, why)
  for _, comparator in ipairs({ "5", "setmetatable({}, { __call = print })" }) do
    local wrong = Test.raises(function() assert(load("table.sort({ 3, 2, 1 }, " .. comparator .. ")"))() end)
    assert(wrong:find("function expected", 1, true) ~= nil, wrong)
  end
end

--- `where` names the source and line of a Lua frame without a
--- traceback: the caller at level 1, its caller at 2, and past a frame that
--- runs C (a `pcall`) the first Lua one above it; nil where the stack ends.
local function test_where_names_a_frame_by_source_and_line()
  local here = errors.where() as string -- checked: cast_refused
  assert(here:match("^.-:(%d+)$") ~= nil, here)
  local function asks(level: integer): string?
    local place = errors.where(level)
    return place
  end
  local inner = asks(1) as string -- checked: cast_refused
  local function number(place: string): integer
    return math.tointeger(tonumber(place:match(":(%d+)$"))) or -1
  end
  assert(number(inner) == number(here) + 3, inner .. " against " .. here)
  local up, same = asks(2), errors.where()
  assert(up ~= nil and same ~= nil and number(up) == number(same), tostring(up) .. " " .. tostring(same))
  -- Level 2 from a function `pcall` runs is the `pcall`, which runs C: the
  -- first Lua frame above it is this one, at the line of the call.
  local viewed: string? = nil
  local ok, line = pcall(function() viewed = errors.where(2) end), number(errors.where() as string) -- checked: alternatives_as_value, cast_refused
  local viewed_value = viewed
  assert(ok and viewed_value ~= nil and number(viewed_value) == line, tostring(viewed_value) .. " against " .. tostring(line))
  assert(errors.where(1000) == nil)
end

-- Benches of the state's allocator: the small blocks a loop makes and
-- drops.

local function bench_closures_1000(b: Bench.B)
  for _ = 1, b.n do
    for i = 1, 1000 do
      local _ = function(): integer return i end
    end
  end
end

local function bench_tables_1000(b: Bench.B)
  for _ = 1, b.n do
    for i = 1, 1000 do
      local _ = { i, i }
    end
  end
end
