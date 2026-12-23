--- `cosmic bom [list | licenses | cyclonedx [-o <path>]] [file]`: the bill of
--- materials a binary ships under. It has one line for each third-party
--- component in the cores and the database: name, version, license, and
--- how many patches cosmic applies to it, or the files of the tree that
--- stand in for it (`modified:`). For data (the CA roots, the time zones)
--- the line says that `cosmic pack --refresh` updates it.
---
--- With no file it reads this binary. A file is any program that `cosmic
--- build` or `cosmic pack` wrote, or another cosmic; `-` is standard input.
---
--- `list` is what `cosmic bom` alone prints. With `--json` each component
--- is a JSON object on a line of its own. `licenses` prints the notices
--- those licenses ask a copy to travel with. `cyclonedx` prints the list as
--- a CycloneDX document, or writes it to the path `-o` names. A file with
--- the name of one of these three is read as `./list`.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "third-party components in a binary",
  usage = "[list | licenses | cyclonedx] [file|-]",
  examples = {
    { line = "", about = "the components this binary carries" },
    { line = "--json", about = "the same, a JSON object a line" },
    { line = "./app", about = "the components of the program in a file" },
    { line = "licenses", about = "their license notices" },
    { line = "cyclonedx -o bom.json", about = "a CycloneDX document of them" },
  },
  subcommands = {
    list = { about = "one line per component (what `cosmic bom` alone prints)", usage = "[--json] [file|-]",
      spec = { ["--json"] = { about = "print a JSON object per component, one a line" } } },
    licenses = { about = "the notices the components' licenses ask a copy to travel with", usage = "[file|-]" },
    cyclonedx = {
      about = "the components as a CycloneDX document",
      usage = "[-o path] [file|-]",
      spec = { ["-o"] = { value = "path", about = "write it to path rather than to stdout", dash = "output" } },
    },
  },
}

return command
