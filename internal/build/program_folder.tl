--- A program named by its folder: `cosmic cmd/notes` runs `cmd/notes/main.tl`, as `cosmic build cmd/notes` builds it.

local Fs = require("cosmic.fs")

local record program_folder
end

--- Returns the path of the `main.tl` in the folder `word`, spelled from `word`. Returns nil if `word` is not a folder
--- that holds the file, is empty, or is an option (starts with "-"). `cwd` is the directory that a relative `word`
--- starts from, and defaults to the working directory.
function program_folder.main_of(word: string, cwd?: string): string?
  if word == "" or word:sub(1, 1) == "-" then return nil end
  local file = word:gsub("/+$", "") .. "/main.tl"
  local there, _ = Fs.status(if cwd ~= nil and file:sub(1, 1) ~= "/" then cwd .. "/" .. file else file end)
  return if there ~= nil and there.exists and not there.is_dir then file else nil end
end

--- Returns the file that `word` names: the `main.tl` of a folder that holds one ([`program_folder.main_of`]), or
--- `word` itself.
function program_folder.file_of(word: string, cwd?: string): string
  return program_folder.main_of(word, cwd) or word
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
