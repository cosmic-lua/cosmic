--- Standard library modules reached by name outside a module's `require` calls, so walking `imports` misses them.
--- Builders that prune unrequired modules from a database ([`internal.build.embed`], [`internal.build.test_key`])
--- keep these modules.

local record LibraryByName
  --- Modules that the core requires for any program: [`cosmic.errors`] for uncaught error guidance (core/main.c),
  --- [`cosmic.removed`] for what a removed name became (core/surface.c), and [`cosmic.volume`] when the program that
  --- started it has volumes mounted (core/main.c). Without [`cosmic.volume`], the program would have the system's
  --- files. The core also requires [`cosmic.failure`] by name (core/fail.h), which [`cosmic.errors`] requires.
  ASKED: {string}

  --- The module [`cosmic.child`] runs as a separate program for a child restricted to its connections. It is the
  --- relay for a policy with a `credential` grant, and it requires the relay for any other policy.
  RELAY: string

  --- Modules that check Teal at runtime and therefore require the checker (several megabytes). Checked code may
  --- require any module of the library, so a program that requires one of these keeps all library modules.
  CHECKING: {string}

  --- Additional modules beside the checker used for runtime Teal checking.
  CHECKING_WITH: {string}
end

LibraryByName.ASKED = { "cosmic.errors", "cosmic.removed", "cosmic.volume" }
LibraryByName.RELAY = "internal.cosmic.relay_credential_main"
LibraryByName.CHECKING = { "cosmic.load", "cosmic.teal" }
LibraryByName.CHECKING_WITH = { "internal.cosmic.loading", "internal.cosmic.program_modules" }

return LibraryByName
