--- Finds files named by an item's check that are missing from the tree.
---
--- A check is prose or a command that tells whether an item is fixed. A check that names a moved or deleted file
--- cannot tell, so `cosmic todos items --stale-check` lists it. A word is read as a file in the tree when it is a
--- relative path with a known extension and either its first directory is in the tree or the tree has a file whose
--- path ends with that path. Any other path is treated as belonging elsewhere (a script beside a report, a file in
--- another repository). Because of this, a file is not reported if its old directory is gone and its new path has a
--- different ending. A path that the check says `exists` is one the fix will add.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")

local record Checks
  --- A file named by a check that does not exist.
  record Gone
    path: string
    --- The single file in the tree that ends with the path, or else has its name; nil if none or several match.
    now?: string
  end

  --- A tree to look for files in.
  record Tree
    root: string
    --- Its files, read once a path is missing.
    mut files?: {string}
    --- Whether any check named a file, and whether any named a file that exists. A tree with none of the named files
    --- does not belong to the items.
    mut named?: boolean
    mut found?: boolean
  end
end

--- File extensions that a check may name.
local EXTENSIONS <const>: {string: boolean} = {
  tl = true, lua = true, c = true, h = true, zig = true, md = true, sh = true, py = true,
  json = true, txt = true, yml = true, pin = true,
}

--- Returns the paths named in `check`, each once and in order, excluding those `check` says `exists`.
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

--- Returns the files in `tree`, excluding hidden, vendored, and fixture files.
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

--- Returns the files named in `check` that `tree` does not have. `tree` caches its file list for the next check.
--- `check` describes how to tell whether an item is fixed.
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
