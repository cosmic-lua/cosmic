--- What `cosmic fix` writes in cosmic's own tree before it can run there: a tree the checker refused gives no tool, and
--- `fix` waits for one, so the rebuild or the boot it asked for makes the checker's rewrites itself
--- ([`internal.build.fix.rewrites`]) in the refused files the command line names. A boot makes them with the tree's own rules,
--- so a rule that lands with its rewrite mends the branches that break it.
--- @tree
local FixRewrites = require("internal.build.fix.rewrites")
local Fs = require("cosmic.fs")

local record FixMend
  --- The variable that hands the words of a `cosmic fix` to the boot it starts, a line each.
  handed: "COSMIC_BOOT_MENDS"
end

FixMend.handed = "COSMIC_BOOT_MENDS"

--- The most bytes of words a boot is handed: the host refuses to start a program given a longer variable (128 KiB on
--- Linux), and a line that names so many files is mended by a run that names fewer.
local MOST_HANDED <const> = 100000

--- The files and directories under `root` that `argv` names, as paths from it, where it is a line of `cosmic fix` run at
--- `at`, the working directory by default. Nil where no refused file is to be rewritten: for any other line, a rename's
--- among them; one that names no path or the whole tree, as a run on a tree that builds leaves them; and one run elsewhere
--- (a project, whose run rebuilds the checkout its tool is from), which names files of its own.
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

--- `words` as the text of the variable [`FixMend.handed`]; empty where there are none, or too many to hand on.
function FixMend.text(words: {string}?): string
  local text = table.concat(words or {}, "\n")
  return if #text <= MOST_HANDED then text else "" end
end

--- Whether a word of `words` ([`FixMend.words`]) is `file`, a path from the tree's root, or a directory it is in.
function FixMend.named(words: {string}, file: string): boolean
  for _, word in ipairs(words) do
    if word == file or file:sub(1, #word + 1) == word .. "/" then return true end
  end
  return false
end

--- Makes the rewrites of those of `refused`, the files a build of cosmic's own tree at `root` refused for what they hold,
--- that `words` names, from the working database that build left, closed.
function FixMend.write(root: string, words: {string}, refused: {string}): FixRewrites.Made
  local files: mut {string} = {}
  for _, file in ipairs(refused) do
    if FixMend.named(words, file) then files[#files + 1] = file end
  end
  return FixRewrites.make(root, true, files, false, function(): string? return nil end)
end

--- What to say of `made`, a line each.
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
