--- A fuzz property for [`json_query.flatten`] and [`json_query.flat_line`]:
--- over any drawn document, every leaf's line begins with a path that
--- [`Json.from_path`] reads back to steps that [`Json.get`] follows to
--- the leaf, at a place a `$..*` query selects. The paths
--- themselves are read by cosmic.json, fuzzed in
--- cosmic/json_path_fuzz_test.tl. `FUZZ_SEED` and `FUZZ_ITERS` pick the
--- inputs (cosmic/fuzz.tl).

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local json_query = require("cmd.cosmic.json_query")

--- One value of a small drawn document, as JSON text: keys from a few
--- names, among them ones a path must quote, and arrays and objects
--- nested a few deep.
local function gen_doc(src: Fuzz.Source, depth: integer): string
  local kind = src:int(0, if depth >= 3 then 0 else 5 end)
  if kind == 0 then
    return Fuzz.pick(src, { "1", '"s"', "true", "null", "2.5", '"x = y"' })
  elseif kind <= 2 then
    local parts: mut {string} = {}
    while Fuzz.more(src, #parts, if depth == 0 then 6 else 4 end) do
      parts[#parts + 1] = gen_doc(src, depth + 1)
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local names: {string} = { "a", "b", "1", "a b", "it's", "k = v", "" }
  local parts: mut {string} = {}
  local used: mut {string:boolean} = {}
  while Fuzz.more(src, #parts, 4) do
    local name = Fuzz.pick(src, names)
    if used[name] ~= true then
      used[name] = true
      parts[#parts + 1] = Json.quote(name) .. ":" .. gen_doc(src, depth + 1)
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- Every leaf `flatten` lists reads back from its line's path to itself,
-- and is a place a `$..*` query selects (or is the document itself).
local function fuzz_every_flattened_path_reads_back_and_is_selectable(): Fuzz.Target
  return Fuzz.target({
    name = "json flatten read back",
    gen = function(src: Fuzz.Source): string
      return Fuzz.pack({ gen_doc(src, 0), if src:int(0, 1) == 0 then "nulls" else "holes" end })
    end,
    requires = { "leaves", "empty container", "quoted" },
    check = function(packed: string): boolean, string
      local fields = Fuzz.unpack(packed)
      -- Without `null_value`, a null in an array is a hole.
      -- `gen` packs the document and its mode, two fields.
      local doc, _ = Json.decode(Array.at(fields, 1), { null_value = if fields[2] == "nulls" then Json.null else nil end })
      local leaves: {Json.Match}?
      local err = ""
      local ok, raised = pcall(function() leaves, err = json_query.flatten(doc) end)
      if not ok then return false, "raised: " .. tostring(raised) end
      local flat = leaves
      if flat == nil then return false, "failed: " .. err end
      local every = assert(Json.select(doc, (assert(Json.query("$..*")))))
      local selectable: mut {string:boolean} = { ["$"] = true }
      for _, hit in ipairs(every) do
        selectable[assert(Json.path(hit.steps))] = true
      end
      local seen: mut {string:boolean} = {}
      for _, leaf in ipairs(flat) do
        Fuzz.label("leaves")
        local normal = assert(Json.path(leaf.steps))
        local line, line_err = json_query.flat_line(leaf.steps, leaf.value)
        if line == nil then return false, normal .. ": " .. line_err end
        local tail = " = " .. assert(Json.encode_any(leaf.value))
        if line:sub(-#tail) ~= tail then return false, line .. " does not end with" .. tail end
        local path = line:sub(1, #line - #tail)
        local steps, why = Json.from_path(path)
        if steps == nil then return false, path .. " does not read: " .. tostring(why) end
        if assert(Json.path(steps)) ~= normal then
          return false, path .. " reads back as " .. tostring((assert(Json.path(steps))))
        end
        local value, get_err = Json.get(doc, steps)
        if get_err ~= nil then return false, path .. ": " .. tostring(get_err) end
        local a, _ = Json.encode_any(value)
        local b, _ = Json.encode_any(leaf.value)
        if a ~= b then
          return false, path .. " reads back as " .. tostring(a) .. ", not " .. tostring(b)
        end
        if a == "{}" or a == "[]" then Fuzz.label("empty container") end
        if path:find('["', 1, true) ~= nil then Fuzz.label("quoted") end
        if selectable[normal] ~= true then return false, path .. " is not selected by $..*" end
        if seen[path] == true then return false, path .. " twice" end
        seen[path] = true
      end
      return true, ""
    end,
  })
end
