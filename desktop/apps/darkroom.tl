--- Changes the light and the colors of a photo of the desktop, and keeps the result as a new file beside it,
--- with no side longer than 1600 pixels. The graphics card
--- draws the photo at each move of a knob; where there is none, a small copy is drawn in Teal.
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Ui = require("cosmic.ui")

local TALL <const>, SIDE_MOST <const> = 240, 1600

--- What each knob does: it stands at 0.5 where it changes nothing. `develop` says the same in Teal.
local SHADER <const> = [[
fn photo_at(place: vec2f) -> vec4f {
  let there = clamp(place, vec2f(0), vec2f(values[4], values[5]) - 1);
  return unpack4x8unorm(data[u32(there.y) * u32(values[4]) + u32(there.x)]);
}
fn color(at: vec2f) -> vec4f {
  let photo = vec2f(values[4], values[5]);
  let zoom = min(surface.size.x / photo.x, surface.size.y / photo.y);
  let place = (at - (surface.size - photo * zoom) / 2) / zoom;
  if (any(place < vec2f(0)) || any(place >= photo)) { return vec4f(0); }
  // The mean of a few, as the photo has more pixels than its place.
  let near = 0.25 / zoom;
  let pixel = (photo_at(place - near) + photo_at(place + near) + photo_at(place + vec2f(near, -near)) + photo_at(place + vec2f(-near, near))) / 4;
  var c = pixel.rgb * exp2(values[0] * 4 - 2);
  c = (c - 0.5) * exp2(values[1] * 4 - 2) + 0.5;
  c = c * vec3f(0.7 + 0.6 * values[2], 1, 1.3 - 0.6 * values[2]);
  let gray = dot(c, vec3f(0.3, 0.59, 0.11));
  return vec4f(gray + (c - gray) * values[3] * 2, pixel.a);
}
]]

--- The knobs, and where those stand that were moved.
local NAMES <const> = { "Light", "Contrast", "Warmth", "Color" }
local knobs: mut {string: number} = {}
local photos: {string} = {}
local file, said = "", ""
--- The photo as it is drawn, and a small copy for where Teal draws it.
local photo: Image.Pixels? = nil
local small: Image.Pixels? = nil

--- Where the knob `name` stands.
local function knob(name: string): number
  return knobs[name] or 0.5
end

--- `pixels` as the knobs stand.
local function develop(pixels: Image.Pixels): Image.Pixels
  local light, contrast = 2 ^ (knob("Light") * 4 - 2), 2 ^ (knob("Contrast") * 4 - 2)
  local warmth, color = knob("Warmth"), knob("Color") * 2
  local red, blue = 0.7 + 0.6 * warmth, 1.3 - 0.6 * warmth
  --- What a byte becomes before its colors are mixed.
  local step: mut {number} = {}
  for byte = 0, 255 do
    step[#step + 1] = ((byte / 255) * light - 0.5) * contrast + 0.5
  end
  local function part(value: number): integer
    return math.floor(math.max(0, math.min(255, value * 255 + 0.5)))
  end
  local out: mut {string} = {}
  local wide = pixels.width * 4
  for y = 0, pixels.height - 1 do
    local row: mut {integer} = {}
    for at = y * wide + 1, (y + 1) * wide, 4 do
      local r, g, b, a = pixels.rgba:byte(at, at + 3)
      local cr, cg, cb = step[r! + 1]! * red, step[g! + 1]!, step[b! + 1]! * blue
      local gray = cr * 0.3 + cg * 0.59 + cb * 0.11
      row[#row + 1] = part(gray + (cr - gray) * color)
      row[#row + 1] = part(gray + (cg - gray) * color)
      row[#row + 1] = part(gray + (cb - gray) * color)
      row[#row + 1] = a!
    end
    out[#out + 1] = string.char(table.unpack(row))
  end
  return { width = pixels.width, height = pixels.height, rgba = table.concat(out) }
end

--- `pixels` made `zoom` times as large, or as they are where that fails.
local function sized(pixels: Image.Pixels, zoom: number): Image.Pixels
  local width, height = math.max(1, math.floor(pixels.width * zoom)), math.max(1, math.floor(pixels.height * zoom))
  if width == pixels.width and height == pixels.height then return pixels end
  local made = Image.resize(pixels, width, height)
  return made or pixels
end

--- Whether `path` ends as a photo does.
local function is_photo(path: string): boolean
  local kind = path:lower():match("%.(%w+)$")
  return kind == "png" or kind == "jpg" or kind == "jpeg" or kind == "webp"
end

--- The photos of the desktop.
local function look(): {string}
  local found: mut {string} = {}
  local all, _ = Fs.walk(".")
  for _, path in ipairs(all or {}) do
    if is_photo(path) then found[#found + 1] = path end
  end
  return found
end

local function show(path: string)
  file, said, photo, small = path, "", nil, nil
  if path == "" then return end
  local bytes, why = Fs.read(path)
  if bytes == nil then
    said = why.message
    return
  end
  local pixels, wrong = Image.decode(bytes)
  if pixels == nil then
    said = wrong.message
    return
  end
  photo = sized(pixels, math.min(1, SIDE_MOST / math.max(pixels.width, pixels.height)))
end

local function draw(pen: Ui.Pen, _: number)
  pen:clear()
  local pixels = photo
  if pixels == nil then return end
  if pen.gpu then
    pen:shade(SHADER, { knob("Light"), knob("Contrast"), knob("Warmth"), knob("Color"), pixels.width, pixels.height }, pixels.rgba)
    return
  end
  local zoom = math.min(pen.width / pixels.width, pen.height / pixels.height)
  local little = small
  if little == nil or little.width ~= math.max(1, math.floor(pixels.width * zoom)) then
    little = sized(pixels, zoom)
  end
  small = little
  pen:pixels((pen.width - little.width) / 2, (pen.height - little.height) / 2, little.width, little.height, develop(little).rgba)
end

--- Keeps the photo as the knobs stand, no side longer than SIDE_MOST, under a name that no file has.
local function save()
  local pixels = photo
  if pixels == nil then return end
  local bytes, why = Image.encode(develop(pixels))
  if bytes == nil then
    said = why.message
    return
  end
  local base = file:gsub("%.%w+$", "")
  local count, there = 0, true
  while there do
    count = count + 1
    local status = Fs.status(base .. "-" .. tostring(count) .. ".png")
    there = status ~= nil and status.exists
  end
  local name = base .. "-" .. tostring(count) .. ".png"
  local kept, wrong = Fs.write(name, bytes)
  said = if kept == nil then wrong.message else "Kept as " .. name .. ", " .. tostring(pixels.width) .. " by " .. tostring(pixels.height) .. " pixels." end
  photos = look()
end

photos = look()
show(photos[1] or "")

Ui.run{
  title = "Darkroom",
  changed = function(path: string)
    if not is_photo(path) then return end
    photos = look()
    if path == file or file == "" then show(if file == "" then photos[1] or "" else file end) end
  end,
  draw = function(): Ui.Node
    if #photos == 0 then
      return Ui.text("There is no photo on this desktop yet. Drop one here.", "soft")
    end
    local sliders: mut {Ui.Node} = {}
    for _, name in ipairs(NAMES) do
      sliders[#sliders + 1] = Ui.slider(name, knob(name), function(value: number)
        knobs[name] = value
      end)
    end
    return Ui.column{
      Ui.choice("", photos, file, show),
      Ui.surface("the photo " .. file, TALL, draw),
      Ui.column(sliders),
      Ui.row{
        Ui.button("As it was", function()
          knobs = {}
        end),
        Ui.button("Keep a copy", save, { main = true, off = photo == nil }),
      },
      Ui.text(said, "soft"),
    }
  end,
}
