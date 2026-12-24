--- The C of the core's own parsers written in Wuffs, a language whose
--- compiler proves that no index leaves its bounds and no sum overflows
--- by accident.
---
--- `core/NAME.wuffs` is the parser, and `core/NAME_wuffs.h` the C its
--- compiler makes of it, which the C that makes Lua values of its
--- answers includes: `core/NAME.c`, but core/json.c for `jsontape`. Both are in the
--- tree, so that a build needs neither the compiler nor Go, which the
--- compiler is written in. The header's first comment names the version of
--- the compiler and the digest of the source it was made from:
--- internal/build/wuffs_parsers_test.tl holds each header to its source by
--- them, and [`bin/wuffs-parsers`] writes them
--- again.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")
local layout = require("internal.build.c.layout")

local record WuffsParsers
  --- The pin of the vendored Wuffs, from the tree's root: its version is the
  --- compiler's too, whose C calls that library's.
  PIN: string
end

WuffsParsers.PIN = "vendor/wuffs/PIN"

--- The line of the compiler's C that includes the base of its library, which
--- [`core/wuffs.h`] includes from the vendored file.
local BASE <const> = "#include \"./wuffs-base.c\"\n"

--- What the header of a parser ends with, after the compiler's C: the end of what [`WuffsParsers.opening`] begins.
local CLOSING <const> = "\n#pragma clang attribute pop\n"

--- The names of the parsers in `core/`, of the tree at the working directory, sorted.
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

--- Where the parser `name` is, and where its C is, from the tree's root.
function WuffsParsers.source_path(name: string): string
  return "core/" .. name .. ".wuffs"
end

function WuffsParsers.header_path(name: string): string
  return "core/" .. name .. "_wuffs.h"
end

--- The version `pin`, the text of [`WuffsParsers.PIN`], names.
function WuffsParsers.version(pin: string): string
  return (assert(pin:match("^version (%S+)\n"), WuffsParsers.PIN .. " names no version"))
end

--- What the header of the parser `name` begins with, ahead of the compiler's C, where version
--- `version` of the compiler made it of `source`: a comment that names both, and what makes the C a library's to
--- this tree's checks, with no warning of ours, no finding of the analyzer and no mark of coverage, and its methods
--- static.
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

--- The header of the parser `name`: [`WuffsParsers.opening`], then `made`, the C that version `version` of the
--- compiler makes of `source`, laid out as the core's C is. nil and why for C that does not include the library's base
--- where it is looked for.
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
