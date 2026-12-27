--- The modules of the standard library that something other than a `require` of a module of it reaches by name, so that
--- a walk of `imports` misses them: what leaves out of a database the modules its own do not require
--- ([`internal.build.embed`], [`internal.build.test_key`]) keeps these.

local record LibraryByName
  --- Those the core requires, of any program: [`cosmic.errors`] for an uncaught error's guidance (core/main.c),
  --- [`cosmic.removed`] for what a removed name became (core/surface.c), and [`cosmic.volume`] where the program that
  --- started it has volumes mounted (core/main.c): without that one it would have the system's files. It requires [`cosmic.failure`] by name too
  --- (core/fail.h), which the first requires.
  ASKED: {string}

  --- The module [`cosmic.child`] runs as a program of its own, for a child that is held to its connections: the relay
  --- of a policy with a `credential` grant, which requires the relay of any other.
  RELAY: string
end

LibraryByName.ASKED = { "cosmic.errors", "cosmic.removed", "cosmic.volume" }
LibraryByName.RELAY = "internal.cosmic.relay_credential_main"

return LibraryByName
