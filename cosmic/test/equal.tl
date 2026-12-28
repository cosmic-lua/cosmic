--- @public
--- Checks that a text matches what a test expects. When they differ, it fails the test with a unified diff. It is its
--- own module so only tests that compare texts load [`cosmic.diff`]. [`cosmic.test`], which every test loads, does
--- not.
---
---     local Equal = require("cosmic.test.equal")
---     Equal.equal("a\nb\n", rendered, "the rendered table")
---
--- The diff is `--- want`, `+++ got`. It is cut after 60 lines with a count of the rest, and each line is cut after
--- 200 bytes. Control characters are spelled out (`\r`, `\t`, `\x1b`), so invisible differences show.

local Diff = require("cosmic.diff")

local record Equal
end

--- How many lines of the diff [`Equal.equal`] shows, and how many bytes of each.
local DIFF_LINES <const> = 60
local LINE_BYTES <const> = 200

--- Formats `line` for a person to read. Escapes control characters (such as `\r`, which makes two lines look alike)
--- and cuts a line over [`LINE_BYTES`] with the count of bytes lost.
local function shown_line(line: string): string
  local plain = line:gsub("%c", function(c: string): string
    if c == "\r" then return "\\r" end
    if c == "\t" then return "\\t" end
    return string.format("\\x%02x", c:byte()!)
  end)
  if #plain <= LINE_BYTES then return plain end
  return plain:sub(1, LINE_BYTES) .. " ... [line cut here, bytes lost: " .. tostring(#plain - LINE_BYTES) .. "]"
end

--- Checks that `got` equals `want`. When they differ, fails the test with a unified diff (`--- want`, `+++ got`) of
--- the lines instead of only saying that the texts differ. `what` names the thing compared and heads the message, or
--- `text` if nil or empty. The call counts as a call to `assert`.
---
---     Equal.equal("a\nb\n", rendered, "the rendered table")
function Equal.equal(want: string, got: string, what?: string)
  if want == got then
    assert(true)
    return
  end
  local text = Diff.unified(Diff.lines(want, got), { old_name = "want", new_name = "got" })
  local lines: mut {string} = {}
  for line in text:gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  local shown: mut {string} = {}
  for i, line in ipairs(lines) do
    if i > DIFF_LINES then break end
    shown[#shown + 1] = shown_line(line)
  end
  if #lines > DIFF_LINES then
    shown[#shown + 1] = "... " .. tostring(#lines - DIFF_LINES) .. " more diff lines"
  end
  local name = if what == nil or what == "" then "text" else what end
  assert(false, "test: " .. name .. " differs from what was expected (got against want):\n" .. table.concat(shown, "\n"))
end

return Equal
