--- How the identities of the code hash the modules of their walks ([`internal.build.code_walk`]): by name and code text
--- ([`internal.build.code_text`]), so that a comment or layout moves no key. A module apart from internal.build.code_walk, which a test's
--- worker loads with no native module.

local Hash = require("cosmic.hash")
local Store = require("cosmic.store")

--- The modules an identity names ([`code_hash.identity`]) and where it reads their code.
local record Named
  --- The modules, by name.
  names: {string}
  --- A module's source; nil and "" for one with none, and nil and why for one the identity may not leave out (a
  --- module a binary holds without its source).
  source: function(name: string): string?, string
  --- What the identity holds before the modules (the analyzer's runtime basis), if anything.
  head?: string
  --- Whether a module with no source names the binary whole ([`code_hash.whole`]) rather than being left out.
  whole?: boolean
end

local record code_hash
  --- The identity of the code of `named.names`: a hash of `named.head`, then each module by its name and its code
  --- text ([`internal.build.code_text`]), in the order of the names, so an edit to a comment or to layout moves none. A
  --- module with no source (a native module, a declaration) is left out, or where `named.whole` is set names the
  --- binary whole ([`code_hash.whole`]). Nil and why where `named.source` refuses a module.
  identity: function(named: Named): string?, string

  --- The identity of a binary that carries no source to name its code by: `binary` and its boot hash, which is
  --- every such binary's own, or `binary ` alone in a boot, which has none.
  whole: function(): string

  --- The hash of `source`'s code text ([`internal.build.code_text`]), as a module at `path`: what [`code_hash.identity`] names a
  --- module by, and what [`internal.build.identity`] keeps in `code_hashes` for each.
  text_hash: function(source: string, path: string): string
end

function code_hash.whole(): string
  return "binary " .. (Store.meta("boot_hash") or "")
end

function code_hash.text_hash(source: string, path: string): string
  -- Required here: a run whose identities its binary's stamps hold loads no lexer.
  return Hash.hex_sha256(require("internal.build.code_text").of(source, path))
end

function code_hash.identity(named: Named): string?, string
  local code_text = require("internal.build.code_text")
  local parts: mut {string} = { named.head or "" }
  local names: mut {string} = {}
  for _, name in ipairs(named.names) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local source, trouble = named.source(name)
    if source ~= nil then
      parts[#parts + 1] = name .. "\n" .. code_text.of(source, name)
    elseif trouble ~= "" then
      return nil, trouble
    elseif named.whole == true then
      return code_hash.whole(), ""
    end
  end
  return Hash.hex_sha256(table.concat(parts, "\n\0\n")), ""
end

return code_hash
