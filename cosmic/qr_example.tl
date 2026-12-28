--- Worked examples for [`cosmic.qr`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See the `examples` table in doc/design.md.

local Qr = require("cosmic.qr")

local record Example end

--- Encodes an address at the default level M, picking the smallest version that holds it and the mask with the lowest
--- penalty. Text longer than a version allows returns nil and a Failure instead of raising.
function Example.encode()
  local code = assert(Qr.encode("https://example.com/"))
  print(code.version, code.size, code.level, code.mask)
  assert(code.version == 2 and code.size == 25 and code.level == "M")

  local small, why = Qr.encode(string.rep("a", 100), { level = "H", max_version = 5 })
  print(small, why)
  assert(small == nil and why.message == "qr: the text is 100 bytes, and a version 5 code at level H holds 44")
end

--- UTF-8 goes in as its bytes, which is how phones read it back. Every
--- module outside the code is light: its quiet zone, drawn here.
function Example.dark()
  local code = assert(Qr.encode("café ☕", { level = "Q" }))
  local lines: mut {string} = {}
  for y = -1, code.size do
    local line: mut {string} = {}
    for x = -1, code.size do
      line[#line + 1] = if Qr.dark(code, x, y) then "##" else "  " end
    end
    lines[#lines + 1] = table.concat(line)
  end
  print(table.concat(lines, "\n"))
  assert(#lines == code.size + 2 and Qr.dark(code, 0, 0) and not Qr.dark(code, -1, 0))
end

--- A code for a terminal: half blocks, two rows of modules a line, with
--- the quiet zone. Left as it is, it suits light text on a dark ground;
--- `invert` suits dark text on a light ground, and `ascii` a terminal with
--- no block characters. [`Qr.size`] is the side drawn, in modules.
function Example.text()
  local code = assert(Qr.encode("https://example.com/"))
  local text = Qr.text(code)
  print(text)
  local side = Qr.size(code)
  local _, lines = text:gsub("\n", "")
  assert(side == 33 and lines == (side + 1) // 2)

  local small = Qr.text(code, { quiet = 1, invert = true, ascii = true })
  local _, rows = small:gsub("\n", "")
  assert(rows == Qr.size(code, 1))
  assert(small:sub(1, 2) == "  " and small:find("##", 1, true) ~= nil)
end

--- An image for a page: an SVG with the quiet zone included, 8 pixels a
--- module unless `scale` says otherwise, which scales without blurring.
--- The title is what a screen reader says.
function Example.svg()
  local code = assert(Qr.encode("https://example.com/"))
  local svg = Qr.svg(code, { scale = 4, dark = "#101418", light = "none", title = "example.com" })
  print(svg:sub(1, 120))
  assert(svg:find('width="132" height="132" viewBox="0 0 33 33"', 1, true) ~= nil)
  assert(svg:find("<rect", 1, true) == nil and svg:find("<title>example.com</title>", 1, true) ~= nil)
end

--- Read back a code a terminal or a page shows: text [`Qr.text`] drew,
--- either way round, with or without its quiet zone, or an SVG [`Qr.svg`]
--- drew. A photo is no drawing: read it with a camera's own reader.
function Example.decode_text()
  local code = assert(Qr.encode("https://example.com/"))
  local read = assert(Qr.decode_text(Qr.text(code, { invert = true, quiet = 1 })))
  print(read.text, read.code.version, read.code.level)
  assert(read.text == "https://example.com/" and read.corrected == 0)
  assert(assert(Qr.decode_text(Qr.svg(code))).text == "https://example.com/")

  local none, why = Qr.decode_text("not a code\n")
  print(none, why)
  assert(none == nil and why.message ~= "")
end

--- Modules as rows of booleans, true where dark: [`Qr.rows`] gives them,
--- and [`Qr.decode`] reads them, mending what the level allows. Here a
--- square of modules is spoiled, and level H's error correction mends it.
function Example.decode()
  local code = assert(Qr.encode("mended", { level = "H" }))
  local rows: mut {{boolean}} = {}
  for y, row in ipairs(Qr.rows(code, 0)) do
    local spoiled: mut {boolean} = {}
    for x, dark in ipairs(row) do
      spoiled[#spoiled + 1] = dark ~= (x >= 10 and x < 15 and y >= 10 and y < 15)
    end
    rows[#rows + 1] = spoiled
  end
  local read = assert(Qr.decode(rows))
  print(read.text, read.corrected)
  assert(read.text == "mended" and read.corrected > 0)
end

return Example
