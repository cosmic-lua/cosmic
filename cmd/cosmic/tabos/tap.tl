--- What a tap on a word of a terminal offers, where a phone has no keyboard open: lines for the shell. The page shows
--- each as a button that holds the whole line, so a person reads what runs before they press it.

local record Tap
  --- What was tapped.
  record Word
    --- the word: what stands there between two spaces
    word: string
    --- the whole line that it is in, with its prompt where it has one
    line: string
    --- the directory that the prompt names now: `~`, or `~/sub`
    at: string
  end

  --- What the page is to show: `word`, which may be put at the prompt, and the `lines`, the likely one first.
  record Offer
    word: string
    lines: {string}
  end
end

--- `word` without what a sentence or a list puts around it. A name that ends in a dot is rare.
local function plain(word: string): string
  local inside = word:gsub("^[\"'`(<%[]+", ""):gsub("[\"'`)>%],;:!?.]+$", "")
  return inside
end

--- The name in the tab of the file `word`, as a shell in `at` sees it, or nil where it is none that lies there.
local function path_of(word: string, at: string): string?
  local whole = word:match("^~/(.*)$") or word:match("^/home/tab/(.*)$")
  if whole == nil then
    if word:find("^[/~]") ~= nil or at:find("^~") == nil then return nil end
    whole = at:sub(3) .. "/" .. word
  end
  local parts: mut {string} = {}
  for part in whole:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then return nil end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, "/")
end

--- What `tapped` offers, among the files `paths`, or nil where the word is nothing that a line can take.
function Tap.offer(tapped: Tap.Word, paths: {string}): Tap.Offer?
  -- A line that was entered runs again, as it is.
  local again = tapped.line:match("^~%S* %$ (.*%S)%s*$")
  local lines: mut {string} = {}
  if again ~= nil then lines[1] = again end
  local word = plain(tapped.word)
  if word:find("^https?://[^%s'%c]+$") ~= nil then
    lines[#lines + 1] = "open '" .. word .. "'"
    return { word = "'" .. word .. "'", lines = lines }
  end
  -- Another name would need quotes, and one that begins with a hyphen would be an option.
  local path = if word:find("^[%w_./~][%w_./~+@=-]*$") ~= nil then path_of(word, tapped.at) else nil end
  local file, folder = false, path == ""
  if path ~= nil then
    for _, one in ipairs(paths) do
      if one == path then
        file = true
      elseif one:sub(1, #path + 1) == path .. "/" then
        folder = true
      end
    end
  end
  if folder then
    lines[#lines + 1] = "ls " .. word
    lines[#lines + 1] = "cd " .. word
  elseif file then
    local kind = (word:match("%.(%w+)$") or ""):lower()
    if kind == "tl" then
      for _, verb in ipairs({ "cosmic", "edit", "cosmic check" }) do
        lines[#lines + 1] = verb .. " " .. word
      end
    else
      lines[#lines + 1] = "open " .. word
      if not (kind == "png" or kind == "jpg" or kind == "jpeg" or kind == "gif" or kind == "webp") then
        lines[#lines + 1] = "edit " .. word
        lines[#lines + 1] = "cat " .. word
      end
    end
  elseif again == nil then
    return nil
  end
  return { word = if file or folder then word else "" end, lines = lines }
end

return Tap
