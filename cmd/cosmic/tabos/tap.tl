--- What a tap on a word of a terminal offers, where a phone has no keyboard open: lines for the shell. The page shows
--- each as a button that holds the whole line, so a person reads what runs before they press it.

local Meant = require("cmd.cosmic.tabos.meant")

local record Tap
  --- What was tapped.
  record Word
    --- the place in the line that was tapped, with the directory where that line was printed
    spot: Meant.Spot
    --- the line that the person entered, where the word stands in one, or else nothing
    line: string
    --- the directory that the prompt names now: `~`, or `~/sub`
    at: string
  end

  --- What the page is to show: `word`, which may be put at the prompt, and the `lines`, the likely one first.
  record Offer
    word: string
    lines: {string}
    --- how much of the text before and after the place the word is
    left: string
    right: string
  end
end

--- `name` as a word of the shell, or nil where no quotes make it one.
local function quoted(name: string): string?
  if name:find("^[%w_./~][%w_./~+@=-]*$") ~= nil then return name end
  if name:find("['%c]") ~= nil then return nil end
  -- In quotes a `~` is no home directory, and what begins with a hyphen is an option all the same.
  if name:sub(1, 2) == "~/" then return "'/home/tab/" .. name:sub(3) .. "'" end
  return if name:sub(1, 1) == "-" then "'./" .. name .. "'" else "'" .. name .. "'" end
end

--- What `tapped` offers, among the files `paths`, where a rule of the person's makes it `ruled`, or nil where the word is nothing that a line can take.
function Tap.offer(tapped: Tap.Word, paths: {string}, ruled?: Meant.Target): Tap.Offer?
  -- A line that was entered runs again, as it is.
  local lines: mut {string} = {}
  if tapped.line ~= "" then lines[1] = tapped.line end
  local spot = tapped.spot
  local got = ruled or Meant.find(spot, paths)
  if got ~= nil and (got.kind == "command" or got.kind == "comment") then
    lines[#lines + 1] = (if got.kind == "comment" then "✦ " else "" end) .. got.to
    return { word = "", lines = lines, left = got.left, right = got.right }
  end
  local word: string? = nil
  if got ~= nil then
    -- The prompt may stand elsewhere by now than where the name was printed.
    word = quoted(if got.kind == "site" or got.name:find("^[/~]") ~= nil or (not got.home and spot.at == tapped.at) then got.name else "~/" .. got.to end)
  end
  if got == nil or word == nil then
    if tapped.line == "" then return nil end
    return { word = "", lines = lines, left = spot.before:match("%S*$") or "", right = spot.after:match("^%S*") or "" }
  end
  if got.kind == "site" then
    -- `open` goes by the rules too, once.
    word = "'" .. (if got.ruled == true then (got.left .. got.right):gsub("'", "'\\''") else got.to end) .. "'"
    lines[#lines + 1] = "open " .. word
  elseif got.kind == "folder" then
    lines[#lines + 1] = "ls " .. word
    lines[#lines + 1] = "cd " .. word
  else
    local kind = (got.name:match("%.(%w+)$") or ""):lower()
    local picture = kind == "png" or kind == "jpg" or kind == "jpeg" or kind == "gif" or kind == "webp"
    if got.line ~= nil and not picture then
      lines[#lines + 1] = "edit " .. word .. ":" .. tostring(got.line)
    end
    if kind == "tl" then
      for _, verb in ipairs({ "cosmic", "edit", "cosmic check" }) do
        if verb ~= "edit" or got.line == nil then lines[#lines + 1] = verb .. " " .. word end
      end
    else
      lines[#lines + 1] = "open " .. word
      if not picture then
        if got.line == nil then lines[#lines + 1] = "edit " .. word end
        lines[#lines + 1] = "cat " .. word
      end
    end
  end
  return { word = word, lines = lines, left = got.left, right = got.right }
end

return Tap
