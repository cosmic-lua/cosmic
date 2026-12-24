--- What of the checker's findings the tree still holds, and how: by MARKERS, in every stage (`scoped`, `declared`, `untyped`,
--- `checked`). Each finding a stage still makes is held by a comment on the line it is reported at (`-- checked: map_field`,
--- [`internal.build.markers`]), so that a change that removes code moves or deletes the markers with it and touches no shared file.
--- [`Ceilings.marked`] judges a file against its markers: a finding with no marker on its line is refused by the compile of
--- the module, and a marker whose finding is gone is stale: the compile keeps it, the check of the tree tells it
--- ([`internal.build.tree_checks.checked`]) and `cosmic fix` removes it. The markers only fall: [`internal.build.ceilings_base`] holds each file's count of each code to the file at the
--- merge base with main, so a code with no marker at the merge base is held by none: a marker for it is refused as a new one,
--- and the rule has no exceptions. No list of such codes is kept: they are the codes the markers of the tree do not hold.
---
--- There is no file of counts: the stages are these four ([`Ceilings.Stage`]) and nothing configures them, so a stage cannot
--- be taken out of the list and given rows. A project outside cosmic's tree is held to no marker: every finding refuses.
local Markers = require("internal.build.markers")
local String = require("cosmic.string")

local record Ceilings
  --- The stages whose findings the markers hold, in the order a comment writes them.
  enum Stage
    "scoped"
    "declared"
    "untyped"
    "checked"
  end

  --- An error of a file, as a check lists it.
  record Finding
    code: string
    y: integer
    x: integer
    msg: string
    fix: string
    --- What the fix changes, where that puts right each finding of the code with this text ([`Problem.cause`](internal.build.source_parse)).
    cause?: string
  end

  --- The pseudo code of a call the checker gave no function ([`internal.build.syntax_contracts`]'s `untyped`), the one finding of the
  --- stage `untyped`: a marker (`-- untyped: call`) names it as it names a code of the checker.
  mut untyped_code: string

  --- A place where a finding and a marker disagree, for the check that tells it and the fix that mends it.
  type Spot = Markers.Spot

  --- The places a run found that the markers of the tree disagree with its findings: `unmarked` where findings have no
  --- marker (which the author writes) and `stale` where a marker holds more than the line has (what
  --- `cosmic fix` removes). Each is of one file and one code.
  record Sink
    unmarked: mut {Spot}
    stale: mut {Spot}
    --- Whether the caller mends the stale markers itself, so that the check does not tell them as findings.
    mend?: boolean
  end

  --- How a check of the tree is run over the markers: `sink` collects what disagrees ([`Ceilings.Sink`]).
  record Marking
    sink?: Sink
  end

  --- How many errors of one code a line has, where its markers do not hold them.
  record Count
    file: string
    line: integer
    code: string
    --- Where the errors are (`bodies`).
    what: string
    count: integer
    --- How many the markers of the line hold.
    marked: integer
  end

  --- A line of a refusal: one of the errors, or how many there are.
  record Line
    text: string
    --- The error it tells, by its place in the errors given; nil for a line that counts them.
    error?: integer
    --- What it counts; nil for a line that tells an error.
    count?: Count
  end

  --- The words that count errors: `at` says where they are, "on line N" where it is not given.
  counted: function(count: Count, at?: string): string

  --- What is said of `spot`, a marker that holds more than its line has.
  stale_said: function(spot: Spot): string

  --- What [`Ceilings.marked`] found of one file.
  record Judged
    --- The refusals, listed: each finding that has no marker, with its place, message and fix, then, unless
    --- `markerless`, a line that says how many there are at the line and what the marker holds.
    lines: {Line}
    --- The findings no marker holds, by line and code.
    unmarked: {Spot}
    --- The markers that hold what the line lacks, by line and code.
    stale: {Spot}
  end

  --- The errors of the file `file` whose text is `text`, held by its markers of `stage`: the errors of a code on a line that
  --- the markers of that line do not hold, listed. `codes` are the codes of the stage, and a marker of another code or
  --- another stage is none of its business. `what` says where the errors are (`bodies`). With `markerless` (a project's, which
  --- no marker holds) no line counts them: the errors themselves say it all, and of those with one `cause` the first is
  --- listed, with the other lines that hold one.
  marked: function(stage: Stage, file: string, text: string, errors: {Finding}, codes: {string}, what: string,
                   markerless?: boolean): Judged

  --- What the markers of `stage` in the file `file`, whose text is `text`, hold: by line and by each of `codes`, how many
  --- findings of that code the line's markers allow. A line or a code with no marker is not in it.
  holds: function(stage: Stage, file: string, text: string, codes: {string}): {integer: {string: integer}}
end

Ceilings.untyped_code = "call"

function Ceilings.counted(count: Ceilings.Count, at?: string): string
  return count.file .. ": " .. String.counted(count.count, "error") .. " of " .. count.code .. " in its " .. count.what ..
    " " .. (at or ("on line " .. tostring(count.line))) .. ", marked " .. tostring(count.marked) ..
    "; follow the fix above rather than add a marker"
end

function Ceilings.stale_said(spot: Ceilings.Spot): string
  return "its marker holds " .. String.counted(spot.count, "finding") .. " of " .. spot.code ..
    " that the line no longer has; `cosmic fix` removes the marker"
end

function Ceilings.holds(stage: Ceilings.Stage, file: string, text: string, codes: {string}): {integer: {string: integer}}
  local wanted: mut {string: boolean} = {}
  for _, code in ipairs(codes) do
    wanted[code] = true
  end
  local held: mut {integer: mut {string: integer}} = {}
  for _, mark in ipairs(Markers.read(text, file).marks) do
    for _, segment in ipairs(mark.segments) do
      if segment.stage == tostring(stage) then
        for code, n in pairs(segment.counts) do
          if wanted[code] == true then
            local on = held[mark.line] or {}
            held[mark.line] = on
            on[code] = (on[code] or 0) + n
          end
        end
      end
    end
  end
  return held
end

--- `lines`, one or more, in words: `line 3`, `lines 3, 4 and 9`.
local function listed_lines(lines: {integer}): string
  if #lines == 1 then return "line " .. tostring(lines[1]) end
  return "lines " .. table.concat(lines, ", ", 1, #lines - 1) .. " and " .. tostring(lines[#lines])
end

function Ceilings.marked(stage: Ceilings.Stage, file: string, text: string, errors: {Ceilings.Finding}, codes: {string},
                         what: string, markerless?: boolean): Ceilings.Judged
  local out: mut {Ceilings.Line} = {}
  local unmarked: mut {Markers.Spot} = {}
  local stale: mut {Markers.Spot} = {}
  local wanted: mut {string: boolean} = {}
  for _, code in ipairs(codes) do
    wanted[code] = true
  end
  -- What the markers hold, by line and code: those of this stage's codes alone.
  local held = Ceilings.holds(stage, file, text, codes)
  -- The findings, by line and code, each by its place in `errors`, in the order of the lines.
  local found: mut {integer: mut {string: mut {integer}}} = {}
  local lines: mut {integer} = {}
  for i, e in ipairs(errors) do
    if wanted[e.code] == true then
      local on = found[e.y] or {}
      if found[e.y] == nil then
        found[e.y] = on
        lines[#lines + 1] = e.y
      end
      local list = on[e.code] or {}
      on[e.code] = list
      list[#list + 1] = i
    end
  end
  table.sort(lines)
  -- Without markers: the lines of the findings that each finding listed stands for, by its place in `errors`, and which
  -- are not listed.
  local more: mut {integer: mut {integer}} = {}
  local told: mut {integer: boolean} = {}
  if markerless == true then
    local firsts: mut {string: integer} = {}
    for _, line in ipairs(lines) do
      for code, list in pairs(found[line]!) do
        for _, i in ipairs(list) do
          local cause = errors[i]!.cause
          if cause ~= nil then
            local first = firsts[code .. ":" .. cause]
            if first == nil then
              firsts[code .. ":" .. cause] = i
            else
              told[i] = true
              local others = more[first] or {}
              more[first] = others
              if line ~= errors[first]!.y and others[#others] ~= line then
                others[#others + 1] = line
              end
            end
          end
        end
      end
    end
  end
  for _, line in ipairs(lines) do
    local on = assert(found[line])
    for _, code in ipairs(codes) do
      local list = on[code]
      if list ~= nil then
        local marked_n = (held[line] or {})[code] or 0
        local allowed = marked_n
        if #list > allowed then
          for _, i in ipairs(list) do
            if told[i] == true then continue end
            local e = assert(errors[i])
            local others = more[i] or {}
            local too = if #others == 0 then "" else "; the same change mends " .. listed_lines(others) end
            out[#out + 1] = { error = i, text = file .. ":" .. tostring(e.y) .. ":" .. tostring(e.x) .. ": " .. e.msg ..
                " (" .. code .. "): " .. e.fix .. too }
          end
          if markerless ~= true then
            local count: Ceilings.Count = { file = file, line = line, code = code, what = what, count = #list, marked = allowed }
            out[#out + 1] = { count = count, text = Ceilings.counted(count) }
          end
          unmarked[#unmarked + 1] = { file = file, line = line, stage = tostring(stage), code = code, count = #list - allowed }
        end
      end
    end
  end
  -- The markers that hold more than the line has, in the order of the lines.
  local marked_lines: mut {integer} = {}
  for line in pairs(held) do
    marked_lines[#marked_lines + 1] = line
  end
  table.sort(marked_lines)
  for _, line in ipairs(marked_lines) do
    local on = assert(held[line])
    for _, code in ipairs(codes) do
      local n = on[code]
      if n ~= nil then
        local has = #(((found[line] or {})[code]) or {})
        if n > has then
          stale[#stale + 1] = { file = file, line = line, stage = tostring(stage), code = code, count = n - has }
        end
      end
    end
  end
  return { lines = out, unmarked = unmarked, stale = stale }
end

return Ceilings
