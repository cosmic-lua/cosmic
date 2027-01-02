--- Tracks every C function of the core that a test must enter: each function [`Coverage.native_functions`] lists in a
--- `core/*.c` file. Every core cosmic ships and tests with observes its own C. A whole test run of cosmic's own tree
--- (locally on the release core, and in CI on the sanitized core too) fails if no test enters a function, either in
--- its own process or in a child process it starts (see [`Coverage.children`]). A function is exempt if `exempt`
--- names it with the reason no test can enter it, or if `exempt_on` names it for the current host. A function whose
--- named prerequisite the runner found absent is reported unavailable on that host alone.
---
--- A header's `static inline` helper is left out. Every file that uses it compiles its own copy and inlines it when
--- it is small, so whether one remaining copy's first line runs says nothing about the tests.
---
--- The compiler can leave a function with no line of its own. In a function that only forwards to another one, which
--- is inlined there, every block lies on a line of that other function. Hits name lines, not blocks, so such a function
--- counts as entered if the line of its first instruction is hit ([`c_functions.tally`]).
-- TODO: tell a forwarding function from the function inlined in it, once the core reports which functions were entered
-- by block (core/coverage.c's `cosmic_native_coverage_entry`). Until then a forwarding function that no test enters
-- passes if a test runs the other one.

local Coverage = require("cosmic.coverage")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local host_names = require("internal.build.host_names")
local type host_requires = require("internal.build.host_requires")

local record c_functions
  --- Result of comparing a run's hits against every C function.
  record Tally
    --- Functions that no test entered and that are not exempt, each named by [`key_of`], sorted.
    unentered: mut {string}
    --- Number of functions entered.
    mut entered: integer
    --- Number of exempt functions that were not entered.
    mut exempted: integer
    --- Total number of functions.
    total: integer
    --- Exempt functions that a test entered, each named by [`key_of`], sorted. This core does not need their
    --- exemption, though another core may.
    stale: mut {string}
    --- The functions this host cannot enter, each with its missing
    --- requirement and the probe's reason. An entered function stays entered.
    unavailable: mut {string}
  end
  --- Returns what one share of the whole suite writes for the join of every share (COSMIC_TEST_UNENTERED,
  --- internal/ci/unentered.tl).
  share_list: function(index: integer, count: integer, tally: Tally): string

  --- Location of a C function's body: its [`key_of`], its file, its definition line (`first`), the line after its
  --- last line (`stop`, or nil for the end of the file), and the line of its first instruction (`instruction`), which
  --- lies outside the body if the compiler inlined another function there.
  record Span
    key: string
    path: string
    first: integer
    stop: integer?
    instruction: integer
  end
end

local read_only <const> = "the store's VFS is read-only: SQLite never writes, syncs, locks or sizes sectors through it"
local forwarded <const> = "passes to the base VFS a call SQLite never makes on the store's read-only database"
local sandbox_only <const> =
  "runs only in a sandboxed child that made a user namespace and mapped its ids, which a host refusing unprivileged ones never starts"
local sandbox_started <const> =
  "runs only in the parent of a sandboxed child that started, which a host refusing unprivileged user namespaces " ..
  "never starts"
local init_only <const> =
  "runs only as a sandbox's init, pid 1 of an unveiled child's pid namespace, which the core executes afresh with " ..
  "an empty environment, so with no directory to report its coverage to"
local maps_ids <const> =
  "runs only in a sandboxed child that made a user namespace: where unshare is refused it is never entered, though on a " ..
  "host that lets unshare(CLONE_NEWUSER) through and refuses the uid_map write (AppArmor's restriction) it is"

--- The C functions no test can enter, by [`key_of`], and why.
local exempt: {string: string} = {
  ["core/vfs.c:file_write"] = read_only,
  ["core/vfs.c:file_truncate"] = read_only,
  ["core/vfs.c:file_sync"] = read_only,
  ["core/vfs.c:file_lock"] = read_only,
  ["core/vfs.c:file_unlock"] = read_only,
  ["core/vfs.c:file_check_reserved"] = read_only,
  ["core/vfs.c:file_sector_size"] = read_only,
  ["core/sandbox_root.c:write_whole"] = maps_ids,
  ["core/sandbox_root.c:map_ids"] = maps_ids,
  ["core/sandbox_root.c:make_link"] = sandbox_only,
  ["core/sandbox_root.c:loopback_up"] = sandbox_only,
  ["core/sandbox_root.c:drop_capabilities"] = sandbox_only,
  ["core/sandbox_root.c:place_proc"] = sandbox_only,
  ["core/sandbox_root.c:build_root"] = sandbox_only,
  ["core/sandbox_root.c:raise_descriptor"] = sandbox_only,
  ["core/sandbox_root.c:start_init"] = sandbox_only,
  ["core/sandbox_root.c:start_program"] = sandbox_only,
  ["core/spawn.c:end_sandbox"] = sandbox_started,
  ["core/spawn.c:end_sandbox_init"] = sandbox_started,
  ["core/sandbox_root.c:cosmic_sandbox_init"] = init_only,
  ["core/sandbox_rules.c:cosmic_boot_layer_apply"] = "runs only at the boot of a cosmic child a policy holds, " ..
    "which no grant lets write its worker's coverage directory once it has; " ..
    "cosmic/child_policy_cosmic_test.tl's no-x test sees what it holds",
  ["core/sandbox_rules.c:cosmic_boot_seatbelt_apply"] = "runs only at the boot of a cosmic child a " ..
    "Seatbelt profile holds on macOS, which no grant lets write its worker's coverage directory once " ..
    "it has; cosmic/child_policy_cosmic_test.tl's no-x test sees what it holds",
  ["core/sandbox_root.c:descriptor_kind"] = init_only,
  -- mirrored_mode is inlined into make_mirrored on every core, so it has no entry of its own. The checked core keeps
  -- make_mirrored out of line.
  ["core/sandbox_root.c:make_mirrored"] = sandbox_only,
  ["core/syscalls.c:cosmic_mountinfo_local_flock"] = "a release core calls it only for a file on NFS, which no " ..
    "test's host has; the checked core's testing table reaches it (`mountinfo_local_flock`), and its run enters it",
  ["core/store.c:die_unreadable"] = "the store's own database cannot be read, and the process ends",
  ["core/vfs.c:vfs_delete"] = forwarded,
  ["core/vfs.c:vfs_access"] = forwarded,
  ["core/vfs.c:vfs_randomness"] = "SQLite seeds its randomness through the default VFS, never a wrapping one",
  ["core/vfs.c:vfs_sleep"] = forwarded,
  ["core/vfs.c:vfs_last_error"] = forwarded,
  ["core/promises.c:cosmic_no_x_apply"] = "runs only in a process a restriction holds with no `x` grant, which no " ..
    "grant lets write its worker's coverage directory once it has; cosmic/sandbox_restrict_test.tl sees what it " ..
    "refuses, and core/promises_test.tl runs the program it installs on every host",
}

--- The C functions no test can enter on a given host, keyed by uname(2) sysname and then by [`key_of`], with reasons.
--- Runs on other hosts still require them to be entered.
local exempt_on: {string: {string: string}} = {
  Linux = {},
  Darwin = {
    -- Every Linux core, including the checked core, uses static musl. Its printf measures each `%s` with the core's
    -- strnlen, so a Linux run enters strnlen.
    ["core/strnlen.c:strnlen"] = "libSystem's printf measures a `%s` with its own strnlen, never the core's, " ..
      "and no test need reach the core's; bin/zig build boot's strnlen " ..
      "check covers it",
    ["core/promises.c:cosmic_promises_apply"] = "Darwin has no seccomp: spawn_program refuses a start with " ..
      "promises, ENOSYS, before any child could install a filter; a Linux run enters it " ..
      "(core/promises_child_test.tl)",
  },
}

--- The host requirement without which a function's body cannot be
--- reached. Unlike an exemption, this keeps its obligation on every
--- host where the requirement is present or cannot be determined.
local prerequisites: {string: string} = {
  ["core/socket.c:reach_from"] = "unix_socket",
  ["core/store.c:cosmic_store_holds_descriptor"] = "path:/proc/thread-self/children",
  ["core/sandbox_rules.c:first_child"] = "path:/proc/thread-self/children",
  ["core/sandbox_rules.c:plan_limit"] = "path:/proc/thread-self/children",
  ["core/sandbox_rules.c:thread_count"] = "path:/proc/thread-self/children",
  ["core/sandbox_rules.c:unaccounted_descriptor"] = "path:/proc/thread-self/children",
  -- The CPU features core/vector.c's has_avx512_vnni and has_avx_vnni check before choosing each kernel, which
  -- cosmic/vector_storage_test.tl's kernel comparison then enters. An aarch64 core builds neither kernel.
  ["core/vector.c:dot_i8_avx512_vnni"] = "cpu:avx512_vnni+avx512f+avx512vl+xcr0_zmm",
  ["core/vector.c:dot_i8_avx_vnni"] = "cpu:avx_vnni+xcr0_ymm",
}

--- Returns a copy of each function's required host name so callers cannot change the obligations [`tally`] holds. The
--- runner probes them before workers start. The whole-tree check requires a CI leg to promise every name except
--- `cpu:` names, which no leg can promise ([`internal.build.host_names`]).
function c_functions.prerequisites(): mut {string: string}
  local out: mut {string: string} = {}
  for key, name in pairs(prerequisites) do
    out[key] = name
  end
  return out
end

--- Returns prerequisites known to be absent, mapped to their reasons. `promises` is the list the run holds its leg
--- to, nil or empty if the run holds it to nothing. No promised absence, refused name or failed probe can remove a
--- function's obligation.
function c_functions.unavailable(answers: {host_requires.Answer}, promises?: {string}): {string: string}
  local out: mut {string: string} = {}
  for _, answer in ipairs(answers) do
    if (answer.kind == "skipped" or answer.kind == "na") and
        (promises == nil or not host_names.promised(promises, answer.name)) then
      out[answer.name] = "requires " .. answer.name .. ": " .. answer.why
    end
  end
  return out
end

--- Returns the name used for `function` in `exempt` and in a failure.
local function key_of(fn: Coverage.Function): string
  return fn.path .. ":" .. fn.name
end

--- Returns true if `here`, one file's hits, contains a line from `first` up to but not including `stop` (or through
--- the end of the file if `stop` is nil).
local function hit_between(here: {integer: boolean}, first: integer, stop: integer?): boolean
  for line in pairs(here) do
    if line >= first and (stop == nil or line < stop) then return true end
  end
  return false
end

--- Returns the line after the end of the function beginning on `first` in `lines`, its file's source. The tree's C
--- layout closes a function with a `}` alone at the start of a line, or on its first line when that line opens and
--- closes it. Returns nil if no such line follows.
local function after_end(lines: {string}, first: integer): integer?
  local text = lines[first]
  if text ~= nil and text:match("^%S.*{.*}%s*$") ~= nil then return first + 1 end
  for at = first + 1, #lines do
    if assert(lines[at], "at is within lines"):match("^}") ~= nil then return at + 1 end
  end
  return nil
end

--- Returns the line where `name` is defined in `lines`, its file's source, or nil if not found. The tree's C layout
--- starts a definition at the start of a line and writes `name (`. A declaration that reaches `;` before `{` is only
--- a prototype.
local function definition(lines: {string}, name: string): integer?
  local spaced = " " .. name .. " ("
  local pointed = "*" .. name .. " ("
  for at, text in ipairs(lines) do
    if text:match("^[%a_]") ~= nil and
        (text:find(spaced, 1, true) ~= nil or text:find(pointed, 1, true) ~= nil) then
      for ahead = at, #lines do
        local rest = assert(lines[ahead], "ahead is within lines")
        if rest:find("{", 1, true) ~= nil then return at end
        if rest:match(";%s*$") ~= nil then break end
      end
    end
  end
  return nil
end

--- Returns the text of each C file listed in `functions`, read under `root` and keyed by path. Any file that cannot
--- be read is omitted. Read these files as a run starts: a hit's line comes from the source the core was built from,
--- and a file edited while the tests run has its functions at different lines.
function c_functions.texts(root: string, functions: {Coverage.Function}): {string: string}
  local texts: mut {string: string} = {}
  for _, fn in ipairs(functions) do
    if texts[fn.path] == nil and fn.path:match("%.c$") ~= nil then
      local text, _ = Fs.read(root .. "/" .. fn.path)
      if text ~= nil then texts[fn.path] = text end
    end
  end
  return texts
end

--- Returns the lines of each file in `texts` ([`c_functions.texts`]), keyed by path.
function c_functions.sources(texts: {string: string}): {string: {string}}
  local sources: mut {string: {string}} = {}
  for path, text in pairs(texts) do
    local lines: mut {string} = {}
    for line in String.lines(text) do
      lines[#lines + 1] = line
    end
    sources[path] = lines
  end
  return sources
end

--- Returns the span of each C function in `functions` using `sources` (see [`tally`] for what `sources` holds). A
--- function is entered when a hit lands anywhere in its span.
function c_functions.spans(functions: {Coverage.Function}, sources?: {string: {string}}): {c_functions.Span}
  local starts: mut {string: mut {integer}} = {}
  for _, fn in ipairs(functions) do
    local lines = starts[fn.path] or {}
    starts[fn.path] = lines
    lines[#lines + 1] = fn.line
  end
  for _, lines in pairs(starts) do
    table.sort(lines)
  end
  local out: mut {c_functions.Span} = {}
  for _, fn in ipairs(functions) do
    if fn.path:match("%.c$") ~= nil then
      local source = if sources ~= nil then sources[fn.path] else nil end
      local first = fn.line
      local stop: integer? = nil
      if source ~= nil then
        first = definition(source, fn.name) or fn.line
        stop = after_end(source, first)
      else
        for _, line in ipairs((assert(starts[fn.path], "every function's file has its starts"))) do
          if line > fn.line then
            stop = line
            break
          end
        end
      end
      out[#out + 1] = { key = key_of(fn), path = fn.path, first = first, stop = stop, instruction = fn.line }
    end
  end
  return out
end

--- Measures `hits`, a run's hits, against `functions`, every C function of the core. A function is entered when a hit
--- lands anywhere in its body. When the compiler inlines a call, the body runs without the function's own first
--- block, so checking only its first line would miss it.
---
--- `sources` holds each file's lines by path to locate where a body begins and ends: from its definition, found by
--- name, through its closing brace. The line `functions` gives is where the function's first instruction came from,
--- which belongs to a helper when that helper was inlined at the top of the function. Without a file's source, a body
--- runs from that line up to the next function's line. That overreaches when the following function was inlined
--- everywhere and is not in `functions` at all.
---
--- `sysname`, the host's uname(2) sysname, adds that host's exemptions (`exempt_on`) to those every host shares.
--- `unavailable` holds only prerequisites actually found absent, with their reasons: never an unknown result or a
--- prerequisite the run's leg promised.
---
--- `lines` holds every line a hit can land on ([`Coverage.native_lines`]). A function with none of them in its body
--- is entered when the line `functions` gives is hit. Without `lines`, such a function is never entered.
function c_functions.tally(functions: {Coverage.Function}, hits: Coverage.Hits,
                           sources?: {string: {string}}, sysname?: string,
                           unavailable?: {string: string}, lines?: Coverage.Hits): c_functions.Tally
  local here_exempt = (if sysname ~= nil then exempt_on[sysname] else nil end) or {}
  local function exempts(key: string): boolean
    return exempt[key] ~= nil or here_exempt[key] ~= nil
  end
  local entered: mut {string: boolean} = {}
  for _, span in ipairs(c_functions.spans(functions, sources)) do
    local here = hits[span.path] or {}
    local can_hit = if lines ~= nil then lines[span.path] else nil end
    local is_entered = hit_between(here, span.first, span.stop)
    if can_hit ~= nil and not hit_between(can_hit, span.first, span.stop) then
      is_entered = here[span.instruction] == true
    end
    entered[span.key] = entered[span.key] == true or is_entered
  end
  local keys: mut {string} = {}
  for key in pairs(entered) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  local tally: c_functions.Tally = { unentered = {}, entered = 0, exempted = 0,
    total = #keys, stale = {}, unavailable = {} }
  for _, key in ipairs(keys) do
    local prerequisite = prerequisites[key]
    local absent = if prerequisite ~= nil and unavailable ~= nil then unavailable[prerequisite] else nil end
    if entered[key] == true then
      tally.entered = tally.entered + 1
      if exempts(key) then
        tally.stale[#tally.stale + 1] = key
      end
    elseif exempts(key) then
      tally.exempted = tally.exempted + 1
    elseif absent ~= nil then
      tally.unavailable[#tally.unavailable + 1] = key .. ": " .. absent
    else
      tally.unentered[#tally.unentered + 1] = key
    end
  end
  return tally
end

--- Returns the list that share `index` of `count` writes for `tally`: a `shard I/N` header line, followed by each
--- unentered, non-exempt function on its own line. A function that appears in every share's list was not entered by
--- any test in the whole suite, and joining the shares fails for it.
function c_functions.share_list(index: integer, count: integer, tally: c_functions.Tally): string
  local lines: mut {string} = { string.format("shard %d/%d", index, count) }
  for _, key in ipairs(tally.unentered) do
    lines[#lines + 1] = key
  end
  return table.concat(lines, "\n") .. "\n"
end

return c_functions
