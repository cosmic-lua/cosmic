--- One check of a name that must stay under a root: an archive entry, a
--- patch's file, a git index path. [`RelativeName.parts`] refuses what no
--- caller takes; [`RelativeName.is_git`] is the `.git` rule that patch and
--- git add, in every spelling a case-folding, HFS+ or NTFS file system reads
--- as `.git`.
---
---     local RelativeName = require("internal.cosmic.relative_name")
---     local parts = RelativeName.parts("a/./b") -- { "a", "b" }
---     print(RelativeName.parts("../x")) -- nil, "leaves"
---     print(RelativeName.is_git(".GIT.")) -- true

local record RelativeName
  --- Why [`RelativeName.parts`] refused a name.
  enum Trouble
    --- The name is empty.
    "empty"
    --- The name starts with `/`.
    "absolute"
    --- The name holds a NUL or a backslash, or starts with a drive letter.
    "foreign"
    --- A `..` part leaves the root.
    "leaves"
  end
end

--- The UTF-8 of each code point HFS+ ignores in a name, as git's
--- next_hfs_char lists them: U+200C-200F, U+202A-202E, U+206A-206F
--- and U+FEFF. HFS+ reads ".g\u{200c}it" as ".git".
local HFS_IGNORED = "\xe2\x80[\x8c-\x8f\xaa-\xae]"
local HFS_IGNORED_2 = "\xe2\x81[\xaa-\xaf]"
local HFS_IGNORED_3 = "\xef\xbb\xbf"

--- Whether `path` holds a NUL byte or a backslash anywhere, or starts
--- with a drive letter: syntax no name under a root may hold, since every
--- system call cuts a path at a NUL and Windows reads the rest as a
--- separator or a root.
--- @param path string The name
--- @return boolean True when the name holds such syntax
function RelativeName.foreign(path: string): boolean
  return path:find("[%z\\]") ~= nil or path:find("^%a:") ~= nil
end

--- Why `path` is no name under a root: empty, absolute,
--- [`RelativeName.foreign`], or with a `..` part. Nil when it is one. It
--- splits nothing, so a long name costs little more than reading it.
--- @param path string The name
--- @return RelativeName.Trouble Why it is refused; nil when it is not
function RelativeName.trouble(path: string): RelativeName.Trouble?
  if path == "" then return "empty" end
  if path:byte(1) == 47 then return "absolute" end -- '/'
  if RelativeName.foreign(path) then return "foreign" end
  if path:find("..", 1, true) ~= nil and ("/" .. path .. "/"):find("/../", 1, true) ~= nil then
    return "leaves"
  end
  return nil
end

--- The parts of `path`, without empty or `.` ones, or nil and why it is
--- no name under a root, as [`RelativeName.trouble`] says. A name of only
--- `.` parts gives no parts.
--- @param path string The name
--- @return {string} The parts, in order; nil and a [`RelativeName.Trouble`] for a refused name
function RelativeName.parts(path: string): ({string}) | (nil, RelativeName.Trouble)
  local trouble = RelativeName.trouble(path)
  if trouble ~= nil then return nil, trouble end
  local out: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    if part ~= "." then out[#out + 1] = part end
  end
  return out
end

--- `part` as a case-folding file system reads it: without the code
--- points HFS+ ignores, ASCII letters lowered, and, as NTFS reads it,
--- cut at a `:` (an alternate data stream, ".git::$INDEX_ALLOCATION")
--- and without the trailing dots and spaces.
--- @param part string One part of a name, without `/`
--- @return string The part as such a file system reads it
function RelativeName.folded(part: string): string
  local bare = part:gsub(HFS_IGNORED, ""):gsub(HFS_IGNORED_2, ""):gsub(HFS_IGNORED_3, "")
  return (bare:lower():gsub(":.*$", ""):gsub("[%. ]+$", ""))
end

--- Whether `part` names `.git` on some file system: `.git` once
--- [`RelativeName.folded`], or `git~1`, its NTFS short name. A hook or a
--- config written there runs later, so no name may go through it.
--- @param part string One part of a name, without `/`
--- @return boolean True when the part names `.git`
function RelativeName.is_git(part: string): boolean
  local folded = RelativeName.folded(part)
  return folded == ".git" or folded == "git~1"
end

return RelativeName
