--- `cosmic image <file|->...`: shows pictures in the terminal, and says what each is.
---
---     cosmic image photo.jpg
---     cosmic image *.png
---     cosmic fetch https://example.com/logo.png | cosmic image -
---
--- It takes PNG, JPEG, GIF and WebP, detecting the format from the bytes rather than the file name. For each file it
--- prints a line with the name, format and size in pixels, followed by the picture, no larger than the window. For an
--- animation, it shows the first frame.
---
--- kitty, Ghostty, iTerm2, WezTerm, Konsole, Warp and the terminal of cosmic's own desktop draw pictures. In any
--- other terminal, inside tmux, or when writing to a pipe or file, it prints only the text lines.
---
--- A program draws a picture with [`Image.text`].
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "show pictures in the terminal",
  usage = "<file|->...",
  examples = {
    { line = "photo.jpg", about = "show a picture, its format and its size" },
  },
}

return command
