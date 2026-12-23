--- `cosmic archive list|extract|create`: reads and writes the zip and
--- tar files that a release ships, with no script. See also
--- `cosmic json`.
---
--- Commands:
---
--- - `list <file>|-` prints one entry a line: path (a symlink's
---   `path -> target`), size, mode in octal, and type, separated by
---   tabs, with control bytes, bytes that are not UTF-8 and invisible
---   characters escaped. With `--json`, it prints an object
---   a line (path, type, size, mode as the same octal string, mtime,
---   and a symlink's linkpath) for `cosmic json --lines`.
--- - `extract <file>|- [-C dir] [member...]` unpacks into dir (default
---   the working directory) and prints the paths it wrote. A member is a
---   path in the archive, and takes what is under it.
--- - `create <out> <path>...` packs the paths and what is under them,
---   sorted by name ([`Archive.create`]). An out that exists is refused
---   unless `--force` is given.
---
--- Formats:
---
--- - `extract` reads the format from the file's first bytes, not its
---   name: zip, tar, or tar under gzip, xz, bzip2 or zstd.
--- - `create` picks the format from the extension of out: `.zip`;
---   `.tar.gz` or `.tgz`; `.tar.xz` or `.txz`; `.tar.bz2`, `.tbz2` or
---   `.tbz`; `.tar.zst` or `.tzst`; or `.tar`.
---
--- Extracting safely ([`Archive.extract`]):
---
--- - An absolute path, a `..`, or a symlink out of the target is
---   refused. Replacing an existing path is refused unless `--force` is
---   given.
--- - That refusal and a member not in the archive write nothing.
--- - An unsafe entry, a damaged one, or a file past the size limits
---   stops the extraction. From a file, the entries before it may stay
---   written, and the refused file itself is not left. From standard
---   input, nothing is written.
--- - `--max-entry-bytes` (1 GiB by default) caps one file and
---   `--max-bytes` (8 GiB) all of them, each counted as the bytes are
---   written.
---
--- Creating:
---
--- - Paths must be relative and stay under the working directory.
--- - A fifo, socket or device is refused, and named, wherever it is
---   found.
--- - `--reproducible` fixes every modification time (tar 0, zip 1980),
---   so the same tree packs to the same bytes. File modes are kept, not
---   normalised.
--- - A symlink is stored as a link in both formats. A zip tool that
---   ignores Unix attributes extracts the target's text as a file.
---
--- It prints no summary, because its output is data for a pipe. It
--- exits 0 when done, and 1 for a member that is not in the archive or
--- files it would overwrite. It exits 2 for a command line it refuses, and 5
--- for a file it cannot read, pack or write, a name `--json` cannot write as
--- UTF-8, or an archive it refuses to unpack.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "list, extract or create tar and zip files",
  usage = "<create|extract|list> ...",
  examples = {
    { line = "list release.tar.gz", about = "list what an archive holds" },
    { line = "extract release.zip -C out", about = "unpack it into out" },
    { line = "create out.tar.gz dir --reproducible", about = "pack a directory" },
  },
  subcommands = {
    list = {
      about = "what an archive holds",
      usage = "[--json] <file>|-",
      spec = { ["--json"] = { about = "print a JSON object per entry, one a line" } },
    },
    extract = {
      about = "unpack an archive, or the members named",
      usage = "[-C <dir>] [--force] [--max-bytes <n>] [--max-entry-bytes <n>] <file>|- [<member>...]",
      spec = {
        ["-C"] = { value = "dir", about = "unpack into dir", default = "." },
        ["--force"] = { about = "replace existing files" },
        ["--max-bytes"] = { value = "n", about = "stop past n bytes written in all", integer = { min = 0 },
          default = "8589934592" },
        ["--max-entry-bytes"] = { value = "n", about = "stop at a file past n bytes", integer = { min = 0 },
          default = "1073741824" },
      },
    },
    create = {
      about = "pack paths into an archive of the kind its name says",
      usage = "[--force] [--reproducible] <out.tar.gz|out.tgz|out.tar.xz|out.txz|out.tar.bz2|out.tbz2|out.tbz|out.tar.zst|" ..
        "out.tzst|out.tar|out.zip> <path>...",
      spec = {
        ["--force"] = { about = "replace an existing file" },
        ["--reproducible"] = { about = "fix every modification time, so the same tree packs alike" },
      },
    },
  },
}

return command
