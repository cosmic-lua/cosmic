--- `cosmic --version`: prints `cosmic <hex> <name>`, with nothing built
--- or checked. `<hex>` is the SHA-256 of the file this binary runs from,
--- the digest a release's SHA256SUMS names it by and its notes cite.
--- `<name>` is the release, `YYYYMMDD-<commit>`, as `cosmic release list`
--- and `cosmic release --commit` name it. The tool of a checkout of
--- cosmic prints the commit the checkout is at now, with `+checkout`
--- after it: its files may hold changes that no commit does. Any other
--- build has no name, and prints `cosmic <hex>` alone. A release that
--- `cosmic pack` or `cosmic refresh` changed keeps the name, so only the
--- digest says which bytes a file holds. `cosmic version` is the same.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "print this binary's digest and release",
  usage = "",
  examples = {
    { line = "", about = "print this binary's digest and release" },
  },
}

return command
