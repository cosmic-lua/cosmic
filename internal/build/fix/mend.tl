--- What `cosmic fix` writes in cosmic's own tree before it can run there: a tree the checker refused gives no tool, and
--- `fix` waits for one, so the rebuild or the boot it asked for makes the checker's rewrites itself
--- ([`internal.build.fix.rewrites`]) in the refused files the command line names. A boot makes them with the tree's own rules,
--- so a rule that lands with its rewrite mends the branches that break it.
--- @tree
local FixRewrites = require("internal.build.fix.rewrites")

local record FixMend
end

--- Whether a word of `words` names `file`, a path under `root`, or a directory it is in; any file where there is no word.
function FixMend.named(root: string, words: {string}, file: string): boolean
  for _, word in ipairs(words) do
    local under = if word:sub(1, #root + 1) == root .. "/" then word:sub(#root + 2) else word end
    local path = under:gsub("^%./+", ""):gsub("/+$", "")
    if path == "" or path == "." or path == file or file:sub(1, #path + 1) == path .. "/" then
      return true
    end
  end
  return #words == 0
end

--- The words of `argv` that name files where it is a line of `cosmic fix` whose refused files are to be mended, none for
--- all of them; nil for any other line, a rename's among them, which builds the tree as it is or not at all.
function FixMend.words(argv: {string}): {string}?
  if argv[1] ~= "fix" then return nil end
  local words: mut {string} = {}
  local options = true
  for slot = 2, #argv do
    local word = assert(argv[slot], "a slot of the line")
    if options and word:sub(1, 8) == "--rename" then return nil end
    if options and word == "--" then
      options = false
    elseif not options or word:sub(1, 1) ~= "-" then
      words[#words + 1] = word
    end
  end
  return words
end

--- Makes the rewrites of those of `refused`, the files a build of cosmic's own tree at `root` refused for what they hold,
--- that `words` names, from the working database that build left, closed. Returns what to say of it, a line each: none
--- where it wrote nothing.
function FixMend.write(root: string, words: {string}, refused: {string}): {string}
  local files: mut {string} = {}
  for _, file in ipairs(refused) do
    if FixMend.named(root, words, file) then files[#files + 1] = file end
  end
  local said: mut {string} = {}
  local made = FixRewrites.make(root, true, files, false, function(): string? return nil end)
  if #made.written == 0 then return made.failures end
  for _, line in ipairs(made.told) do
    said[#said + 1] = "rewrote " .. line
  end
  for _, line in ipairs(made.failures) do
    said[#said + 1] = line
  end
  said[#said + 1] = "run cosmic fix again, which builds the tree as rewritten"
  return said
end

return FixMend
