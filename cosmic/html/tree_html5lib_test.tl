--- [`cosmic.html.tree`] held to the tree-construction tests of HTML parsers: web-platform-tests' copy of html5lib's.
local Fs = require("cosmic.fs")
local HtmlTree = require("cosmic.html.tree")
local Test = require("cosmic.test")

local DIRECTORY <const> = "vendor/wpt-html-parsing/html/syntax/parsing/resources"

Test.policy{ grants = { { path = "vendor/wpt-html-parsing/html/syntax/parsing/resources", letters = "r" } } }

--- The attributes that are of XML's namespaces in SVG and MathML, which the tests write with a space.
local XML_ATTRIBUTES <const>: {string: string} = {
  ["xlink:actuate"] = "xlink actuate", ["xlink:arcrole"] = "xlink arcrole", ["xlink:href"] = "xlink href",
  ["xlink:role"] = "xlink role", ["xlink:show"] = "xlink show", ["xlink:title"] = "xlink title",
  ["xlink:type"] = "xlink type", ["xml:lang"] = "xml lang", ["xml:space"] = "xml space",
  ["xmlns:xlink"] = "xmlns xlink",
}

--- A case: its text, what it is inside of, and the tree as the tests write it.
local record Case
  input: string
  inside?: string
  --- Whether it is of a browser that runs scripts.
  scripts: boolean
  tree: string
end

--- The cases of a file.
local function cases_of(text: string): {Case}
  local cases: mut {Case} = {}
  local parts: mut {string: mut {string}} = {}
  local section = ""
  local function finish()
    local data, tree = parts["#data"], parts["#document"]
    if data ~= nil and tree ~= nil then
      local inside = parts["#document-fragment"]
      cases[#cases + 1] = {
        input = table.concat(data, "\n"), inside = if inside ~= nil then inside[1] else nil end,
        scripts = parts["#script-on"] ~= nil, tree = (table.concat(tree, "\n"):gsub("\n+$", "")),
      }
    end
    parts = {}
  end
  for line in text:gmatch("([^\n]*)\n?") do
    if line == "#data" then finish() end
    if line:find("^#[%l-]+$") ~= nil and (section ~= "#data" or line == "#errors") then
      section = line
      parts[section] = {}
    else
      local lines = parts[section]
      if lines ~= nil then lines[#lines + 1] = line end
    end
  end
  finish()
  return cases
end

--- The tree below `children`, as the tests write one.
local function written(children: {HtmlTree.Node}, indent: string, out: mut {string})
  for _, node in ipairs(children) do
    if node.kind == "element" then
      local name = if node.namespace == "html" then node.name else node.namespace .. " " .. node.name end
      out[#out + 1] = "| " .. indent .. "<" .. name .. ">"
      local attributes: mut {string} = {}
      for key, value in pairs(node.attributes) do
        local shown = key
        if node.namespace ~= "html" then shown = XML_ATTRIBUTES[key] or key end
        attributes[#attributes + 1] = "| " .. indent .. "  " .. shown .. '="' .. value .. '"'
      end
      table.sort(attributes)
      for _, line in ipairs(attributes) do
        out[#out + 1] = line
      end
      local below = indent .. "  "
      if name == "template" then
        out[#out + 1] = "| " .. below .. "content"
        below = below .. "  "
      end
      written(node.children, below, out)
    elseif node.kind == "text" then
      out[#out + 1] = "| " .. indent .. '"' .. node.text .. '"'
    elseif node.kind == "comment" then
      out[#out + 1] = "| " .. indent .. "<!-- " .. node.text .. " -->"
    elseif node.kind == "instruction" then
      out[#out + 1] = "| " .. indent .. "<?" .. node.target .. " " .. node.data .. "?>"
    else
      local ids = ""
      if node.public ~= "" or node.system ~= "" then
        ids = ' "' .. node.public .. '" "' .. node.system .. '"'
      end
      out[#out + 1] = "| " .. indent .. "<!DOCTYPE " .. node.name .. ids .. ">"
    end
  end
end

--- Every case but two few: those of a browser that runs scripts, where a `<noscript>` holds text, and those where a
--- `<select>` copies its chosen option into a `<selectedcontent>`, which the element does and not the parser.
local function test_the_trees_are_those_of_html5lib()
  local passed, scripts, copies = 0, 0, 0
  local failures: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(DIRECTORY))) do
    if name:find("%.dat$") ~= nil then
      for _, case in ipairs(cases_of(assert(Fs.read(DIRECTORY .. "/" .. name)))) do
        if case.scripts then
          scripts = scripts + 1
        elseif case.input:find("<selectedcontent></button><option>", 1, true) ~= nil then
          copies = copies + 1
        else
          local out: mut {string} = {}
          written(assert(HtmlTree.read(case.input, { inside = case.inside })).children, "", out)
          local got = table.concat(out, "\n")
          if got == case.tree then
            passed = passed + 1
          else
            failures[#failures + 1] = ("%s: %q%s\nwant\n%s\ngot\n%s"):format(name, case.input,
              if case.inside ~= nil then " inside " .. case.inside else "" end, case.tree, got)
          end
        end
      end
    end
  end
  assert(#failures == 0, ("%d failures, %d passed:\n%s"):format(#failures, passed,
    table.concat(failures, "\n\n", 1, math.min(#failures, 25))))
  assert(passed == 1950 and scripts == 14 and copies == 4,
    ("%d cases, %d of scripts and %d of copies"):format(passed, scripts, copies))
end
