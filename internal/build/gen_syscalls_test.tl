local gen_syscalls = require("internal.build.gen_syscalls")
local analyzer = require("internal.build.syntax_analyzer")
local contract_rules = require("lang.contract_rules")

local function lines(parts: {string}): string
  return table.concat(parts, "\n") .. "\n"
end

local header = lines({
  "/*",
  " * --- What `stat` reports.",
  " * ---@class Stat",
  " * ---@field size integer the size in bytes",
  " * ---@field kind Kind what it is",
  " */",
  "",
  "/*",
  " * --- What a path is.",
  " * ---@alias Kind",
  " * ---| \"file\" # a regular file",
  " * ---| \"dir\" # a directory",
  " */",
  "",
  "/*",
  " * --- Opens a path and returns a descriptor.",
  " * --- The mode has umask semantics.",
  " * ---",
  " * ---@param path string the path to open",
  " * ---@param mode? integer the creation mode",
  " * ---@return integer|nil fd the descriptor, or nil on failure",
  " * ---@return string error what went wrong, when fd is nil",
  " * ---@return integer errno the error number, when fd is nil",
  " */",
  "COSMIC_SYSCALL(open, 2);",
  "",
  "/*",
  " * ---@class Constants",
  " * ---@field O_RDONLY integer open for reading",
  " */",
  "COSMIC_CONSTANT(O_RDONLY)",
})

--- The generated declaration's documented symbols, by symbol.
local function docs(): {string: analyzer.DocEntry}
  local source, trouble = gen_syscalls.declaration(header)
  assert(source ~= nil, trouble)
  local found, err = analyzer.analyze(source, "syscalls.d.tl")
  assert(found ~= nil, "analyze failed: " .. tostring(err))
  local by_symbol: mut {string: analyzer.DocEntry} = {}
  for _, entry in ipairs(found.docs) do
    by_symbol[entry.symbol] = entry
  end
  return by_symbol
end

--- `cosmic docs` shows a call with the header's own prose -- every
--- line of it, then what each parameter and result is -- rather than
--- a bare signature.
local function test_a_call_carries_its_prose()
  local open = docs()["open"]
  assert(open ~= nil, "no docs row for open")
  local want = table.concat({
    "Opens a path and returns a descriptor.",
    "The mode has umask semantics.",
    "@param path the path to open",
    "@param mode the creation mode",
    "@return fd the descriptor, or nil on failure",
    "@return error what went wrong, when fd is nil",
    "@return errno the error number, when fd is nil",
  }, "\n")
  assert(open.text == want, open.text)
end

local function test_classes_and_fields_carry_their_prose()
  local by_symbol = docs()
  local stat = assert(by_symbol["Stat"], "Stat is documented")
  assert(stat.text == "What `stat` reports.", stat.text)
  local size = assert(by_symbol["Stat.size"], "Stat.size is documented")
  assert(size.text == "the size in bytes", size.text)
  local read_only = assert(by_symbol["O_RDONLY"], "O_RDONLY is documented")
  assert(read_only.text == "open for reading", read_only.text)
  local module = assert(by_symbol[""], "the module is documented").text
  -- The line that says the table is a binding is for the build: the docs do not show it.
  assert(module == "The syscall table: one C function per call, the same on Linux\n" ..
      "and on macOS.", module)
end

--- The table is documented under the name every caller gives it,
--- `local sys = require("cosmic.sys")`, so `cosmic docs sys.open` and
--- the module page say [`sys.open`], as a caller writes it.
local function test_the_table_is_documented_as_sys()
  local source = assert(gen_syscalls.declaration(header))
  assert(source:find("\nlocal record sys\n", 1, true), source)
  assert(source:find("\nreturn sys\n", 1, true), source)
  assert(not source:find("record syscalls", 1, true), source)
end

--- The generated source names, for each declaration, its line in the
--- header -- what the build shows in place of the generated source's
--- own lines.
local function test_each_declaration_names_its_header_line()
  local source = assert(gen_syscalls.declaration(header))
  for _, want in ipairs({ "-- line Stat 3", "-- line Stat.size 4", "-- line Kind 10",
      "-- line open 25", "-- line O_RDONLY 29" }) do
    assert(source:find("\n" .. want .. "\n", 1, true), want .. " missing from:\n" .. source)
  end
end

--- The checker's list of the tables of C bindings, which a binary carries, names each target: a table left out would take
--- the return positions its functions fail with for plain values.
local function test_the_checkers_bindings_are_the_targets()
  local paths: mut {string} = {}
  for i, derivation in ipairs(gen_syscalls.targets) do
    paths[i] = derivation.path
  end
  local bindings: mut {string} = {}
  for i, path in ipairs(contract_rules.bindings()) do
    bindings[i] = path
  end
  table.sort(paths)
  table.sort(bindings)
  assert(table.concat(paths, " ") == table.concat(bindings, " "), table.concat(bindings, " "))
end

--- The raw process table's declaration is its own record, opened with
--- its own summary and mapped to its own header, not the syscall
--- table's.
local function test_a_target_names_its_own_record_and_header()
  local process: gen_syscalls.Target? = nil -- declared: member_missing
  for _, derivation in ipairs(gen_syscalls.targets) do
    if derivation.path == "internal.cosmic.process" then process = derivation.target end
  end
  assert(process ~= nil and process.header == "core/process.h", "no process target")
  local source = assert(gen_syscalls.declaration(header, process))
  assert(source:find("\nlocal record process\n", 1, true), source)
  assert(source:find("\nreturn process\n", 1, true), source)
  assert(source:find("sits in core/process.h", 1, true), source)
  assert(not source:find("syscall table", 1, true), source)
end

--- A header declaring one fallible call whose first return is `first`.
local function fallible(first: string): string
  return lines({
    "/*",
    " * --- Does a thing.",
    " * ---@return " .. first .. " ok what it made, or the failure's lead",
    " * ---@return string error what went wrong",
    " * ---@return integer errno the error number",
    " */",
    "COSMIC_SYSCALL(thing, 0);",
  })
end

--- Before a boot, a header the boot would refuse is refused, naming the
--- header; a binding that takes a descriptor with no case in
--- core/artifact_fd_test.tl's `cases` (and none it exempts) gets a note,
--- and none without that file's text.
local function test_a_boot_is_prechecked_for_refused_headers_and_missing_fd_cases()
  local refused = gen_syscalls.prechecked({ ["core/socket.h"] = fallible("boolean|nil") }).refused
  assert(refused ~= nil and refused:find("^core/socket%.h: .*never boolean|nil") ~= nil, refused)
  local taking = lines({
    "/*",
    " * --- Whether it went.",
    " * ---@param fd integer the descriptor",
    " * ---@return boolean gone whether it went",
    " */",
    "COSMIC_SYSCALL(gone, 1);",
    "",
    "/*",
    " * --- Whether it came.",
    " * ---@param fd integer the descriptor",
    " * ---@return boolean came whether it came",
    " */",
    "COSMIC_SYSCALL(came, 1);",
    "",
    "/*",
    " * --- Hands descriptors on.",
    " * ---@param fds integer[] the descriptors",
    " * ---@return boolean ok whether it did",
    " */",
    "COSMIC_SYSCALL(relaunch, 1);",
  })
  local fd_test = lines({
    "local not_descriptors: {string: boolean} = {",
    "  relaunch = true, -- not this process's",
    "}",
    "",
    "local cases: {string: function(at: integer, fd: integer)} = {",
    "  came = function(_: integer, fd: integer) socket.came(fd) end,",
    "}",
    "",
    "local field_cases: {string: function(field: string, fd: integer)} = {",
    "  Cased = function(_: string, fd: integer) process.spawn(fd) end,",
    "}",
  })
  local found = gen_syscalls.prechecked({ ["core/socket.h"] = taking }, fd_test)
  assert(found.refused == nil, found.refused)
  local notes = found.notes
  assert(#notes == 1, table.concat(notes, "\n"))
  assert(notes[1]:find("^core/socket%.h: gone takes a descriptor %(fd%) and core/artifact_fd_test%.tl's") ~= nil,
    notes[1])
  local unasked = gen_syscalls.prechecked({ ["core/socket.h"] = taking }).notes
  assert(#unasked == 0, table.concat(unasked, "\n"))
  local unread = gen_syscalls.prechecked({ ["core/socket.h"] = taking }, "local cases = {}\n").notes
  assert(#unread == 1 and unread[1]:find("no `cases` table read from it", 1, true) ~= nil,
    table.concat(unread, "\n"))
  local no_fields = gen_syscalls.prechecked({ ["core/socket.h"] = taking },
    "local cases = {\n  came = function() end,\n}\n").notes
  local said = table.concat(no_fields, "\n")
  assert(said:find("no `field_cases` table read from it", 1, true) ~= nil, said)
end

--- A class with a descriptor field that core/artifact_fd_test.tl's
--- `field_cases` has no case for, and does not count among its
--- `unread_classes`, gets a note; a method field that answers a
--- descriptor is none.
local function test_a_boot_is_prechecked_for_descriptor_fields_with_no_case()
  local classes = lines({
    "/*",
    " * --- What a start reads.",
    " * ---@class Taken",
    " * ---@field stdin integer|nil the child's fd 0",
    " */",
    "",
    "/*",
    " * --- What a start reads, with a case.",
    " * ---@class Cased",
    " * ---@field fd integer the descriptor",
    " */",
    "",
    "/*",
    " * --- What a call answers.",
    " * ---@class Answer",
    " * ---@field fd integer the open descriptor",
    " */",
    "",
    "/*",
    " * --- A socket.",
    " * ---@class Sock: userdata",
    " * ---@field fd fun(self:Sock):integer the descriptor",
    " */",
    "",
    "/*",
    " * --- Whether it went.",
    " * ---@return boolean gone whether it went",
    " */",
    "COSMIC_SYSCALL(gone, 0);",
  })
  local fd_test = lines({
    "local cases: {string: function(at: integer, fd: integer)} = {",
    "  came = function(_: integer, fd: integer) socket.came(fd) end,",
    "}",
    "",
    "local field_cases: {string: function(field: string, fd: integer)} = {",
    "  Cased = function(_: string, fd: integer) process.spawn(fd) end,",
    "}",
    "",
    "local unread_classes: {string: boolean} = {",
    "  Answer = true, -- answered",
    "}",
  })
  local found = gen_syscalls.prechecked({ ["core/process.h"] = classes }, fd_test)
  assert(found.refused == nil, found.refused)
  local notes = found.notes
  assert(#notes == 1, table.concat(notes, "\n"))
  assert(notes[1]:find("^core/process%.h: Taken has a descriptor field %(stdin%) and core/artifact_fd_test%.tl's") ~= nil,
    notes[1])
end

--- A fallible call is an effect, failing with false, or a value,
--- failing with nil: `boolean|nil` says it is both.
local function test_a_fallible_call_is_an_effect_or_a_value()
  local _, trouble = gen_syscalls.read(fallible("boolean|nil"))
  assert(trouble ~= nil and trouble:find("never boolean|nil", 1, true) ~= nil, trouble) -- checked: compare_disjoint
  local _, bare = gen_syscalls.read(fallible("string"))
  assert(bare ~= nil and bare:find("fails with nil", 1, true) ~= nil, bare) -- checked: compare_disjoint
  assert(gen_syscalls.read(fallible("boolean")) ~= nil)
  assert(gen_syscalls.read(fallible("string|nil")) ~= nil)
end

--- A call with no `@return` never returns, and the declaration says so:
--- `: never` ends the block of a guard that calls it. One with a result
--- does not.
local function test_a_call_with_no_return_is_declared_never()
  local source = assert(gen_syscalls.declaration(lines({
    "/*",
    " * --- Ends the process.",
    " * ---@param status? integer the exit status",
    " */",
    "COSMIC_SYSCALL(leave, 1);",
    "",
    "/*",
    " * --- The process id.",
    " * ---@return integer pid the id",
    " */",
    "COSMIC_SYSCALL(getpid, 0);",
  })))
  assert(source:find("leave: function(status?: integer): never", 1, true) ~= nil, source)
  assert(source:find("getpid: function(): integer", 1, true) ~= nil, source)
end

--- A fallible call answers alternatives: its value alone, or nil (false for a boolean) with the reason and errno; a
--- call whose first result is `false` returns only when it fails, so it keeps its one list.
local function test_a_fallible_call_answers_alternatives()
  local function call(name: string, first: string, extra?: string): string
    local parts: mut {string} = { "/*", " * --- A call.", " * ---@return " .. first .. " v the value",
      " * ---@return string error what went wrong", " * ---@return integer errno the error number" }
    if extra ~= nil then
      parts[#parts + 1] = " * ---@return " .. extra .. " stage where it failed"
    end
    parts[#parts + 1] = " */"
    parts[#parts + 1] = "COSMIC_SYSCALL(" .. name .. ", 0);"
    parts[#parts + 1] = ""
    return table.concat(parts, "\n")
  end
  local source = assert(gen_syscalls.declaration(call("value", "integer|nil") .. call("effect", "boolean") ..
      call("staged", "integer|nil", "string|nil") .. call("replace", "false")))
  assert(source:find("value: function(): (integer) | (nil, string, integer)\n", 1, true) ~= nil, source)
  assert(source:find("effect: function(): (true) | (false, string, integer)\n", 1, true) ~= nil, source)
  assert(source:find("staged: function(): (integer) | (nil, string, integer, string?)\n", 1, true) ~= nil, source)
  assert(source:find("replace: function(): false, string, integer\n", 1, true) ~= nil, source)
end

--- The `COSMIC_CONSTANT` lines after the `Constants` block are what
--- core/syscalls.c sets the constants from, so they name its fields
--- exactly, in order: none missing, none extra, none out of place.
local function test_constants_are_held_to_their_class()
  local function with(entries: {string}): string
    local parts: mut {string} = {
      "/*",
      " * --- Closes a descriptor.",
      " * ---@param fd integer the descriptor",
      " * ---@return boolean ok false on failure",
      " * ---@return string error what went wrong",
      " * ---@return integer errno the error number",
      " */",
      "COSMIC_SYSCALL(close, 1);",
      "/*",
      " * ---@class Constants",
      " * ---@field A integer a",
      " * ---@field B integer b",
      " */",
    }
    for _, entry in ipairs(entries) do
      parts[#parts + 1] = entry
    end
    return lines(parts)
  end
  assert(gen_syscalls.read(with({ "COSMIC_CONSTANT(A)", "", "COSMIC_CONSTANT(B)" })))
  local record Case
    entries: {string}
    refusal: string
  end
  local cases: {Case} = {
    { entries = { "COSMIC_CONSTANT(A)" },
      refusal = "the field B has no COSMIC_CONSTANT(B)" },
    { entries = { "COSMIC_CONSTANT(B)", "COSMIC_CONSTANT(A)" },
      refusal = "the field A has no COSMIC_CONSTANT(A)" },
    { entries = { "COSMIC_CONSTANT(A)", "COSMIC_CONSTANT(B)", "COSMIC_CONSTANT(C)" },
      refusal = "COSMIC_CONSTANT(C) names no field" },
  }
  local stray = with({ "COSMIC_CONSTANT(A)", "COSMIC_CONSTANT(B)" }):gsub(
    "COSMIC_SYSCALL%(close, 1%);", "COSMIC_SYSCALL(close, 1);\nCOSMIC_CONSTANT(C)")
  local refused, refusal = gen_syscalls.read(stray)
  assert(refused == nil and refusal:find("one stands outside", 1, true) ~= nil, refusal)
  for _, case in ipairs(cases) do
    local read, trouble = gen_syscalls.read(with(case.entries))
    assert(read == nil and trouble:find(case.refusal, 1, true) ~= nil, trouble)
  end
end

--- A `userdata` class is a userdata record: its `fun(...)` fields are
--- methods, written without spaces as a field's type is one word, and
--- one named `__*` a metamethod. A class of any other parent is refused.
local function test_a_userdata_class_declares_methods_and_metamethods()
  local function with(class: string): string
    return lines({
      "/*",
      " * --- A thing that owns something.",
      " * ---@class " .. class,
      " * ---@field fd fun(self:Owner):integer what it owns",
      " * ---@field close fun(self:Owner):boolean,string,integer lets it go",
      " * ---@field taken fun(self:Owner,most:integer|nil):{string}|nil,string,integer what it held",
      " * ---@field step fun(self:Owner):boolean,{integer},{integer},integer whether it is done, and what it waits for",
      " * ---@field lost fun(self:Owner):(string,string,integer)|(nil) what it lost and why, or nil",
      " * ---@field __close fun(self:Owner) lets it go, quietly",
      " */",
      "",
      "/*",
      " * --- Makes one.",
      " * ---@return Owner|nil owner the one made, or nil on failure",
      " * ---@return string error what went wrong",
      " * ---@return integer errno the error number",
      " */",
      "COSMIC_SYSCALL(make, 0);",
    })
  end
  local source = assert(gen_syscalls.declaration(with("Owner: userdata")))
  for _, want in ipairs({
      "  record Owner\n    userdata\n",
      "    fd: function(self: Owner): integer\n",
      "    close: function(self: Owner): (true) | (false, string, integer)\n",
      "    taken: function(self: Owner, most: integer?): ({string}) | (nil, string, integer)\n",
      "    step: function(self: Owner): boolean, {integer}, {integer}, integer\n",
      "    lost: function(self: Owner): (string, string, integer) | (nil)\n",
      "    __close: function(self: Owner)\n",
      "  make: function(): (Owner) | (nil, string, integer)\n",
  }) do
    assert(source:find(want, 1, true), want .. " missing from:\n" .. source)
  end
  local found, err = analyzer.analyze(source, "syscalls.d.tl")
  assert(found ~= nil, "analyze failed: " .. tostring(err))
  for _, class in ipairs({ "Owner: table", "Owner userdata" }) do
    local refused, why = gen_syscalls.read(with(class))
    assert(refused == nil and why:find("a parent other than userdata", 1, true) ~= nil, class .. ": " .. why)
  end
end

--- An `@alias` is an enum, declared before the classes whose fields
--- name it, so comparing a field of it with a string outside it is a
--- compile error; its doc is its prose, then each member's meaning.
local function test_an_alias_is_an_enum_its_members_documented()
  local source = assert(gen_syscalls.declaration(header))
  local enum_at = source:find('  enum Kind\n    "file"\n    "dir"\n  end\n', 1, true)
  local record_at = source:find("  record Stat\n", 1, true)
  assert(enum_at ~= nil and record_at ~= nil and enum_at < record_at, source)
  assert(source:find("    kind: Kind\n", 1, true), source)
  local kind = docs()["Kind"]
  assert(kind ~= nil, "no docs row for Kind")
  local want = 'What a path is.\n\n- `"file"`: a regular file\n- `"dir"`: a directory'
  assert(kind.text == want, kind.text)
end

--- An alias whose block is malformed is refused, naming what is wrong.
local function test_a_malformed_alias_is_refused()
  local function with(body: {string}): string
    local parts: mut {string} = { "/*" }
    for _, line in ipairs(body) do
      parts[#parts + 1] = " * ---" .. line
    end
    parts[#parts + 1] = " */"
    return lines(parts) .. fallible("boolean")
  end
  local record Case
    body: {string}
    refusal: string
  end
  local cases: {Case} = {
    { body = { " What it is.", "@alias Kind" }, refusal = "Kind: the alias has no members" },
    { body = { "@alias Kind", '| "file" # a file' }, refusal = "Kind: the alias says nothing" },
    { body = { " What it is.", "@alias Kind", '| "file"' },
      refusal = 'the member "file" says nothing' },
    { body = { " What it is.", "@alias Kind", "| file # a file" },
      refusal = "a member line is not" },
    { body = { " What it is.", "@alias Kind string" }, refusal = "names no alias" },
    { body = { " What it is.", "@class Kind", "@field a integer a", "@alias Other",
      '| "a" # a' }, refusal = "both a class and an alias" },
    { body = { " What it is.", "@alias Kind", '| "file" # a file', '| "file" # again' },
      refusal = 'the member "file" is listed twice' },
    { body = { " What it is.", "@alias Kind", "@type string", '| "file" # a file' },
      refusal = "Kind: an alias block takes no @type" },
  }
  assert(gen_syscalls.read(with({ " What it is.", "@alias Kind", '| "file" # a file' })))
  local clash = with({ " What it is.", "@alias Stat", '| "file" # a file' }) ..
    lines({ "/*", " * --- A class.", " * ---@class Stat", " * ---@field a integer a", " */" })
  local refused, why = gen_syscalls.read(clash)
  assert(refused == nil and why:find("Stat: names both a class and an alias", 1, true) ~= nil, tostring(why))
  for _, case in ipairs(cases) do
    local read, trouble = gen_syscalls.read(with(case.body))
    assert(read == nil and trouble:find(case.refusal, 1, true) ~= nil, tostring(trouble))
  end
end
