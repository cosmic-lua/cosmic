--- The C generated for the core's own parsers written in Wuffs, a language whose compiler proves that no index goes
--- out of bounds and no sum overflows by accident.
---
--- `core/NAME.wuffs` is the parser source, and `core/NAME_wuffs.h` is the generated C header. The C wrapper that
--- turns the parser's results into Lua values (`core/NAME.c`, except core/json.c for `jsontape`) includes that
--- header. Both files are in the tree, so a build needs neither the Wuffs compiler nor Go (which the compiler is
--- written in). The header's first comment records the compiler version and the digest of its source.
--- internal/build/wuffs_parsers_test.tl verifies each header against its source using those values, and
--- [`bin/wuffs-parsers`] regenerates the headers.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")
local layout = require("internal.build.c.layout")

local record WuffsParsers
  --- Path to the vendored Wuffs pin file from the tree's root. The Wuffs compiler uses the same version, and its
  --- generated C calls that library.
  PIN: string
end

WuffsParsers.PIN = "vendor/wuffs/PIN"

--- The line of the compiler's C that includes the base of its library, which
--- [`core/wuffs.h`] includes from the vendored file.
local BASE <const> = "#include \"./wuffs-base.c\"\n"

--- The closing text of a parser header after the compiler's C, ending what [`WuffsParsers.opening`] begins.
local CLOSING <const> = "\n#pragma clang attribute pop\n"

--- Returns the sorted names of the parsers in `core/` under the working directory.
function WuffsParsers.names(): ({string}) | (nil, Failure)
  local entries, why = Fs.list("core")
  if entries == nil then return nil, why end
  local out: mut {string} = {}
  for _, name in ipairs(entries) do
    if String.ends_with(name, ".wuffs") then
      local parser = assert(name:match("^([%l%d_]+)%.wuffs$"), "core/" .. name .. ": a parser is named in a-z, 0-9 and _")
      out[#out + 1] = parser
    end
  end
  table.sort(out)
  return out
end

--- Returns the path to parser `name` ([`source_path`]) or its generated C ([`header_path`]), from the tree's root.
function WuffsParsers.source_path(name: string): string
  return "core/" .. name .. ".wuffs"
end

function WuffsParsers.header_path(name: string): string
  return "core/" .. name .. "_wuffs.h"
end

--- Returns the version named by `pin`, the text of [`WuffsParsers.PIN`].
function WuffsParsers.version(pin: string): string
  return (assert(pin:match("^version (%S+)\n"), WuffsParsers.PIN .. " names no version"))
end

--- Returns the opening lines for parser `name`'s header, ahead of the C that compiler `version` generates from
--- `source`. The opening includes a comment naming both, marks the C as a library header for this tree's checks (no
--- warnings, analyzer findings or coverage marks), and makes its methods static.
function WuffsParsers.opening(name: string, source: string, version: string): string
  return table.concat({
    "/* The C of " .. WuffsParsers.source_path(name) .. ": do not edit it;",
    " * [`bin/wuffs-parsers`] writes it again.",
    " * wuffs-c " .. version,
    " * sha256 " .. Hash.hex_sha256(source) .. " */",
    "",
    "#pragma clang system_header",
    "#pragma clang attribute push(__attribute__((no_sanitize(\"coverage\"))), apply_to = function)",
    "",
    "#define WUFFS_IMPLEMENTATION",
    "#define WUFFS_CONFIG__STATIC_FUNCTIONS",
    "#define WUFFS_CONFIG__MODULES",
    "#define WUFFS_CONFIG__MODULE__" .. name:upper(),
    "",
    "",
  }, "\n")
end

--- Returns the formatted header for parser `name`: [`WuffsParsers.opening`] followed by `made`, the C that compiler
--- `version` generates from `source`, laid out like the core's C. Returns nil and a failure if `made` does not
--- include the library's base where expected.
function WuffsParsers.header(name: string, source: string, version: string, made: string): (string) | (nil, Failure)
  local at, stop = made:find(BASE, 1, true)
  if at == nil or stop == nil then
    return nil, Failure.new("wuffs: the C of " .. name .. " does not include wuffs-base.c")
  end
  local laid, why = layout.rendered(WuffsParsers.opening(name, source, version) ..
      made:sub(1, at - 1) .. "#include \"wuffs.h\"\n" .. made:sub(stop + 1) .. CLOSING)
  if laid == nil then return nil, Failure.new("wuffs: the C of " .. name .. ": " .. why) end
  return laid
end

return WuffsParsers
