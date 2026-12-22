--- Which files an item's check names that the tree does not have.
---
--- A check is prose or a command that tells whether an item is fixed. One
--- that names a file which moved or went no longer tells, so
--- `cosmic todos items --stale-check` lists it. A word is read as a file of
--- the tree when it is a relative path with a known extension and either its
--- first directory is in the tree or the tree has a file whose path ends
--- with it. Any other path is taken for another place's (a script beside a
--- report, a file of another repository), so a file that left a directory
--- which is gone, for one with another end to its path, is not told. A path that the check says `exists` is one
--- the fix will add.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")

local record Checks
  --- A file a check names that is not there.
  record Gone
    path: string
    --- The one file of the tree that ends with the path, or else has its name; nil for none or several.
    now?: string
  end

  --- A tree to look for files in.
  record Tree
    root: string
    --- Its files, read once a path is missing.
    mut files?: {string}
    --- Whether some check named a file, and whether some named one that is there: a tree with none of the files is
    --- not the items' own.
    mut named?: boolean
    mut found?: boolean
  end
end

--- What a file a check names may end with.
local EXTENSIONS <const>: {string: boolean} = {
  tl = true, lua = true, c = true, h = true, zig = true, md = true, sh = true, py = true,
  json = true, txt = true, yml = true, pin = true,
}

--- The paths `check` names, each once, in order, without those it says `exists`.
local function named(check: string): {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for word, after in check:gmatch("([^%s`'\"(),;|]+)()") do
    local path = word:gsub("^%./", ""):gsub("[.:]+$", ""):gsub(":%d+%-%d+$", ""):gsub(":%d+$", ""):gsub(":%d+$", "")
    local extension = path:match("^[%w_%-][%w_%-./]*/[%w_%-.]*%.(%a+)$")
    -- `core/a.c/b.h` is two files in short, not a path.
    local short = EXTENSIONS[path:match("%.(%a+)/") or ""] == true
    if extension ~= nil and EXTENSIONS[extension] == true and not short and seen[path] ~= true and
        check:match("^[`'\"]?%s+exists%f[%A]", after) == nil then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  return out
end

--- The files of the tree, less hidden, vendored and fixture ones.
local function files_of(tree: Checks.Tree): ({string}) | (nil, Failure)
  local held = tree.files
  if held ~= nil then return held end
  local walked, why = Fs.walk(tree.root, { skip = function(entry: string, name: string): boolean
    return name:sub(1, 1) == "." or entry == "vendor" or name == "testdata"
  end })
  if walked == nil then return nil, why end
  tree.files = walked
  return walked
end

--- The files `check` names that the tree does not have.
--- @param tree the tree; its files are kept there for the next check
--- @param check how an item says to tell it is fixed
function Checks.gone(tree: Checks.Tree, check: string): ({Checks.Gone}) | (nil, Failure)
  local out: mut {Checks.Gone} = {}
  for _, path in ipairs(named(check)) do
    tree.named = true
    local there, why = Fs.status(tree.root .. "/" .. path)
    if there == nil then return nil, why end
    if there.exists then
      tree.found = true
    else
      local files, walk_why = files_of(tree)
      if files == nil then return nil, walk_why end
      local ends, alike: mut {string}, mut {string} = {}, {}
      local base = Fs.basename(path)
      for _, file in ipairs(files) do
        if file:sub(-#path - 1) == "/" .. path then ends[#ends + 1] = file end
        if Fs.basename(file) == base then alike[#alike + 1] = file end
      end
      local top, top_why = Fs.status(tree.root .. "/" .. (path:match("^[^/]+") or path))
      if top == nil then return nil, top_why end
      if top.exists or #ends > 0 then
        local pool = if #ends > 0 then ends else alike end
        out[#out + 1] = { path = path, now = if #pool == 1 then pool[1] else nil end }
      end
    end
  end
  return out
end

return Checks
