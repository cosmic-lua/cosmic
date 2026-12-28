--- Helpers shared by the tree checks: reading `.tl` sources from a tree and formatting marker check results.

local Fs = require("cosmic.fs")
local Ast = require("lang.ast")
local Ceilings = require("lang.ceilings")
local SyntaxNode = require("lang.syntax_node")
local TestReturns = require("internal.build.test_returns")
local String = require("cosmic.string")
local Hash = require("cosmic.hash")
local _ = require("internal.build.reads.all")

local record tree_common
  --- The parsed parts of a signature returned by [`tree_common.signature_split`].
  record Split
    --- The text between the parameter parentheses.
    params: string
    --- What follows the parameter list: ": " and the return types, or "".
    returns: string
  end
end

--- Returns element `position` of `list`. Expects `position` to be within the bounds of `list` or taken from rows
--- produced in this file.
function tree_common.nth<T>(list: {T}, position: integer): T
  return (must(list[position], "a position is within the list"))
end

--- Returns the value for `key` in `map`. Expects `key` to exist in `map` or to have been set before reading.
function tree_common.lookup_in<K is Key, V>(map: {K: V}, key: K): V
  return (must(map[key], "the key is one of the map's"))
end

--- Returns the sink of `marking`, or nil if `marking` is nil or has no sink.
function tree_common.sink_of(marking: Ceilings.Marking?): Ceilings.Sink?
  if marking == nil then
    return nil
  end
  return marking.sink
end

--- Returns the parts of `text` split on `at` outside any brackets, with surrounding spaces trimmed from each part.
function tree_common.parts(text: string, at: string): {string}
  local out: mut {string} = {}
  local depth, from = 0, 1
  for index = 1, #text do
    local char = text:sub(index, index)
    if char:find("[(<{]") ~= nil then
      depth = depth + 1
    elseif char:find("[)>}]") ~= nil then
      depth = depth - 1
    elseif char == at and depth == 0 then
      out[#out + 1] = String.trim(text:sub(from, index - 1))
      from = index + 1
    end
  end
  out[#out + 1] = String.trim(text:sub(from))
  return out
end

--- Returns the parameters (without their enclosing parentheses) and trailing return text of `signature` (a function,
--- function type, or field holding one), or nil if `signature` is not a function.
function tree_common.signature_split(signature: string): tree_common.Split?
  local bare = signature:gsub("^mut ", "")
  -- Unwrap a parenthesized field or alias type, such as an optional function type
  -- (`f: (function(): boolean, string)?`).
  local name, held = bare:match("^([%w_]+%??: )(%b())%??$")
  if name == nil then
    name, held = bare:match("^(type [^=]*= )(%b())%??$")
  end
  if name ~= nil and held ~= nil then bare = name .. held:sub(2, -2) end
  local after = bare:match("^function[^(]*(%(.*)$") or bare:match("^[%w_]+%??: function[^(]*(%(.*)$") or
    bare:match("^type [^=]*= function[^(]*(%(.*)$")
  if after == nil then return nil end
  local params = after:match("^%b()")
  if params == nil then return nil end
  return { params = params:sub(2, -2), returns = after:sub(#params + 1) }
end

--- Returns the diagnostic lines for `judged` (the markers of `file` checked against its findings): first the unmarked
--- findings, then each stale marker whose line lacks that finding, which `cosmic fix` removes. Records them in `sink`
--- as well if `sink` is given.
function tree_common.told_marks(file: string, judged: Ceilings.Judged, sink: Ceilings.Sink?): {string}
  local told: mut {string} = {}
  for _, line in ipairs(judged.lines) do
    told[#told + 1] = line.text
  end
  -- A caller that mends stale markers does not report them.
  if sink == nil or sink.mend ~= true then
    for _, spot in ipairs(judged.stale) do
      told[#told + 1] = file .. ":" .. tostring(spot.line) .. ": " .. Ceilings.stale_said(spot)
    end
  end
  if sink ~= nil then
    for _, spot in ipairs(judged.unmarked) do
      sink.unmarked[#sink.unmarked + 1] = spot
    end
    for _, spot in ipairs(judged.stale) do
      sink.stale[#sink.stale + 1] = spot
    end
  end
  return told
end

--- Reads every `.tl` file under `root` from disk (modules, tests, and declaration files) and returns `{file, source}`
--- pairs, or nil and an error message on failure. Does not read the projection because it holds no declaration files.
--- Skips `vendor/`, hidden directories, and `o/` (never read) because they hold no files the tree owns. Excludes the
--- global declarations ([`lang/prelude.d.tl`], [`lang/stdlib.d.tl`]) because they are the globals of every build
--- ([`lang.tree_program`]), not modules of it. If `keep` is given, reads only files whose path under `root` satisfies
--- `keep`.
function tree_common.sources_of(root: string, keep?: function(file: string): boolean): {{string}}?, string
  local listed, trouble = Fs.walk(root, { skip = function(relative: string, name: string, kind: Fs.Kind): boolean
    return kind == "dir" and (name:sub(1, 1) == "." or relative == "vendor" or relative == "o")
  end })
  if listed == nil then
    return nil, tostring(trouble)
  end
  local out: mut {{string}} = {}
  for _, file in ipairs(listed) do
    if file:match("%.tl$") ~= nil and file ~= "lang/prelude.d.tl" and file ~= "lang/stdlib.d.tl" and
        (keep == nil or keep(file)) then
      local text, read_trouble = Fs.read(root .. "/" .. file)
      if text == nil then
        return nil, tostring(read_trouble)
      end
      out[#out + 1] = { file, text }
    end
  end
  return out, ""
end

--- Returns the module names required literally in `source` (such as `require("m")` or `pcall(require, "m")`) by
--- parsing `file`. If `file` does not parse, scans its raw text instead; names inside comments or strings also match,
--- which can cause unnecessary key changes but never misses a dependency edge.
local function parsed_requires(source: string, file: string): {string}
  local chunk, _ = SyntaxNode.parse(source, file)
  if chunk ~= nil then
    return SyntaxNode.requires(chunk)
  end
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, name in source:gmatch("require%s*[%(,]?%s*([\"'])([%w_%.%-]+)%1") do
    if seen[name] ~= true then
      seen[name] = true
      out[#out + 1] = name
    end
  end
  return out
end

--- Cache of [`parsed_requires`] results, keyed by content digest and dialect (determined by whether the path ends in
--- `.d.tl`). `fix` populates it from its own parse of each file ([`tree_common.knows_parse`]).
local requires_known: mut {string: {string}} = {}

--- Cache of early returns ([`TestReturns`]) for each test file, keyed like `requires_known` and populated from
--- `fix`'s parse ([`tree_common.knows_parse`]), so [`tree_tests.test_returns`] does not parse the file again.
local returns_known: mut {string: {{string}}} = {}

local function requires_key(digest: string, file: string): string
  return digest .. (if file:find("%.d%.tl$") ~= nil then " decl" else " tl" end)
end

--- Records the requires and (for a test file) early returns from `chunk`, the parsed `source` of `file`, so later
--- checks in the run do not parse the file again.
function tree_common.knows_parse(source: string, file: string, chunk: Ast.Chunk)
  local returns = if file:match("_test%.tl$") ~= nil then TestReturns.of_chunk(chunk) else nil end
  tree_common.knows(source, file, SyntaxNode.requires(chunk), returns)
end

--- Records `requires` and optional early `returns` for `source` of `file` (as found by parsing in [`knows_parse`]) so
--- later checks in the run do not parse the file again.
function tree_common.knows(source: string, file: string, requires: {string}, returns?: {{string}})
  local key = requires_key(Hash.hex_sha256(source), file)
  requires_known[key] = requires
  if returns ~= nil then returns_known[key] = returns end
end

--- Returns the cached requires and early returns recorded by [`knows`] for `source` of `file`. Either value is nil if
--- not cached.
function tree_common.known_of(source: string, file: string): {string}?, {{string}}?
  local key = requires_key(Hash.hex_sha256(source), file)
  return requires_known[key], returns_known[key]
end

--- Returns the module names required literally in `source` of `file` (with hex digest `digest`), using the result
--- cached by [`tree_common.knows`] or parsing `source` if not cached.
function tree_common.required_modules(source: string, file: string, digest: string): {string}
  local key = requires_key(digest, file)
  local known = requires_known[key]
  if known == nil then
    known = parsed_requires(source, file)
    requires_known[key] = known
  end
  return known
end

--- Returns the cached early returns for test file `file` with contents `text` (recorded by
--- [`tree_common.knows_parse`]), or nil if not cached.
function tree_common.known_returns(text: string, file: string): {{string}}?
  return returns_known[requires_key(Hash.hex_sha256(text), file)]
end

return tree_common
