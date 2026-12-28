--- `cosmic qr [options] [text...]` (or `cosmic qr read [file|-]`): prints the QR code for a text, to show an address
--- to a phone with nothing installed. The text is the given words, joined by spaces. With no words, `cosmic qr` reads
--- standard input and strips one trailing newline. If the text starts with `-`, or with the word `read`, put it after
--- `--` (`cosmic qr -- -x`, `cosmic qr -- read me`).
---
---     cosmic qr https://example.com/
---     echo https://example.com/ | cosmic qr --invert
---     cosmic qr --svg -o code.svg --level H https://example.com/
---
--- Drawing:
---
--- - By default, `cosmic qr` prints the code for the terminal in half blocks (`▀`, `▄`, `█`), two rows of
---   modules per line. It adds the standard quiet zone of four modules (`--border N`, 0 to 16).
--- - The blocks show the light modules by default, for light text on a dark background, which is the common terminal.
---   `--invert` draws the dark modules instead, for a light background or paper. A reader needs dark modules on
---   light, so if a phone does not read the code, try the other one.
--- - `--ascii` draws each module as `##` or two spaces, one line for each row, for a font with no block characters.
--- - `--svg` draws an SVG image. It is 8 pixels for each module (`--scale N`, 1 to 1000), with a `viewBox`, so it
---   shows at that size and scales without blur. Without `-o`, `cosmic qr` refuses text whose first word is `-` or
---   ends in `.svg`, because it looks like an output name. Pass `-o -` to draw it.
--- - `-o <file>` writes the drawing to `<file>` instead of standard output.
--- - `--level L|M|Q|H` sets the error correction level (default M, where 15% of the code can be lost).
---
--- Reading:
---
--- `cosmic qr read [file|-]` reads a code back from the file or standard input and prints its text followed by a
--- newline (`cosmic qr hello | cosmic qr read` prints `hello`). It reads the text or SVG that `cosmic qr` drew,
--- inverted or not and with any quiet zone, and corrects what its level allows. It reads those drawings only, not
--- photos or other programs' images. A program draws and reads its own codes with [`cosmic.qr`].
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "draw a QR code, or read one back",
  usage = "[options] [--] [text...] | read [file|-]",
  examples = {
    { line = "https://example.com/", about = "draw a QR code in the terminal" },
    { line = "--svg -o code.svg https://example.com/", about = "write an SVG image" },
    { line = "read code.svg", about = "read one back" },
    { line = "-- read me", about = "draw a code for the text \"read me\"" },
  },
  subcommands = {
    draw = {
      typed = "",
      -- A line that names no command runs this one, so its usage is the verb's.
      usage = "[options] [--] [text...] | read [file|-]",
      about = "draw the code of the text, or of standard input",
      spec = {
        ["--level"] = { value = "level", about = "set the error correction level", choices = { "L", "M", "Q", "H" },
          default = "M" },
        ["--max-version"] = { moved = "a program bounds the code with Qr.encode's max_version" },
        ["--border"] = { value = "n", about = "set the light border (quiet zone) in modules",
          integer = { min = 0, max = 16 }, default = "4" },
        ["--invert"] = { about = "draw the dark modules, for a light terminal or paper" },
        ["--ascii"] = { about = "draw with `##` and spaces, not block characters" },
        ["--color"] = { about = "paint black on white with ANSI escapes, readable on light or dark terminals" },
        ["--svg"] = { about = "draw an SVG image, not text" },
        ["-o"] = { value = "file", about = "write the drawing to the file", dash = "output" },
        ["--scale"] = { value = "n", about = "with --svg, set pixels per module", integer = { min = 1, max = 1000 }, default = "8" },
        ["--title"] = { moved = "a program titles the image with Qr.svg's title" },
        ["--read"] = { moved = "`cosmic qr read [file|-]` reads a code back" },
      },
    },
    read = {
      usage = "[file|-]",
      about = "read back a code `cosmic qr` drew, from a file or standard input",
    },
  },
}

return command
