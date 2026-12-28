--- `cosmic profile` reads profiles written by `cosmic --profile <dir>` (core/profile.h: one file per process,
--- `<dir>/<pid>.prof`) and prints where time went. It can report spans, functions (by self time or stack time),
--- lines, processes, or folded stacks for a flame graph tool. It only reads.
---
--- [`verb.read`] parses one file into a [`verb.Process`], and [`verb.report`] combines processes and prints the
--- report. An empty file means a signal killed the process before it wrote anything. It is counted and skipped. A
--- non-profile file in a directory (cut short or torn by another writer) is also counted and skipped with an error
--- naming it, so the rest of the run still reports. A file passed directly on the command line must be a valid
--- profile.
---
--- Like `cosmic json`, it prints no summary. Standard output is the report. Exit codes:
--- - 0: ok.
--- - 2: invalid command line.
--- - 5: unreadable file, direct file argument that is not a profile, no profiles left, or a failed write.
---
--- Errors go to standard error as `cosmic: profile: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.profile")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local bare = require("internal.build.bare")
local plural = require("internal.build.plural")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic profile` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec

  --- One `sample` line: the frames from outermost (open spans first, each `[name]`), the innermost Lua line, and the
  --- microseconds it represents.
  record Sample
    mut frames: {string}
    mut line: string
    us: integer
  end

  --- One `span` line: the path of names (`[outer];[inner]`), the number of closed spans on that path, their wall and
  --- CPU nanoseconds, and the peak Lua heap in KB when a span closed. The heap count includes Lua objects plus the
  --- buffers and external strings that `collectgarbage("count")` leaves out ([`sys.memory_census`]'s `allocated`).
  record Span
    path: string
    count: integer
    wall_ns: integer
    cpu_ns: integer
    heap_kb: integer
  end

  --- What one process's profile holds.
  record Process
    --- The base name of the file it was read from (`-` for standard input). Distinguishes sandboxed workers that
    --- share pid 2.
    name: string
    pid: integer
    parent: integer
    clock: string
    hz: integer
    command: string
    wall_ns: integer
    cpu_ns: integer
    sampled_us: integer
    dropped_us: integer
    other_us: integer
    peak_rss_kb: integer
    spans: {Span}
    samples: {Sample}
  end

  --- What a report prints: one list (`by`), all of them (nil), or folded stacks.
  --- The one list `--by` asks for.
  enum By
    "function"
    "stack"
    "line"
    "span"
    "process"
    "require"
  end

  record Options
    by?: By
    top: integer
    folded: boolean
    --- Whether the spans list a row for each process under each span.
    per_process?: boolean
    --- The processes of an older run. The spans list compares each span's time with theirs.
    against?: {Process}
    --- What places a chunk numbered by instruction: [`Io.chunk`].
    chunk?: function(name: string): string?
    --- How many non-profile files in the read directories were skipped.
    skipped?: integer
  end

  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- Reads a file whole, "-" being standard input: [`Flags.read`].
    read: function(path: string): string?, string
    --- Returns the sorted names in a directory, or nil when the path is not a directory.
    list: function(path: string): {string}?
    --- Returns the bytecode (with line information) for module `name` from the working directory's build (its
    --- projection's `modules`), used to map frames and lines of a chunk numbered by instruction. Returns nil if
    --- unavailable.
    chunk?: function(name: string): string?
  end
end

--- Each `--by` word as its list.
local BYS <const>: {string: verb.By} = {
  ["function"] = "function", stack = "stack", line = "line", span = "span", process = "process", require = "require",
}

--- `text` as a whole number, or nil.
local function whole(text: string?): integer?
  if text == nil then return nil end
  return math.tointeger(tonumber(text))
end

--- Parses profile `text` into a process, or returns nil and an error message using `name`.
function verb.read(text: string, name: string): verb.Process?, string
  if text:sub(1, 17) ~= "cosmic-profile 1\n" then
    return nil, name .. ": not a profile (no `cosmic-profile 1` line first)"
  end
  local pid, parent, hz, wall_ns, cpu_ns, sampled_us, dropped_us, other_us = 0, 0, 0, 0, 0, 0, 0, 0
  local peak_rss_kb = 0
  local clock, command = "cpu", ""
  local spans: mut {verb.Span} = {}
  local samples: mut {verb.Sample} = {}
  local seen_process = false
  for line in text:gmatch("[^\n]+") do
    local word = line:match("^(%S+)")
    if word == "process" then
      local p, up, c, rate = line:match("^process (%d+) parent (%d+) clock (%a+) hz (%d+)$")
      if p == nil then return nil, name .. ": unreadable process line: " .. line end
      pid, parent, clock, hz = whole(p) or 0, whole(up) or 0, c or "cpu", whole(rate) or 0
      seen_process = true
    elseif word == "command" then
      command = line:sub(9)
    elseif word == "total" then
      local wall, cpu, sampled, dropped, other, rss = line:match(
        "^total wall_ns (%d+) cpu_ns (%d+) sampled_us (%d+) dropped_us (%d+) other_us (%d+) peak_rss_kb (%d+)$")
      if wall == nil then return nil, name .. ": unreadable total line: " .. line end
      wall_ns, cpu_ns, sampled_us = whole(wall) or 0, whole(cpu) or 0, whole(sampled) or 0
      dropped_us, other_us, peak_rss_kb = whole(dropped) or 0, whole(other) or 0, whole(rss) or 0
    elseif word == "span" then
      local path, count, wall, cpu, heap = line:match("^span (%S+) (%d+) (%d+) (%d+) (%d+)$")
      if path == nil then return nil, name .. ": unreadable span line: " .. line end
      spans[#spans + 1] = { path = path, count = whole(count) or 0, wall_ns = whole(wall) or 0,
        cpu_ns = whole(cpu) or 0, heap_kb = whole(heap) or 0 }
    elseif word == "sample" then
      local stack, at, us = line:match("^sample (%S+) (%S+) (%d+)$")
      if stack == nil or at == nil then
        return nil, name .. ": unreadable sample line: " .. line
      end
      local frames: mut {string} = {}
      -- A sample with no frame at all writes `-` in their place.
      if stack ~= "-" then
        for frame in stack:gmatch("[^;]+") do
          frames[#frames + 1] = frame
        end
      end
      samples[#samples + 1] = { frames = frames, line = at, us = whole(us) or 0 }
    end
  end
  if not seen_process then return nil, name .. ": not a profile (no process line)" end
  return { pid = pid, parent = parent, clock = clock, hz = hz, command = command, wall_ns = wall_ns,
    cpu_ns = cpu_ns, sampled_us = sampled_us, dropped_us = dropped_us, other_us = other_us,
    peak_rss_kb = peak_rss_kb, spans = spans, samples = samples, name = name:match("([^/]+)$") or name }, ""
end

--- Milliseconds of `ns` nanoseconds, as text.
local function ms_of_ns(ns: integer): string
  return ("%.1f ms"):format(ns / 1000000)
end

--- Milliseconds of `us` microseconds, as text.
local function ms_of_us(us: integer): string
  return ("%.1f ms"):format(us / 1000)
end

--- What a sample with no frame is charged to.
local NO_FRAME <const> = "(no frame)"

--- Whether a frame is a span's (`[name]`) and not a function's.
local function is_span(frame: string): boolean
  return frame:sub(1, 1) == "["
end

--- Source locations for the frames and lines of a module whose chunk is numbered by instruction.
local record Places
  --- The source line of each instruction, by its ordinal ([`LuaTail.instruction_lines`]).
  lines: {integer}
  --- The line each function is defined on, by the instructions before its first ([`LuaTail.defined_lines`]).
  defines: {integer:integer}
end

--- A frame or line number past this is an instruction ordinal in a chunk numbered by instruction, which holds no line
--- information (a store's pure import). Matches `ordinal_base` in internal/build/lua_tail.tl and core/profile.c.
local ORDINAL_BASE <const> = 1 << 24

--- Replaces each instruction-numbered frame (`name@module:defined`) and line (`module:line`) in `samples` with its
--- source line, read through `chunk`. A frame or line it cannot place uses the instruction ordinal `module:#k`, never
--- the number past [`ORDINAL_BASE`]. Changes `samples` in place.
local function place(samples: {verb.Sample}, chunk?: function(name: string): string?)
  local known: mut {string: Places | boolean} = {}
  local function places_of(module: string): Places?
    local had = known[module]
    if had is Places then return had end
    if had ~= nil then return nil end
    known[module] = false
    if chunk == nil then return nil end
    local bytecode = chunk(module)
    if bytecode == nil then return nil end
    local lua_tail = require("internal.build.lua_tail")
    local lines, _ = lua_tail.instruction_lines(bytecode, module)
    local defines, _ = lua_tail.defined_lines(bytecode, module)
    if lines == nil or defines == nil then return nil end
    local made: Places = { lines = lines, defines = defines }
    known[module] = made
    return made
  end
  --- Returns `text` (`head:number`) with its instruction number placed, or `text` unchanged if the number is already
  --- a source line.
  local function placed(text: string, defining: boolean): string
    local head, module, number = text:match("^(.-)([^@]*):(%d+)$")
    if head == nil or module == nil or number == nil then return text end
    local n = math.tointeger(tonumber(number)) or 0
    if n <= ORDINAL_BASE then return text end
    local k = n - ORDINAL_BASE
    local places = places_of(module)
    local line = if places == nil then nil elseif defining then places.defines[k] else places.lines[k] end
    if line == nil then return ("%s%s:#%d"):format(head, module, k) end
    return ("%s%s:%d"):format(head, module, line)
  end
  for _, s in ipairs(samples) do
    local frames: mut {string} = {}
    for n, frame in ipairs(s.frames) do
      frames[n] = if is_span(frame) then frame else placed(frame, true) end
    end
    s.frames = frames
    s.line = placed(s.line, false)
  end
end

--- Returns the `top` names from `weights`, sorted by weight descending then by name. Formats them as lines under
--- `label`, each with its share of `total` microseconds.
local function ranked(weights: {string: integer}, label: string, total: integer, top: integer): {string}
  local names: mut {string} = {}
  for name in pairs(weights) do
    names[#names + 1] = name
  end
  table.sort(names, function(a: string, b: string): boolean
    local x, y = weights[a] or 0, weights[b] or 0
    if x ~= y then return x > y end
    return a < b
  end)
  local out: mut {string} = { ("%s, of %s sampled:"):format(label, ms_of_us(total)) }
  for n = 1, math.min(top, #names) do
    local name = names[n]!
    local us = weights[name] or 0
    out[#out + 1] = ("%6.2f%% %12s  %s"):format((100 * us) / math.max(total, 1), ms_of_us(us), name)
  end
  return out
end

--- Returns the module that a span path's own span loaded (`...;[require:cosmic.json]` is cosmic.json), or nil for any
--- other span.
local function module_of(path: string): string?
  return path:match("%[require:([^%]]+)%]$")
end

--- Returns the set of modules `processes` loaded from the store, from each `[require:<module>]` span.
function verb.loaded(processes: {verb.Process}): {string: boolean}
  local out: mut {string: boolean} = {}
  for _, p in ipairs(processes) do
    for _, s in ipairs(p.spans) do
      local module = module_of(s.path)
      if module ~= nil then out[module] = true end
    end
  end
  return out
end

--- Returns the lines of the modules list: each module `processes` loaded, ordered by most wall time, including what
--- it required.
local function require_lines(processes: {verb.Process}, top: integer): {string}
  local wall: mut {string: integer} = {}
  local cpu: mut {string: integer} = {}
  local names: mut {string} = {}
  for _, p in ipairs(processes) do
    for _, s in ipairs(p.spans) do
      local module = module_of(s.path)
      if module ~= nil then
        if wall[module] == nil then names[#names + 1] = module end
        wall[module] = (wall[module] or 0) + s.wall_ns
        cpu[module] = (cpu[module] or 0) + s.cpu_ns
      end
    end
  end
  table.sort(names, function(a: string, b: string): boolean
    local x, y = wall[a] or 0, wall[b] or 0
    if x ~= y then return x > y end
    return a < b
  end)
  local out: mut {string} = { ("modules loaded (%d; wall, cpu, with what each required):"):format(#names) }
  for n = 1, math.min(top, #names) do
    local name = names[n]!
    out[#out + 1] = ("  %12s  %12s  %s"):format(ms_of_ns(wall[name] or 0), ms_of_ns(cpu[name] or 0), name)
  end
  return out
end

--- Returns the spans of `processes` summed by path, with paths in order of first appearance. Omits module loads
--- (`[require:<module>]`) unless `requires` is true.
local function span_totals(processes: {verb.Process}, requires: boolean): {string}, {string: verb.Span}
  local order: mut {string} = {}
  local totals: mut {string: verb.Span} = {}
  for _, p in ipairs(processes) do
    for _, s in ipairs(p.spans) do
      local t = totals[s.path]
      if not requires and module_of(s.path) ~= nil then
        -- A module's load, which `--by require` lists.
      elseif t == nil then
        order[#order + 1] = s.path
        totals[s.path] = { path = s.path, count = s.count, wall_ns = s.wall_ns, cpu_ns = s.cpu_ns,
          heap_kb = s.heap_kb }
      else
        totals[s.path] = { path = s.path, count = t.count + s.count, wall_ns = t.wall_ns + s.wall_ns,
          cpu_ns = t.cpu_ns + s.cpu_ns, heap_kb = math.max(t.heap_kb, s.heap_kb) }
      end
    end
  end
  return order, totals
end

--- Returns span paths from `order` sorted so each stands under its parent. A parent's path is a prefix of its
--- children's, so sorting by when each prefix is first seen keeps children under their parent. A parent with no line
--- of its own (a fork's child's file) is numbered where it first appears.
local function tree_order(order: {string}): {string}
  local first: mut {string: integer} = {}
  local seen = 0
  for _, path in ipairs(order) do
    local prefix = ""
    for name in path:gmatch("[^;]+") do
      prefix = if prefix == "" then name else prefix .. ";" .. name end
      if first[prefix] == nil then
        seen = seen + 1
        first[prefix] = seen
      end
    end
  end
  local keys: mut {string: {integer}} = {}
  for _, path in ipairs(order) do
    local k: mut {integer} = {}
    local prefix = ""
    for name in path:gmatch("[^;]+") do
      prefix = if prefix == "" then name else prefix .. ";" .. name end
      k[#k + 1] = first[prefix] or 0
    end
    keys[path] = k
  end
  local sorted: mut {string} = {}
  for _, path in ipairs(order) do
    sorted[#sorted + 1] = path
  end
  table.sort(sorted, function(a: string, b: string): boolean
    local x, y = keys[a] or {}, keys[b] or {}
    for n = 1, math.max(#x, #y) do
      local i, j = x[n] or -1, y[n] or -1
      if i ~= j then return i < j end
    end
    return false
  end)
  return sorted
end

--- Returns the indented name for a span's path on its row.
local function span_label(path: string): string
  local _, depth = path:gsub(";", "")
  return ("  "):rep(depth + 1) .. (path:match("([^;]+)$") or path)
end

--- Returns the row label for a process: its file and its command without the program path, cut to 70 bytes. A
--- sandboxed worker's program path is a sealed file's.
local function process_label(p: verb.Process): string
  local words = p.command:match("^%S+%s+(.*)$") or p.command
  local command = if #words > 70 then words:sub(1, 67) .. "..." else words end
  return p.name .. "  " .. command
end

--- Returns the change from `old` to `new` nanoseconds, such as `+12.5%`, or `new` when the old run had none.
local function change(old: integer, new: integer): string
  if old == 0 then return if new == 0 then "same" else "new" end end
  return ("%+.1f%%"):format((100 * (new - old)) / old)
end

--- One process's row under a span, by its CPU time.
local record Row
  cpu_ns: integer
  text: string
end

--- Returns the rows of the spans list, with each span under its enclosing span. With `per_process`, adds a row under
--- each span for every process that closed one. With `against`, shows each span's wall and CPU time beside the older
--- run's.
local function span_lines(processes: {verb.Process}, requires: boolean, per_process?: boolean,
                          against?: {verb.Process}): {string}
  local listed, totals = span_totals(processes, requires)
  local order: mut {string} = {}
  for _, path in ipairs(listed) do
    order[#order + 1] = path
  end
  local old_totals: {string: verb.Span} = {}
  if against ~= nil then
    local old_order: {string}
    old_order, old_totals = span_totals(against, requires)
    -- Also lists spans present only in the older run, with zero time.
    for _, path in ipairs(old_order) do
      if totals[path] == nil then order[#order + 1] = path end
    end
  end
  if #order == 0 then return { "spans: none (the run marked no Clock.span or Clock.phase)" } end
  local out: mut {string} = {}
  if against ~= nil then
    out[1] = "spans against the older run (wall then -> now, change; cpu then -> now, change):"
    for _, path in ipairs(tree_order(order)) do
      local t = totals[path] or { path = path, count = 0, wall_ns = 0, cpu_ns = 0, heap_kb = 0 }
      local o = old_totals[path] or { path = path, count = 0, wall_ns = 0, cpu_ns = 0, heap_kb = 0 }
      out[#out + 1] = ("%s  %s -> %s  %s;  %s -> %s  %s"):format(span_label(path), ms_of_ns(o.wall_ns),
        ms_of_ns(t.wall_ns), change(o.wall_ns, t.wall_ns), ms_of_ns(o.cpu_ns), ms_of_ns(t.cpu_ns),
        change(o.cpu_ns, t.cpu_ns))
    end
    return out
  end
  out[1] = "spans (count, wall, cpu, most heap at a close):"
  for _, path in ipairs(tree_order(order)) do
    local t = assert(totals[path])
    out[#out + 1] = ("%s  %d  %s  %s  %s"):format(span_label(path), t.count,
      ms_of_ns(t.wall_ns), ms_of_ns(t.cpu_ns), ("%.1f MB"):format(t.heap_kb / 1024))
    if per_process == true then
      local _, depth = path:gsub(";", "")
      local rows: mut {Row} = {}
      for _, p in ipairs(processes) do
        local count, wall, cpu = 0, 0, 0
        for _, s in ipairs(p.spans) do
          if s.path == path then
            count, wall, cpu = count + s.count, wall + s.wall_ns, cpu + s.cpu_ns
          end
        end
        if count > 0 then
          rows[#rows + 1] = { cpu_ns = cpu, text = ("%s| %d  %s  %s  %s"):format(("  "):rep(depth + 2), count,
            ms_of_ns(wall), ms_of_ns(cpu), process_label(p)) }
        end
      end
      table.sort(rows, function(a: Row, b: Row): boolean return a.cpu_ns > b.cpu_ns end)
      for _, row in ipairs(rows) do
        out[#out + 1] = row.text
      end
    end
  end
  return out
end

--- Returns the lines of the processes list, sorted by highest CPU time first.
local function process_lines(processes: {verb.Process}, top: integer): {string}
  local sorted: mut {verb.Process} = {}
  for _, p in ipairs(processes) do
    sorted[#sorted + 1] = p
  end
  table.sort(sorted, function(a: verb.Process, b: verb.Process): boolean
    if a.cpu_ns ~= b.cpu_ns then return a.cpu_ns > b.cpu_ns end
    return a.pid < b.pid
  end)
  local out: mut {string} = { "processes (pid, parent, cpu, sampled, peak resident set, command):" }
  for n = 1, math.min(top, #sorted) do
    local p = assert(sorted[n])
    out[#out + 1] = ("  %d  %d  %s  %s  %.1f MB  %s"):format(p.pid, p.parent, ms_of_ns(p.cpu_ns),
      ms_of_us(p.sampled_us), p.peak_rss_kb / 1024, p.command)
  end
  return out
end

--- Returns the text report for `processes` according to `options`. `empty` is the number of empty files.
function verb.report(processes: {verb.Process}, options: verb.Options, empty?: integer): string
  for _, p in ipairs(processes) do
    place(p.samples, options.chunk)
  end
  local own: mut {string: integer} = {}
  local within: mut {string: integer} = {}
  local lines: mut {string: integer} = {}
  local folded: mut {string: integer} = {}
  local folded_order: mut {string} = {}
  local total = 0
  for _, p in ipairs(processes) do
    for _, s in ipairs(p.samples) do
      total = total + s.us
      lines[s.line] = (lines[s.line] or 0) + s.us
      local seen: mut {string: boolean} = {}
      local last = NO_FRAME
      for _, frame in ipairs(s.frames) do
        if not is_span(frame) then
          if seen[frame] == nil then
            seen[frame] = true
            within[frame] = (within[frame] or 0) + s.us
          end
          last = frame
        end
      end
      own[last] = (own[last] or 0) + s.us
      if options.folded then
        local stack = if #s.frames == 0 then NO_FRAME else table.concat(s.frames, ";") end
        if folded[stack] == nil then folded_order[#folded_order + 1] = stack end
        folded[stack] = (folded[stack] or 0) + s.us
      end
    end
  end
  if options.folded then
    local out: mut {string} = {}
    for _, stack in ipairs(folded_order) do
      out[#out + 1] = ("%s %d"):format(stack, folded[stack] or 0)
    end
    if #out == 0 then return "" end
    return table.concat(out, "\n") .. "\n"
  end
  local top = options.top
  local parts: mut {{string}} = {}
  local by = options.by
  if by == "function" then
    parts[1] = ranked(own, "own time", total, top)
  elseif by == "stack" then
    parts[1] = ranked(within, "in the stack", total, top)
  elseif by == "line" then
    parts[1] = ranked(lines, "lines", total, top)
  elseif by == "span" then
    parts[1] = span_lines(processes, true, options.per_process, options.against)
  elseif by == "require" then
    parts[1] = require_lines(processes, top)
  elseif by == "process" then
    parts[1] = process_lines(processes, top)
  else
    local cpu, wall, sampled, dropped, rss = 0, 0, 0, 0, 0
    local clocks: mut {string: boolean} = {}
    for _, p in ipairs(processes) do
      cpu = cpu + p.cpu_ns
      if p.peak_rss_kb > rss then rss = p.peak_rss_kb end
      if p.wall_ns > wall then wall = p.wall_ns end
      sampled = sampled + p.sampled_us
      dropped = dropped + p.dropped_us
      clocks[p.clock] = true
    end
    local names: mut {string} = {}
    for clock in pairs(clocks) do
      names[#names + 1] = clock
    end
    table.sort(names)
    local head = ("%s, %s cpu, %s sampled on the %s clock, the longest %s wall"):format(plural.count(#processes, "process", "processes"),
      ms_of_ns(cpu), ms_of_us(sampled),
      table.concat(names, " and "), ms_of_ns(wall)) .. (", the largest peak resident set %.1f MB"):format(rss / 1024)
    if dropped > 0 then
      head = head .. (", %s dropped (no room in the tables)"):format(ms_of_us(dropped))
    end
    if (empty or 0) > 0 then
      head = head .. (", %d empty (killed by a signal)"):format(empty or 0)
    end
    local skipped = options.skipped or 0
    if skipped > 0 then
      head = head .. (", %d left out (no profile: cut short or torn)"):format(skipped)
    end
    parts[1] = { head }
    parts[#parts + 1] = span_lines(processes, false, options.per_process, options.against)
    parts[#parts + 1] = ranked(own, "own time", total, top)
    parts[#parts + 1] = ranked(within, "in the stack", total, top)
  end
  local out: mut {string} = {}
  for _, part in ipairs(parts) do
    out[#out + 1] = table.concat(part, "\n")
  end
  return table.concat(out, "\n\n") .. "\n"
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  read = function(path: string): string?, string
    local text, why = Flags.read(path)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
  list = function(path: string): {string}?
    local status, _ = Fs.status(path)
    if status == nil or not status.is_dir then return nil end
    local names, _ = Fs.list(path)
    return names
  end,
  chunk = function(name: string): string?
    local here, _ = Fs.absolute(".")
    if here == nil then return nil end
    local directory, _ = require("internal.build.paths").optional(here)
    if directory == nil then return nil end
    local projection = require("internal.build.paths").under(directory).projection
    local Sqlite = require("cosmic.sqlite")
    local db, _ = Sqlite.open(projection)
    if db == nil then return nil end
    local rows, _ = db:rows("SELECT chunk(bytecode) FROM modules WHERE path = ?1", { { text = name } })
    local _, _ = db:close()
    local row = if rows ~= nil then rows[1] else nil end
    if row == nil then return nil end
    return row:blob(1)
  end,
}

--- Profiles loaded from the command line: their processes, how many files were empty, and why each non-profile file
--- in a directory was skipped.
local record Gathered
  processes: {verb.Process}
  empty: integer
  skipped: {string}
end

--- Suffix for errors refusing non-profile files, showing the command that writes profiles.
local RECORDED_BY <const> = "; `cosmic --profile <dir> <file.tl|verb> ...` records profiles in <dir>"

--- Returns the processes from the profiles named in `words`, keeping only process `only` when set. A directory stands
--- for its `.prof` files, and `-` stands for standard input. Returns nil and a reason if a file cannot be read, a
--- directly named file is not a profile, or no profiles remain. Non-profile files in a directory are skipped, with
--- each reason recorded.
local function gather(to: verb.Io, words: {string}, only?: integer): Gathered?, string
  local files: mut {string} = {}
  local listed: mut {boolean} = {}
  for _, word in ipairs(words) do
    local names = if word == "-" then nil else to.list(word) end
    if names == nil then
      files[#files + 1] = word
      listed[#listed + 1] = false
    else
      for _, name in ipairs(names) do
        if name:match("%.prof$") ~= nil then
          local file = word .. "/" .. name
          files[#files + 1] = file
          listed[#listed + 1] = true
        end
      end
    end
  end
  local processes: mut {verb.Process} = {}
  local skipped: mut {string} = {}
  local empty = 0
  for i, file in ipairs(files) do
    local text, why = to.read(file)
    if text == nil then return nil, why end
    if text == "" then
      empty = empty + 1
    else
      local p, read_why = verb.read(text, file)
      if p == nil and listed[i] ~= true then return nil, read_why .. RECORDED_BY end
      if p == nil then
        skipped[#skipped + 1] = read_why
      elseif only == nil or p.pid == only then
        processes[#processes + 1] = p
      end
    end
  end
  if #processes == 0 then
    if only ~= nil then return nil, ("no profile for process %d"):format(only) end
    local first = ""
    if #skipped == 1 then
      first = " (" .. skipped[1] .. ")"
    elseif #skipped > 1 then
      first = (" (%s; and %d more left out)"):format(skipped[1], #skipped - 1)
    end
    return nil, "no profile in " .. table.concat(words, ", ") .. first .. RECORDED_BY
  end
  return { processes = processes, empty = empty, skipped = skipped }, ""
end

--- Runs the command line `read` from Flags.dispatch, reading and writing through `to` as [`verb.run`] describes.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local parsed = read.line
  local complain = bare.complainer("profile", to.err)
  local refuse = Flags.refuser(Verb, "cosmic profile", complain)
  if #parsed.words == 0 then
    return refuse("name a profile directory, a file, or - for standard input")
  end
  if parsed.set["--folded"] == true and parsed.values["--by"] ~= nil then
    return refuse("--folded prints stacks alone, not --by")
  end
  for _, word in ipairs(parsed.words) do
    if word == "" then
      return refuse(bare.empty_file)
    end
  end
  local by = parsed.values["--by"]
  local against_word = parsed.values["--against"]
  if against_word ~= nil and (parsed.set["--folded"] == true or (by ~= nil and by ~= "span")) then
    return refuse("--against compares the spans, so it takes --by span or no --by")
  end
  if against_word ~= nil and parsed.set["--per-process"] == true then
    return refuse("--against compares the spans of whole runs, not --per-process")
  end
  local only = parsed.integers["--process"]
  local gathered, why = gather(to, parsed.words, only)
  if gathered == nil then
    complain(why)
    return bare.undone
  end
  local against: {verb.Process}? = nil
  if against_word ~= nil then
    -- The whole older run: a pid of this run names no process of that one.
    local older, older_why = gather(to, { against_word })
    if older == nil then
      complain(older_why)
      return bare.undone
    end
    against = older.processes
    for _, left_out in ipairs(older.skipped) do
      complain(left_out .. "; left out of the older run")
    end
  end
  for _, left_out in ipairs(gathered.skipped) do
    complain(left_out .. "; left out")
  end
  local report = verb.report(gathered.processes, { by = BYS[by or ""], top = parsed.integers["--top"] or 25,
    folded = parsed.set["--folded"] == true, per_process = parsed.set["--per-process"] == true,
    against = against, chunk = to.chunk, skipped = #gathered.skipped }, gathered.empty)
  return bare.written(complain, to.out(report))
end

--- Runs `cosmic profile [options] <dir|file|->...`, prints the report for the named profiles, and returns an exit
--- code. Returns 0 on success and 2 when it refuses the command line. Returns 5 if a file cannot be read, a directly
--- named file is not a profile, no profiles remain, or a write fails. `argv` is the command line with `profile` at
--- slot 1. `io` provides input and output, using the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("profile", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `profile` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree, so it is never stale-checked.
verb.spec = {
  name = "profile",
  guide = "more quick tools",
  tests = { "cmd.cosmic.profile_test", "cmd.cosmic.profile_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`profile` prints its report and nothing after; it exits 0 when it prints, 2 when it refuses its command line, and 5 when it cannot read a file, a named file is not a profile, no profile is left, or a write fails.",
  passthrough = "it reads profiles a profiled run wrote, so its exit status is the verdict (cmd/cosmic/profile_test.tl)",
}

return verb
