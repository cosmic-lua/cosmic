--- Fuzz properties for [`cosmic.yaml`], which reads untrusted text: `decode` and `front_matter` are total on any text,
--- what is read is read again from its JSON, which is YAML in flow style; and a value written in block and flow styles
--- drawn at random is read as that value. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Yaml = require("cosmic.yaml")

--- Pieces a text is strung from, well-formed and not.
local PIECES <const>: {string} = { "a", "b: ", "c:", "- ", "-", "\n", "\n  ", "\n    ", "\n\n", "  ", "\t", "[", "]", "{", "}", ", ",
  ",", "'", '"', "''", "\\n", "\\u00e9", "\\", "|", ">", "|2-\n", "|+\n ", ">\n  ", "# c", " #", "---\n", "\n---\n", "\n...\n", "&a ",
  "*a", "!t ", "<<: ", "? ", "%", "no", "null", "~", "true", "1", "0x1", "010", "1.5", "1e3", "1.0e+", "999", ".inf", "12:30", "\r\n", "\r", "\0",
  "\xFF", "\u{E9}", "\u{FEFF}", ": ", ":" }

local function gen_text(src: Fuzz.Source): string
  local parts: mut {string} = {}
  if src:int(0, 3) == 0 then parts[1] = "---\n" end
  while Fuzz.more(src, #parts, 24) do parts[#parts + 1] = Fuzz.pick(src, PIECES) end
  return table.concat(parts)
end

local function fuzz_any_text_is_read_or_refused(): Fuzz.Target
  return Fuzz.target({
    name = "yaml decode any text",
    gen = gen_text,
    check = function(input: string): boolean, string
      local page, page_why = Yaml.front_matter(input)
      if (page == nil) == (page_why == nil) then
        return false, "front_matter answers both or neither"
      end
      local value, why = Yaml.decode(input)
      if value == nil then
        if tostring(why):find("^yaml: line %d+, column %d+: .") == nil then
          return false, "no place: " .. tostring(why)
        end
        Fuzz.label("refused")
        return true, ""
      end
      Fuzz.label("read")
      local json = Json.encode(value)
      if json == nil and input:lower():find("%.inf") == nil and input:lower():find("%.nan") == nil then
        return false, "it holds what JSON does not"
      end
      -- JSON writes some numbers with an exponent and no point, which are refused.
      if json == nil or json:find("%d[eE]") ~= nil then return true, "" end
      local again, trouble = Yaml.decode(json)
      if again == nil then return false, "its JSON is refused: " .. tostring(trouble) end
      if Json.encode(again) ~= json then return false, "its JSON reads as another value" end
      return true, ""
    end,
    requires = { "refused", "read" },
    shares = { read = 0.05 },
  })
end

--- Text a string or a key may hold, each beside whether it may stand plain.
local PLAIN <const>: {string} = { "a", "a b", "x-y", "a#b", "a:b", "-x", "http://a.b/?c", "2026-12-24", "\u{E9}\u{1F600}" }
local QUOTED <const>: {string} = { "", " a", "a ", "no", "null", "1", "a: b", "a #b", "- a", "[", "'", '"', "\\", "\t", "a\nb",
  "\n", "a\n\n b\n", "&a", "---", "\u{2028}", "\0" }

--- `text` between single quotes, where a line's end cannot stand; else between double ones.
local function in_quotes(src: Fuzz.Source, text: string): string
  if src:int(0, 1) == 0 and text:find("[%c]") == nil then
    return "'" .. text:gsub("'", "''") .. "'"
  end
  return assert(Json.encode(text))
end

--- A scalar as YAML and as JSON.
local function gen_scalar(src: Fuzz.Source): string, string
  local kind = src:int(0, 9)
  if kind == 0 then return Fuzz.pick(src, { "null", "~", "Null" }), "null" end
  if kind == 1 then return Fuzz.pick(src, { "true", "True" }), "true" end
  if kind == 2 then
    local number = tostring(src:int(-1000, 1000))
    return number, number
  end
  if kind < 6 then
    local text = Fuzz.pick(src, PLAIN)
    return text, assert(Json.encode(text))
  end
  local text = Fuzz.pick(src, QUOTED)
  return in_quotes(src, text), assert(Json.encode(text))
end

--- A key as YAML, and as JSON: `count` sets it apart from those before it.
local function gen_key(src: Fuzz.Source, count: integer): string, string
  local text = Fuzz.pick(src, if src:int(0, 2) == 0 then QUOTED else PLAIN end) .. "k" .. tostring(count)
  return if src:int(0, 2) == 0 or text:find("^[%w]+$") == nil then in_quotes(src, text) else text end, assert(Json.encode(text))
end

--- A value in flow style, as YAML and as JSON.
local function gen_flow(src: Fuzz.Source, depth: integer): string, string
  local kind = if depth > 0 then src:int(0, 3) else 0 end
  if kind < 2 then return gen_scalar(src) end
  local yaml: mut {string} = {}
  local json: mut {string} = {}
  while Fuzz.more(src, #yaml, 4) do
    local item, item_json = gen_flow(src, depth - 1)
    if kind == 3 then
      local key, key_json = gen_key(src, #yaml)
      item = key .. Fuzz.pick(src, { ": ", ":  " }) .. item
      item_json = key_json .. ":" .. item_json
    end
    yaml[#yaml + 1] = item
    json[#json + 1] = item_json
  end
  local comma = Fuzz.pick(src, { ", ", " , ", " ,  " })
  local open, close = if kind == 3 then "{" else "[" end, if kind == 3 then "}" else "]" end
  return open .. table.concat(yaml, comma) .. close, open .. table.concat(json, ",") .. close
end

--- A value in block style whose lines are indented by `indent` spaces, as YAML that follows a `-` or a `:`, and as JSON.
local function gen_block(src: Fuzz.Source, indent: integer, depth: integer): string, string
  local kind = if depth > 0 then src:int(0, 5) else src:int(0, 2) end
  if kind < 2 then
    local flow, json = gen_flow(src, 2)
    return " " .. flow .. Fuzz.pick(src, { "\n", "  # c: d\n", "\n\n", "\n# c\n" }), json
  end
  local pad = (" "):rep(indent)
  if kind == 2 then
    local lines: mut {string} = {}
    repeat
      lines[#lines + 1] = Fuzz.pick(src, { "a", "b: c", "# d", "  e", "- f", "" })
    until not Fuzz.more(src, #lines, 5)
    local text = table.concat(lines, "\n") .. "\n"
    local written: mut {string} = {}
    for _, line in ipairs(lines) do
      written[#written + 1] = (if line == "" then "" else pad .. line end) .. "\n"
    end
    -- The digit says the indentation past the parent's, and `+` keeps the blank lines at the end.
    return " |" .. "2+\n" .. table.concat(written), assert(Json.encode(text))
  end
  local yaml: mut {string} = {}
  local json: mut {string} = {}
  repeat
    local item, item_json = gen_block(src, indent + 2, depth - 1)
    if kind == 3 then
      yaml[#yaml + 1] = pad .. "-" .. item
    else
      local key, key_json = gen_key(src, #yaml)
      yaml[#yaml + 1] = pad .. key .. ":" .. item
      item_json = key_json .. ":" .. item_json
    end
    json[#json + 1] = item_json
  until not Fuzz.more(src, #yaml, 4)
  if kind == 3 then return "\n" .. table.concat(yaml), "[" .. table.concat(json, ",") .. "]" end
  return "\n" .. table.concat(yaml), "{" .. table.concat(json, ",") .. "}"
end

local function gen_written(src: Fuzz.Source): string
  local yaml, json = gen_block(src, 2, 3)
  return Fuzz.pack({ "root:" .. yaml, '{"root":' .. json .. "}" })
end

local function fuzz_a_written_value_is_read(): Fuzz.Target
  return Fuzz.target({
    name = "yaml read of a written value",
    gen = gen_written,
    check = function(input: string): boolean, string
      local parts = Fuzz.unpack(input)
      local yaml, json = parts[1] or "", parts[2] or ""
      local want, trouble = Json.decode(json, { null_value = Json.null })
      if want == nil then return false, "the JSON written does not read: " .. tostring(trouble) end
      local got, why = Yaml.decode(yaml)
      if got == nil then return false, "refused: " .. tostring(why) .. "\n" .. yaml end
      local text = Json.encode(got)
      if text ~= Json.encode(want) then
        return false, "reads as " .. tostring(text) .. ", not " .. json .. "\n" .. yaml
      end
      return true, ""
    end,
  })
end
