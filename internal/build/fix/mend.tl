--- Writes checker rewrites in cosmic's own tree before `cosmic fix` can run there. A tree that the checker refuses
--- produces no tool, and `fix` waits for a tool. So the rebuild or boot that `fix` asks for applies those rewrites
--- itself ([`internal.build.fix.rewrites`]) to the refused files named on the command line. A boot applies them with
--- the tree's own rules, so a rule that lands with its rewrite mends the branches that break it.
--- @tree
local FixRewrites = require("internal.build.fix.rewrites")
local Fs = require("cosmic.fs")

local record FixMend
  --- The variable that passes the words of a `cosmic fix` command to the boot it starts, one per line.
  handed: "COSMIC_BOOT_MENDS"
end

FixMend.handed = "COSMIC_BOOT_MENDS"

--- The maximum number of bytes of words passed to a boot. The host refuses to start a program with a longer variable
--- (128 KiB on Linux). A command line that names more files than this is mended by a run that names fewer.
local MOST_HANDED <const> = 100000

--- Returns the files and directories under `root` that `argv` names, as paths relative to `root`, if `argv` is a
--- `cosmic fix` command run at `at` (which defaults to the working directory).
---
--- Returns nil if no refused file is to be rewritten:
---
--- - `argv` is any other command, including a rename
--- - `argv` names no path or names the whole tree, because a run on a tree that builds leaves those alone
--- - `argv` is run outside `root` (such as a project whose run rebuilds the checkout its tool is from), which names
---   files of its own
function FixMend.words(root: string, argv: {string}, at?: string): {string}?
  if argv[1] ~= "fix" or (at or Fs.absolute(".")) ~= root then return nil end
  local words: mut {string} = {}
  local options = true
  for slot = 2, #argv do
    local word = assert(argv[slot], "a slot of the line")
    if options and word:sub(1, 8) == "--rename" then return nil end
    if options and word == "--" then
      options = false
    elseif not options or word:sub(1, 1) ~= "-" then
      local under = if word:sub(1, #root + 1) == root .. "/" then word:sub(#root + 2) else word end
      local path = under:gsub("^%./+", ""):gsub("/+$", "")
      if path ~= "" and path ~= "." then words[#words + 1] = path end
    end
  end
  return if #words > 0 then words else nil end
end

--- Returns `words` formatted as the text of [`FixMend.handed`], or an empty string if there are no words or too many
--- to pass on.
function FixMend.text(words: {string}?): string
  local text = table.concat(words or {}, "\n")
  return if #text <= MOST_HANDED then text else "" end
end

--- Returns true if any entry in `words` ([`FixMend.words`]) equals `file` (a path from the tree's root) or names a
--- directory containing `file`.
function FixMend.named(words: {string}, file: string): boolean
  for _, word in ipairs(words) do
    if word == file or file:sub(1, #word + 1) == word .. "/" then return true end
  end
  return false
end

--- Applies the rewrites for the files in `refused` that `words` names, reading from the closed working database left
--- by the build of cosmic's own tree at `root`. `refused` lists the files that build refused for their contents.
function FixMend.write(root: string, words: {string}, refused: {string}): FixRewrites.Made
  local files: mut {string} = {}
  for _, file in ipairs(refused) do
    if FixMend.named(words, file) then files[#files + 1] = file end
  end
  return FixRewrites.make(root, true, files, false, function(): string? return nil end)
end

--- Returns the output lines reporting `made`, one per line.
function FixMend.said(made: FixRewrites.Made): {string}
  local said: mut {string} = {}
  for _, line in ipairs(made.told) do
    said[#said + 1] = "rewrote " .. line
  end
  for _, lines in ipairs({ made.notes, made.failures }) do
    for _, line in ipairs(lines) do
      said[#said + 1] = line
    end
  end
  return said
end

return FixMend
