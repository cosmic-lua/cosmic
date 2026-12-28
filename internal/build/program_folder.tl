--- A program named by its folder: `cosmic cmd/notes` runs `cmd/notes/main.tl`, as `cosmic build cmd/notes` builds it.

local Fs = require("cosmic.fs")

local record program_folder
end

--- Returns the path of the `main.tl` in the folder `word`, spelled from `word`, or nil if `word` is no folder that
--- holds the file. An option (a word that starts with "-") and an empty word name no folder.
function program_folder.main_of(word: string): string?
  if word == "" or word:sub(1, 1) == "-" then return nil end
  local file = word:gsub("/+$", "") .. "/main.tl"
  local there, _ = Fs.status(file)
  return if there ~= nil and there.exists and not there.is_dir then file else nil end
end

--- Returns the folders directly in the folder `word` that hold a `main.tl`, sorted by name. Returns an empty list if
--- `word` cannot be listed.
function program_folder.within(word: string): {string}
  local folders: mut {string} = {}
  local names, _ = Fs.list(word)
  for _, name in ipairs(names or {}) do
    local folder = word:gsub("/+$", "") .. "/" .. name
    if program_folder.main_of(folder) ~= nil then folders[#folders + 1] = folder end
  end
  table.sort(folders)
  return folders
end

return program_folder
