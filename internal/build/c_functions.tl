--- Every C function of the core that a test must enter: each one
--- [`Coverage.native_functions`] names in a `core/*.c` file. Every core
--- cosmic ships and tests with observes its own C, so a whole test run of
--- cosmic's own tree -- locally, on the release core, and in CI, on the
--- sanitized one too -- fails for any function no test enters, in its own
--- process or in one it starts (see [`Coverage.children`]), unless `exempt`
--- names it with the reason no test can, or `exempt_on` does for the
--- host the run is on. A function whose named prerequisite the runner
--- found absent is reported unavailable on that host alone.
---
--- A header's `static inline` helper is left out: every file that uses it
--- compiles its own copy and inlines it where it is small, so whether one
--- remaining copy's first line runs says nothing about the tests.

local Coverage = require("cosmic.coverage")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local host_names = require("internal.build.host_names")
local type host_requires = require("internal.build.host_requires")

local record c_functions
  --- How a run's hits measure up against every C function.
  record Tally
    --- The functions no test entered and none exempts, by [`key_of`], sorted.
    unentered: mut {string}
    --- How many were entered.
    mut entered: integer
    --- How many are exempt and were not entered.
    mut exempted: integer
    --- How many functions there are.
    total: integer
    --- The exempt functions a test entered after all, by [`key_of`], sorted:
    --- this core no longer needs their exemption, though another may.
    stale: mut {string}
    --- The functions this host cannot enter, each with its missing
    --- requirement and the probe's reason. An entered function stays entered.
    unavailable: mut {string}
  end
  --- What a share of the whole suite writes for the join of every share
  --- (COSMIC_TEST_UNENTERED, ci/unentered.tl).
  share_list: function(index: integer, count: integer, tally: Tally): string

  --- Where one C function's body is: its [`key_of`], its file, the line it
  --- is defined on (`first`) and the line after its last (`stop`, nil for the
  --- end of the file).
  record Span
    key: string
    path: string
    first: integer
    stop: integer?
  end
end

--- Why a function of core/spawn.c that removes an unmapped child's root
--- is entered by the checked core's run alone.
local unmapped_only <const> = "a release core calls it " ..
  "only for an unmapped child, which root of a user namespace that gave CAP_SETFCAP up starts, or for a start that " ..
  "finds no room to record its init; the checked core's fault points map_root and spawn_pair_room reach it " ..
  "(core/spawn_unmapped_root_checked_test.tl), and its run enters it"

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
  ["core/spawn.c:end_sandbox_init"] = sandbox_started,
  ["core/sandbox_root.c:cosmic_sandbox_init"] = init_only,
  ["core/sandbox_rules.c:cosmic_boot_layer_apply"] = "runs only at the boot of a cosmic child a policy holds, " ..
    "which no grant lets write its worker's coverage directory once it has; " ..
    "cosmic/child_policy_cosmic_test.tl's no-x test sees what it holds",
  ["core/sandbox_rules.c:cosmic_boot_seatbelt_apply"] = "runs only at the boot of a cosmic child a " ..
    "Seatbelt profile holds on macOS, which no grant lets write its worker's coverage directory once " ..
    "it has; cosmic/child_policy_cosmic_test.tl's no-x test sees what it holds",
  ["core/sandbox_root.c:descriptor_kind"] = init_only,
  -- mirrored_mode is inlined into it on every core, so has no entry of
  -- its own; the checked core keeps this one out of line.
  ["core/sandbox_root.c:make_mirrored"] = sandbox_only,
  ["core/syscalls.c:cosmic_mountinfo_local_flock"] = "a release core calls it only for a file on NFS, which no " ..
    "test's host has; the checked core's testing table reaches it (`mountinfo_local_flock`), and its run enters it",
  ["core/spawn.c:end_sandbox"] = unmapped_only,
  ["core/spawn.c:hoist"] = unmapped_only,
  ["core/spawn.c:keep_root"] = unmapped_only,
  ["core/spawn.c:listing"] = unmapped_only,
  ["core/spawn.c:leave_root"] = unmapped_only,
  ["core/spawn.c:may_step"] = unmapped_only,
  ["core/spawn.c:open_to_empty"] = unmapped_only,
  ["core/spawn.c:refused_root"] = unmapped_only,
  ["core/spawn.c:remove_directory"] = unmapped_only,
  ["core/spawn.c:remove_root"] = unmapped_only,
  ["core/spawn.c:remove_top"] = unmapped_only,
  ["core/store.c:die_unreadable"] = "the store's own database cannot be read, and the process ends",
  ["core/vfs.c:vfs_delete"] = forwarded,
  ["core/vfs.c:vfs_access"] = forwarded,
  ["core/vfs.c:vfs_randomness"] = "SQLite seeds its randomness through the default VFS, never a wrapping one",
  ["core/vfs.c:vfs_sleep"] = forwarded,
  ["core/vfs.c:vfs_last_error"] = forwarded,
  ["core/promises.c:cosmic_no_x_apply"] = "runs only in a process a restriction holds with no `x` grant, which no " ..
    "grant lets write its worker's coverage directory once it has; cosmic/sandbox_restrict_test.tl sees what it " ..
    "refuses, and core/promises_test.tl runs the program it installs on every host",
  ["core/compress.c:bz_internal_error"] =
    "libbzip2 calls it only when one of its own internal assertions fails, which no input reaches",
}

--- The C functions no test can enter on one kind of host, by its
--- uname(2) sysname and then by [`key_of`], and why: another host's run
--- still holds them to being entered.
local exempt_on: {string: {string: string}} = {
  Linux = {},
  Darwin = {
    -- Every Linux core, the checked one too, is static musl, whose printf
    -- measures each `%s` with the core's strnlen, so a Linux run holds it.
    ["core/strnlen.c:strnlen"] = "libSystem's printf measures a `%s` with its own strnlen, never the core's, " ..
      "leaving the core's to c-ares's ares_strnlen, which no test need reach; bin/zig build boot's strnlen " ..
      "check covers it",
    ["core/promises.c:cosmic_promises_apply"] = "Darwin has no seccomp: spawn_program refuses a start with " ..
      "promises, ENOSYS, before any child could install a filter; a Linux run enters it " ..
      "(core/promises_child_test.tl)",
    ["core/spawn.c:resolve_root"] = "runs only for an unveiled or offline start, which spawn refuses " ..
      "off Linux, ENOSYS, before it; a Linux run enters it (cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:compare_names"] = "resolve_root's host_links sorts by it, and resolve_root runs only for " ..
      "an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:compare_placed_names"] = "resolve_root's settle_names sorts by it, and resolve_root runs only for " ..
      "an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:first_from"] = "resolve_root's host_links calls it, and resolve_root runs only for " ..
      "an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:placed_at"] = "resolve_root's settle_names calls it, and resolve_root runs only for " ..
      "an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:shows"] = "resolve_root's settle_names calls it, and resolve_root runs only for " ..
      "an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:shown_by"] = "resolve_root's settle_names calls it, and resolve_root runs only for " ..
      "an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:compare_placed"] = "resolve_root's resolve_unveiled sorts by it, and resolve_root runs only " ..
      "for an unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(cosmic/child_policy_isolate_test.tl)",
    ["core/spawn.c:add_link"] = "resolve_root's host_links calls it, and resolve_root runs only for an " ..
      "unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(core/syscalls_tool_test.tl)",
    ["core/spawn.c:compare_links"] = "resolve_root's host_links sorts by it, and resolve_root runs only for an " ..
      "unveiled or offline start, which spawn refuses off Linux, ENOSYS, before it; a Linux run enters it " ..
      "(core/syscalls_tool_test.tl)",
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
  -- What core/vector.c's has_avx512_vnni and has_avx_vnni ask before they
  -- choose each kernel, which cosmic/vector_storage_test.tl's kernel
  -- comparison then enters; an aarch64 core builds neither.
  ["core/vector.c:dot_i8_avx512_vnni"] = "cpu:avx512_vnni+avx512f+avx512vl+xcr0_zmm",
  ["core/vector.c:dot_i8_avx_vnni"] = "cpu:avx_vnni+xcr0_ymm",
}

--- Each function's required host name, copied so a caller cannot change
--- the obligations [`tally`] holds. The runner probes them before workers
--- start, and the whole-tree check requires a CI leg to promise each but
--- a `cpu:` name, which no leg can promise ([`internal.build.host_names`]).
function c_functions.prerequisites(): mut {string: string}
  local out: mut {string: string} = {}
  for key, name in pairs(prerequisites) do
    out[key] = name
  end
  return out
end

--- Known absent prerequisites, with their reasons. `promises` is the
--- list the run holds its leg to, nil or none for a run that holds it to
--- nothing: no promised absence, refused name or failed probe can remove a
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

--- How `function` is named in `exempt` and in a failure.
local function key_of(fn: Coverage.Function): string
  return fn.path .. ":" .. fn.name
end

--- Whether `here`, one file's hits, holds a line from `first` up to but
--- not including `stop` (nil for the end of the file).
local function hit_between(here: {integer: boolean}, first: integer, stop: integer?): boolean
  for line in pairs(here) do
    if line >= first and (stop == nil or line < stop) then return true end
  end
  return false
end

--- The line after the one a function beginning on `first` ends on, in
--- `lines`, its file's source: the tree's C layout closes a function
--- with a `}` alone at the start of a line, or on its first line when
--- that line opens and closes it. Nil when no such line follows.
local function after_end(lines: {string}, first: integer): integer?
  local text = lines[first]
  if text ~= nil and text:match("^%S.*{.*}%s*$") ~= nil then return first + 1 end
  for at = first + 1, #lines do
    if assert(lines[at], "at is within lines"):match("^}") ~= nil then return at + 1 end
  end
  return nil
end

--- The line `name` is defined on in `lines`, its file's source, or nil:
--- the tree's C layout starts a definition at the start of a line and
--- writes `name (`, and a declaration that reaches `;` before `{` is only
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

--- The lines of each C file `functions` names, read under `root`, by
--- path; a file that cannot be read is left out.
function c_functions.sources(root: string, functions: {Coverage.Function}): {string: {string}}
  local sources: mut {string: {string}} = {}
  for _, fn in ipairs(functions) do
    if sources[fn.path] == nil and fn.path:match("%.c$") ~= nil then
      local text, _ = Fs.read(root .. "/" .. fn.path)
      if text ~= nil then
        local lines: mut {string} = {}
        for line in String.lines(text) do
          lines[#lines + 1] = line
        end
        sources[fn.path] = lines
      end
    end
  end
  return sources
end

--- Where each C function of `functions` is, in `sources` (see [`tally`]
--- for what they hold): a function is entered when a hit lands anywhere in
--- its span.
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
      out[#out + 1] = { key = key_of(fn), path = fn.path, first = first, stop = stop }
    end
  end
  return out
end

--- Measures `hits`, a run's hits, against `functions`, every C function
--- of the core. A function was entered when a hit lands anywhere in its
--- body: where the compiler inlines a call, the body runs without the
--- function's own first block, so its first line alone would miss it.
---
--- `sources` holds each file's lines, by path, which say where a body
--- begins and ends: its definition, found by name, through its closing
--- brace. The line `functions` gives is where the function's first
--- instruction came from, which is a helper's when the helper was
--- inlined at the top of it. Without a file's source, a body is taken to
--- run from that line up to the next function's, which overreaches when
--- the function after it was inlined everywhere and so is not among
--- `functions` at all.
---
--- `sysname`, the host's uname(2) sysname, adds that host's own
--- exemptions (`exempt_on`) to those every host shares.
--- `unavailable` holds only prerequisites actually found absent, with
--- their reasons: never an unknown result or one the run's leg promised.
function c_functions.tally(functions: {Coverage.Function}, hits: Coverage.Hits,
                           sources?: {string: {string}}, sysname?: string,
                           unavailable?: {string: string}): c_functions.Tally
  local here_exempt = (if sysname ~= nil then exempt_on[sysname] else nil end) or {}
  local function exempts(key: string): boolean
    return exempt[key] ~= nil or here_exempt[key] ~= nil
  end
  local entered: mut {string: boolean} = {}
  for _, span in ipairs(c_functions.spans(functions, sources)) do
    local here = hits[span.path]
    entered[span.key] = entered[span.key] == true or
      (here ~= nil and hit_between(here, span.first, span.stop))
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

--- The list share `index` of `count` writes of `tally`: a line `shard
--- I/N`, then each function its tests did not enter and none exempts, a
--- line each. A function in every share's list is one no test of the
--- whole suite entered, which the join of every share fails for.
function c_functions.share_list(index: integer, count: integer, tally: c_functions.Tally): string
  local lines: mut {string} = { string.format("shard %d/%d", index, count) }
  for _, key in ipairs(tally.unentered) do
    lines[#lines + 1] = key
  end
  return table.concat(lines, "\n") .. "\n"
end

return c_functions
