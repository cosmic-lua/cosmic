--- The components of the pages that agents draw: tags that stand for markup, so that a page is short to write and all
--- keep one look. A component is the file `components/NAME.html` of the person's, or one of [`Components.OWN`]. It begins
--- with a comment that says what it is, and then has the markup, where `{{slot}}` takes the tag's attribute of that name,
--- `{{slot|9}}` has a value for a tag that lacks it, and `{{body}}` takes what the tag holds:
---
---     <!-- a big number and what it counts: value, label -->
---     <div class="stat"><b>{{value}}</b><span>{{label}}</span></div>
---
--- `<c-stat value="17" label="users"/>` in a page is that markup. A `components/NAME.css` is its style, which is put once at
--- the page's head. The page is kept as it was written, and made whole each time it is shown: a change to a component
--- changes each page that has it.

local record Components
  --- One component.
  record Component
    --- What it is, for who writes a page.
    about: string
    markup: string
    css: string
  end

  --- What [`Components.whole`] made of a page.
  record Whole
    html: string
    --- What is wrong with it: a component that is not there, or too many.
    problems: {string}
    --- The files that it is made of beside its own: "tag.html", "tag.css".
    used: {string}
  end

  --- Those that are there without a file; a file of the same name goes first.
  OWN: {string: Component}
end

--- The deepest that components hold others, and the most bytes that they make of a page.
local DEPTH <const>, MOST <const> = 6, 8 * 1024 * 1024
--- How many tags of components may be open at a time: what stands in one more is read as if it stood beside it.
local OPEN_MOST <const> = 200

--- The most components of a page, those within others too: each is made whole anew.
local TAGS_MOST <const> = 5000

--- The elements whose text holds no tags.
local RAW <const>: {string: boolean} = { script = true, style = true, textarea = true, title = true }

Components.OWN = {
  card = {
    about = "a box with a title and what it holds: title, body",
    markup = '<section class="c-card"><h3>{{title}}</h3>{{body}}</section>',
    css = ".c-card { margin: 0 0 12px; padding: 12px 16px; border: 1px solid var(--line); border-radius: 8px; background: var(--bar); } " ..
      ".c-card > h3 { margin: 0 0 8px; font-size: 14px; } .c-card > h3:empty { display: none; } .c-card > :last-child { margin-bottom: 0; }",
  },
  stat = {
    about = "a big number and what it counts: value, label",
    markup = '<div class="c-stat"><b>{{value}}</b><span>{{label}}</span></div>',
    css = ".c-stat { display: inline-flex; flex-direction: column; min-width: 90px; margin: 0 20px 12px 0; } " ..
      ".c-stat b { color: var(--ink); font-size: 28px; line-height: 1.2; font-variant-numeric: tabular-nums; } .c-stat span { color: var(--soft); font-size: 13px; }",
  },
  bar = {
    about = "a row of a bar chart: label, value, max (100 without it), shown (the value as text)",
    markup = '<div class="c-bar"><span>{{label}}</span><i><u style="width: calc(100% * {{value|0}} / {{max|100}})"></u></i><b>{{shown|{{value}}}}</b></div>',
    css = ".c-bar { display: grid; grid-template-columns: 8em 1fr 4em; align-items: center; gap: 10px; margin: 6px 0; } .c-bar span { overflow-wrap: anywhere; } " ..
      ".c-bar i { height: 12px; border-radius: 6px; background: var(--field); overflow: hidden; } .c-bar u { display: block; height: 100%; border-radius: 6px; background: var(--blue); } " ..
      ".c-bar b { color: var(--soft); font-weight: 400; text-align: right; font-variant-numeric: tabular-nums; }",
  },
  note = {
    about = "a remark that stands out: body",
    markup = '<aside class="c-note">{{body}}</aside>',
    css = ".c-note { margin: 0 0 12px; padding: 8px 14px; border-left: 3px solid var(--blue); background: var(--field); color: var(--text); }",
  },
}

--- The component that a file of the text `html` is, with the style `css`.
function Components.read(html: string, css?: string): Components.Component
  local about, rest = html:match("^%s*<!%-%-%s*(.-)%s*%-%->%s*(.*)$")
  if about == nil or rest == nil then return { about = "", markup = html, css = css or "" } end
  return { about = (about:gsub("%s+", " ")), markup = rest, css = css or "" }
end

--- The component `name`; nil where there is none. `file` reads a file of `components/` by its name.
local function found(name: string, file: function(name: string): string?): Components.Component?
  local html = file(name .. ".html")
  if html == nil then return Components.OWN[name] end
  return Components.read(html, file(name .. ".css"))
end

--- The names of all, sorted: those of `files`, the names in `components/`, and the ones that need no file.
local function names_of(files: {string}): {string}
  local seen: mut {string: boolean} = {}
  local names: mut {string} = {}
  for name, _ in pairs(Components.OWN) do
    seen[name] = true
    names[#names + 1] = name
  end
  for _, path in ipairs(files) do
    local name = path:match("^([%l%d%-]+)%.html$")
    if name ~= nil and not (seen[name] == true) then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

--- All that are there, a line for each: `c-stat: a big number and what it counts: value, label`.
function Components.index(files: {string}, file: function(name: string): string?): string
  local lines: mut {string} = {}
  for _, name in ipairs(names_of(files)) do
    local one = found(name, file)
    local about = if one ~= nil then one.about else "" end
    lines[#lines + 1] = "c-" .. name .. (if about ~= "" then ": " .. about else "" end)
  end
  return table.concat(lines, "\n")
end

--- The attributes that `html` has from `at` on, within a tag; where the tag ends, and whether it closes itself. Nil where
--- it does not end.
local function attributes_at(html: string, at: integer): ({string: string}, integer, boolean) | (nil)
  local out: mut {string: string} = {}
  local i = at
  while true do
    i = html:match("^%s*()", i) or i
    if html:sub(i, i) == ">" then return out, i + 1, false end
    if html:sub(i, i + 1) == "/>" then return out, i + 2, true end
    local name, after = html:match("^([^%s=/>]+)%s*()", i)
    if name == nil or after == nil then
      -- A stray slash, or the end of the text.
      if i > #html then return nil end
      i = i + 1
    else
      local value, past = html:match('^=%s*"([^"]*)"()', after)
      if value == nil then value, past = html:match("^=%s*'([^']*)'()", after) end
      if value == nil then value, past = html:match("^=%s*([^%s>]+)()", after) end
      out[name:lower()] = ((value or ""):gsub('"', "&quot;"))
      i = past or after
    end
  end
end

--- `html` with each component in it made whole.
function Components.whole(html: string, files: {string}, file: function(name: string): string?): Components.Whole
  local problems: mut {string} = {}
  local told: mut {string: boolean} = {}
  local styles: mut {string} = {}
  local read: mut {string: Components.Component} = {}
  local made, count, open_tags = 0, 0, 0
  -- Those whose own markup is being made whole.
  local around: mut {string: boolean} = {}
  local used: mut {string} = {}
  local function problem(text: string)
    if told[text] == true then return end
    told[text] = true
    problems[#problems + 1] = text
  end
  local function component(name: string): Components.Component?
    local had = read[name]
    if had ~= nil then return had end
    local one = found(name, file)
    if one == nil then return nil end
    read[name] = one
    -- One that needs no file takes no style of a file either.
    if file(name .. ".html") ~= nil then
      used[#used + 1] = name .. ".html"
      if one.css ~= "" then used[#used + 1] = name .. ".css" end
    end
    if one.css ~= "" then styles[#styles + 1] = one.css end
    return one
  end
  --- The text from `at` on, made whole, up to the end tag of `within` or the end; and where that ends.
  local function walk(text: string, at: integer, within: string, depth: integer): (string, integer)
    local out: mut {string} = {}
    local from, i = at, at
    while true do
      local open = text:find("<", i, true)
      if open == nil then break end
      local tag = (text:match("^</?([%a][%w%-]*)", open) or ""):lower()
      if text:sub(open, open + 3) == "<!--" then
        local _, past = text:find("-->", open + 4, true)
        i = (past or #text) + 1
      elseif RAW[tag] == true and text:sub(open + 1, open + 1) ~= "/" then
        -- Its end tag in any case of letters.
        local close = open + 1
        repeat
          local at_close = text:find("</", close, true)
          close = if at_close == nil then #text + 1 else at_close + 2 end
        until close > #text or text:sub(close, close + #tag - 1):lower() == tag
        i = close
      elseif within ~= "" and text:sub(open + 1, open + 1) == "/" and tag == within then
        out[#out + 1] = text:sub(from, open - 1)
        local past = text:find(">", open, true)
        return table.concat(out), (past or #text) + 1
      elseif tag:sub(1, 2) == "c-" and text:sub(open + 1, open + 1) ~= "/" then
        local given, past, alone = attributes_at(text, open + 1 + #tag)
        if given == nil then break end
        out[#out + 1] = text:sub(from, open - 1)
        local body = ""
        i = past
        if not (alone == true) and open_tags < OPEN_MOST then
          open_tags = open_tags + 1
          body, i = walk(text, past, tag, depth)
          open_tags = open_tags - 1
        end
        from = i
        local name = tag:sub(3)
        local one = component(name)
        if one == nil then
          problem("there is no component c-" .. name .. ": there are c-" .. table.concat(names_of(files), ", c-"))
          out[#out + 1] = body
        elseif around[name] == true then
          problem("c-" .. name .. " is left out where it holds itself")
        elseif depth >= DEPTH or made > MOST or count >= TAGS_MOST then
          problem("c-" .. name .. " is left out: components hold others " .. tostring(DEPTH) .. " deep, and a page at most " .. tostring(TAGS_MOST) .. " and 8 MB")
        else
          -- The inner slots first, as a value for a tag that lacks one may be another slot.
          local markup = one.markup
          for _ = 1, 2 do
            markup = markup:gsub("{{([%w_%-]+)|?([^{}]*)}}", function(slot: string, without: string): string
              if slot == "body" then return "{{body}}" end
              return given[slot:lower()] or without
            end)
          end
          count = count + 1
          around[name] = true
          local inner = walk(markup, 1, "", depth + 1)
          around[name] = false
          local whole = inner:gsub("{{body}}", function(): string
            made = made + #body
            return if made > MOST then "" else body end
          end)
          made = made + #whole
          out[#out + 1] = whole
        end
      else
        i = open + 1
      end
    end
    out[#out + 1] = text:sub(from)
    return table.concat(out), #text + 1
  end
  local whole = walk(html, 1, "", 0)
  if #styles == 0 then return { html = whole, problems = problems, used = used } end
  local style = "<style>" .. table.concat(styles, "\n") .. "</style>"
  -- Before the page's own styles, so that those win; and after a doctype, which has to be first.
  local head = whole:match("^%s*<![Dd][Oo][Cc][^>]*>()") or 1
  local _, inside = whole:find("<[Hh][Ee][Aa][Dd][^>]*>", head)
  local at = if inside ~= nil then inside + 1 else head end
  return { html = whole:sub(1, at - 1) .. style .. whole:sub(at), problems = problems, used = used }
end

return Components
