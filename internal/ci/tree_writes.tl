--- What a suite wrote into the checkout it ran from: each entry under the tree (a file, a directory, a link) with its
--- kind, and for a file its size and modification time, taken before the suite and after, and the two compared. A test
--- must write only below its own directory (doc/testing.md): on Linux the sandbox holds the tree read-only, so a test
--- that writes into it fails to and passes, and only an unsandboxed leg (macOS) leaves the write behind, where it can
--- fail another test (#4906's empty `.git`, which moved version_tool_test's tree). The suite's run fails where the tree
--- changed, naming each path. The checkout's own `.git` is left out: git writes there. So is the build directory, where
--- it is under the tree (a fixture's tree, whose stand-in tool writes there): the suite writes its database there.
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record TreeWrites
  --- Each entry under `root`, by its path from it, to what it is, but `.git` and `built` (the build directory, an absolute
  --- path) where it is under `root`: nil and why where the tree cannot be walked.
  snapshot: function(root: string, built?: string): {string: string}?, string
  --- What changed from `before` to `after`, one line a path, sorted: "added", "removed" or "changed", then the path.
  changed: function(before: {string: string}, after: {string: string}): {string}
end

function TreeWrites.snapshot(root: string, built?: string): {string: string}?, string
  local out: mut {string: string} = {}
  local inside = if built ~= nil and built:sub(1, #root + 1) == root .. "/" then built:sub(#root + 2) else nil end
  local trouble = ""
  local walked, failure = Fs.walk(root, {
    skip = function(path: string, _name: string, kind: Fs.Kind): boolean
      if path == ".git" or path == inside then return true end
      if kind == "file" then
        local stat, why = sys.lstat(root .. "/" .. path)
        if stat == nil then
          trouble = path .. ": " .. tostring(why)
          out[path] = "file"
        else
          out[path] = "file " .. tostring(stat.size) .. " " .. tostring(stat.mtime) .. "." .. tostring(stat.mtime_ns)
        end
      else
        out[path] = tostring(kind)
      end
      return false
    end,
  })
  if walked == nil then return nil, tostring(failure) end
  if trouble ~= "" then return nil, trouble end
  return out, ""
end

function TreeWrites.changed(before: {string: string}, after: {string: string}): {string}
  local lines: mut {string} = {}
  for path, was in pairs(before) do
    local now = after[path]
    if now == nil then
      lines[#lines + 1] = "removed " .. path
    elseif now ~= was then
      lines[#lines + 1] = "changed " .. path
    end
  end
  for path, _ in pairs(after) do
    if before[path] == nil then lines[#lines + 1] = "added " .. path end
  end
  local function path_of(line: string): string
    return (line:gsub("^%a+ ", ""))
  end
  table.sort(lines, function(a: string, b: string): boolean
    return path_of(a) < path_of(b)
  end)
  return lines
end

return TreeWrites
