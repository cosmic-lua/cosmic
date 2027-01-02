--- Writes the C for each core parser written in Wuffs (`core/*.wuffs`), as [`internal.build.wuffs_parsers`] defines.
--- Run this after editing a parser or bumping the version of vendor/wuffs.
---
---     bin/wuffs-parsers
---
--- That runs this file on the pinned release in a project of its own, which holds this file, the modules it requires,
--- core/*.wuffs and the pin. List any new module that this file requires in
--- internal/build/stage_wuffs_parsers.tl, which makes that project. None of those modules may
--- use features that the pinned release lacks. Paths are relative to that project. It needs Go, which fetches the
--- compiler version in vendor/wuffs/PIN and verifies it against Go's checksum database.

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
