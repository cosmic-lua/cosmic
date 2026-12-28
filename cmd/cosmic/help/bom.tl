--- `cosmic bom [list | licenses | cyclonedx [-o <path>]] [file]`: the bill of materials a binary ships under. It has
--- one line for each third-party component in the cores and the database. Each line gives the name, version, license,
--- and how many patches cosmic applies to it, or the tree files that stand in for it (`modified:`). For data (the CA
--- roots, the time zones), the line says that `cosmic pack --refresh` updates it.
---
--- With no file, it reads this binary. A file is any program that `cosmic build` or `cosmic pack` wrote, or another
--- cosmic. `-` is standard input.
---
--- `list` is what `cosmic bom` alone prints. With `--json`, each component is a JSON object on its own line.
--- `licenses` prints the notices those licenses require with a copy. `cyclonedx` prints the list as a CycloneDX
--- document, or writes it to the path `-o` names. To read a file named after one of these three subcommands, pass a
--- path such as `./list`.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "list third-party components in a binary",
  usage = "[list | licenses | cyclonedx] [file|-]",
  examples = {
    { line = "", about = "list the components this binary carries" },
    { line = "--json", about = "list the components as JSON, one object per line" },
    { line = "./app", about = "list the components of the program in a file" },
    { line = "licenses", about = "print their license notices" },
    { line = "cyclonedx -o bom.json", about = "write a CycloneDX document of them" },
  },
  subcommands = {
    list = { about = "print one line per component (what `cosmic bom` alone prints)", usage = "[--json] [file|-]",
      spec = { ["--json"] = { about = "print a JSON object per component, one a line" } } },
    licenses = { about = "print the notices the components' licenses require with a copy", usage = "[file|-]" },
    cyclonedx = {
      about = "print the components as a CycloneDX document",
      usage = "[-o path] [file|-]",
      spec = { ["-o"] = { value = "path", about = "write it to path rather than to stdout", dash = "output" } },
    },
  },
}

return command
