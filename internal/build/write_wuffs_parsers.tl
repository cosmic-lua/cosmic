--- Writes the C of each parser of the core that is written in Wuffs
--- (`core/*.wuffs`), as [`internal.build.wuffs_parsers`] says: run after an
--- edit of one, or a version bump of vendor/wuffs.
---
---     bin/cosmic internal/build/write_wuffs_parsers.tl
---
--- Run it from the tree's root: the paths are the root's. It needs Go, which
--- fetches the compiler of vendor/wuffs/PIN's version and holds it to
--- Go's checksum database.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local WuffsParsers = require("internal.build.wuffs_parsers")

return function(_argv: {string}): integer
  local go = assert(Proc.find("go"), "no `go` on PATH, which runs the Wuffs compiler")
  local version = WuffsParsers.version((assert(Fs.read(WuffsParsers.PIN))))
  for _, name in ipairs((assert(WuffsParsers.names()))) do
    local path = WuffsParsers.source_path(name)
    local ran = assert(Child.run(
      { go, "run", "github.com/google/wuffs/cmd/wuffs-c@v" .. version, "gen", "-package_name", name, path },
      { stdout = "capture", timeout_ns = 600 * 1000000000 }))
    if not ran.ok then return 1 end
    local out = WuffsParsers.header_path(name)
    assert(Fs.write(out, (assert(WuffsParsers.header(name, (assert(Fs.read(path))), version, ran.stdout!)))))
    print("wrote " .. out)
  end
  return 0
end
