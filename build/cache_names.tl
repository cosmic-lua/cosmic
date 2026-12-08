--- The host caches a test may declare it writes ([`cosmic.test`]'s
--- [`Needs.caches`]), by name, to what each covers. [`build.caches`] says
--- where each is on this host.
---
--- The two are apart, and this module requires nothing, because the
--- analyzer checks a declaration's names against these as it parses
--- ([`build.syntax_analyzer`]). That puts this module in the analyzer's identity
--- and the compiler's ([`build.identity`]'s `compiler_identity`). [`build.caches`]
--- reaches build/zig.tl to find the zig cache, so it is in neither.

local record cache_names
  --- Each name a declaration may give, to what it covers.
  mut names: {string:string}
end

--- The variables that say where each cache is, which a process that
--- writes one reads to find it, which a module that declares one is
--- keyed by ([`build.test_inputs`]). A sandboxed worker is given the
--- fixed home instead, and none of the others but COSMIC_PORTABLE_CACHE
--- ([`build.test_sandbox`]'s `environment`). Here rather than in [`build.caches`], whose
--- lazy require of build/zig.tl would put build/zig.tl and all it
--- requires in the harness's digest ([`build.test_key`]'s `key_code`), which
--- [`build.test_inputs`] is part of.
local locating: {string:{string}} = {
  zig = { "HOME", "XDG_CACHE_HOME", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE",
    "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR" },
  bootstrap = { "HOME", "XDG_CACHE_HOME", "COSMIC_PORTABLE_CACHE" },
}

--- The variables `name` is located by (`locating`), none for a name
--- that is no cache.
function cache_names.variables(name: string): {string}
  return locating[name] or {}
end

cache_names.names = {
  zig = "the pinned zig, and zig's global and project caches",
  bootstrap = "the bootstrap cosmic, the cores a portable cosmic extracts, and the " ..
    "compiles its standalone runs keep",
}

return cache_names
