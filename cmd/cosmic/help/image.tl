--- `cosmic image <file|->...`: shows pictures in the terminal, and says what each is.
---
---     cosmic image photo.jpg
---     cosmic image *.png
---     cosmic fetch https://example.com/logo.png | cosmic image -
---
--- It takes PNG, JPEG, GIF and WebP, and finds which by the bytes, not
--- by the name. For each file it prints a line with the name, the format and the
--- size in pixels, and under it the picture, no larger than the
--- window. Of an animation it shows the first frame.
---
--- kitty, Ghostty, iTerm2, WezTerm, Konsole, Warp and the terminal of
--- cosmic's own desktop draw pictures. In any other, inside tmux, and into a pipe or a file, it
--- prints the lines alone.
---
--- A program draws one with [`Image.text`].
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
