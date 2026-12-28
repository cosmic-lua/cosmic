--- Maps each host cache name a test may declare it writes ([`cosmic.test`]'s [`Needs.caches`]) to what that cache
--- covers. [`internal.build.caches`] says where each cache is on this host.
---
--- The two modules are separate, and this module requires nothing, because the analyzer checks a declaration's names
--- against these names as it parses ([`internal.build.syntax_analyzer`]). That puts this module in the analyzer's
--- identity and in the identity of the code that compiles ([`internal.build.code_identity`]).
--- [`internal.build.caches`] reaches internal/build/zig.tl to find the zig cache, so it is in neither identity.

local record cache_names
  --- Maps each cache name a declaration may give to what it covers.
  mut names: {string:string}
end

--- The environment variables that locate each cache. A process that writes a cache reads these variables to find it,
--- so a sandboxed worker receives them ([`internal.build.test_inputs`]). They live here rather than in
--- [`internal.build.caches`] because that module lazily requires internal/build/zig.tl. Putting them there would pull
--- internal/build/zig.tl and everything it requires into the harness's digest ([`internal.build.test_key`]'s
--- `key_code`), which includes [`internal.build.test_inputs`].
local locating: {string:{string}} = {
  zig = { "HOME", "XDG_CACHE_HOME", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE",
    "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR" },
  bootstrap = { "HOME", "XDG_CACHE_HOME", "COSMIC_PORTABLE_CACHE" },
}

--- Returns the environment variables that locate cache `name` (`locating`), or an empty list if `name` is not a
--- cache.
function cache_names.variables(name: string): {string}
  return locating[name] or {}
end

cache_names.names = {
  zig = "the pinned zig, and zig's global and project caches",
  bootstrap = "the bootstrap cosmic, and the cores a portable cosmic extracts",
}

return cache_names
