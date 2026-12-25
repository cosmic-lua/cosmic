--- The files of a first visit: the stars, the program that draws them, one that someone never finished, and one that keeps
--- notes. desktop/runs.mjs reads them here too.
local SAMPLES <const>: {string: string} = {
  ["stars.csv"] = [==[
name,constellation,hours,degrees,magnitude
,,11.90,-49.50,0.85
Alkaid,Ursa Major,13.79,49.31,1.86
Mizar,Ursa Major,13.40,54.93,2.04
Alioth,Ursa Major,12.90,55.96,1.77
Megrez,Ursa Major,12.26,57.03,3.31
Phecda,Ursa Major,11.90,53.69,2.44
Merak,Ursa Major,11.03,56.38,2.37
Dubhe,Ursa Major,11.06,61.75,1.79
Betelgeuse,Orion,5.92,7.41,0.50
Bellatrix,Orion,5.42,6.35,1.64
Mintaka,Orion,5.53,-0.30,2.23
Alnilam,Orion,5.60,-1.20,1.69
Alnitak,Orion,5.68,-1.94,1.77
Saiph,Orion,5.80,-9.67,2.09
Rigel,Orion,5.24,-8.20,0.13
Segin,Cassiopeia,1.91,63.67,3.37
Ruchbah,Cassiopeia,1.43,60.24,2.68
Navi,Cassiopeia,0.95,60.72,2.47
Schedar,Cassiopeia,0.68,56.54,2.24
Caph,Cassiopeia,0.15,59.15,2.27
Denebola,Leo,11.82,14.57,2.14
Zosma,Leo,11.24,20.52,2.56
Algieba,Leo,10.33,19.84,2.08
Regulus,Leo,10.14,11.97,1.40
Deneb,Cygnus,20.69,45.28,1.25
Sadr,Cygnus,20.37,40.26,2.23
Albireo,Cygnus,19.51,27.96,3.18
Pollux,Gemini,7.76,28.03,1.14
Castor,Gemini,7.58,31.89,1.58
Alhena,Gemini,6.63,16.40,1.93
Sirius,Canis Major,6.75,-16.72,-1.46
Canopus,Carina,6.40,-52.70,-0.74
Arcturus,Boötes,14.26,19.18,-0.05
Vega,Lyra,18.62,38.78,0.03
Capella,Auriga,5.28,46.00,0.08
Procyon,Canis Minor,7.66,5.22,0.34
Achernar,Eridanus,1.63,-57.24,0.46
Altair,Aquila,19.85,8.87,0.76
Aldebaran,Taurus,4.60,16.51,0.86
Antares,Scorpius,16.49,-26.43,0.96
Spica,Virgo,13.42,-11.16,0.97
Fomalhaut,Piscis Austrinus,22.96,-29.62,1.16
Polaris,Ursa Minor,2.53,89.26,1.98
]==],
  ["sky.tl"] = [==[
--- Draws the sky. The stars come from stars.csv, and what this writes, sky.svg, is the picture behind your windows.
--- It is written in Teal: Lua, with types that are checked before it runs.
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Svg = require("cosmic.svg")

-- Change one of these, and run it again.
local LINES <const> = "dodgerblue"
local STARS <const> = "white"
local NAMES <const> = "lightskyblue"
local DUST <const> = 900
-- A ring for the star that belonged nowhere: true, or false.
local RING <const>: boolean = false

local db = assert(Sqlite.memory())
assert(CsvFile.load(db, "stars", { path = "stars.csv" }))
local drawn: mut {Svg.Node} = {
  Svg.el("radialGradient", { id = "glow" }, Svg.el("stop", { ["stop-color"] = STARS, ["stop-opacity"] = 0.3 }),
    Svg.el("stop", { offset = 1, ["stop-color"] = STARS, ["stop-opacity"] = 0 })),
}

-- The Milky Way, a band of dust: near its middle there is more.
for _ = 1, DUST do
  local x, off = 960 * math.random(), (math.random() + math.random() + math.random() - 1.5) * 150
  local y = 260 + (130 * math.sin(x / 153)) + off
  drawn[#drawn + 1] = Svg.circle(x, y, 0.2 + (0.5 * (math.random() ^ 4)), { fill = STARS, opacity = 0.5 })
end

-- Each constellation is one line through its stars, in the order of the file.
local FIGURES <const> = [[
  SELECT group_concat(round(960 * (1 - hours / 24.0), 1) || ',' || round(520 * (92 - degrees) / 155.0, 1), ' ')
  FROM (SELECT * FROM stars WHERE constellation IS NOT NULL ORDER BY rowid) GROUP BY constellation]]
for _, row in ipairs(assert(db:rows(FIGURES))) do
  drawn[#drawn + 1] = Svg.el("polyline", { points = row:text(1), fill = "none", stroke = LINES, opacity = 0.5 })
end

-- The brighter the star, the larger the dot and its glow. A magnitude is less where a star is brighter.
local stars = assert(db:rows("SELECT coalesce(name, ''), hours, degrees, magnitude, hours = 11.90 AND degrees = -49.50 FROM stars"))
for _, row in ipairs(stars) do
  local x, y = 960 * (1 - (row:number(2) / 24)), (520 * (92 - row:number(3))) / 155
  local size = 2.7 - (row:number(4) * 0.6)
  drawn[#drawn + 1] = Svg.circle(x, y, size * 5, { fill = "url(#glow)" })
  drawn[#drawn + 1] = Svg.circle(x, y, size, { fill = STARS })
  if RING and row:integer(5) == 1 then
    drawn[#drawn + 1] = Svg.el("ellipse", { cx = x, cy = y, rx = size * 3.6, ry = size * 1.2, fill = "none", stroke = "gold", transform = ("rotate(-20 %.1f %.1f)"):format(x, y) })
  end
  if size > 1.8 then
    drawn[#drawn + 1] = Svg.text(x + 9, y + 4, row:text(1), { fill = NAMES, opacity = 0.8 })
  end
end
assert(db:close())

local picture = Svg.svg(960, 520, { ["font-family"] = "system-ui", ["font-size"] = 10 }, Svg.all(drawn))
assert(Fs.write("sky.svg", Svg.render(picture)))
print("Drew sky.svg, with " .. tostring(#stars) .. " stars.")
]==],
  ["lost.tl"] = [==[
--- Looks for the star that is in no constellation. Someone began this, and never saw it run.
local CsvFile = require("cosmic.csv.file")

print("Looking...")
for _, row in ipairs(assert(CsvFile.read("stars.csv"))) do
  local name, constellation, hours = row[1] or "", row[2] or "", row[3] or ""
  if constelation == "" then
    print("Found one, at " .. hours .. " hours.")
    print(if name == "" then "It has no name." else "Its name is " .. name .. "." end)
  end
end
]==],
  ["notes.tl"] = [==[
--- Notes in a SQLite database: 'cosmic notes.tl Buy milk' adds one, 'cosmic notes.tl' lists them.
local Sqlite = require("cosmic.sqlite")

-- What stood here before you came.
local BEFORE <const> = {
  "Night 1. The sky is dark. I will draw it myself, one star for each line of a file.",
  "Night 9. There is a star in the south that is in no book. I counted twice.",
  "Night 11. I began a program to find it. It does not start, and I cannot see why.",
  "Night 12. I have to go. Whoever comes next: mend it, name the star, and leave me a word.",
}

return function(words: {string}): integer
  local db = assert(Sqlite.open("notes.db", { writable = true, create = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS note (id INTEGER PRIMARY KEY, text TEXT NOT NULL)"))
  if #assert(db:rows("SELECT id FROM note LIMIT 1")) == 0 then
    for _, text in ipairs(BEFORE) do
      assert(db:run("INSERT INTO note (text) VALUES (?1)", { text }))
    end
  end
  if #words > 0 then
    assert(db:run("INSERT INTO note (text) VALUES (?1)", { table.concat(words, " ") }))
  end
  local notes = assert(db:rows("SELECT id, text FROM note ORDER BY id"))
  for _, row in ipairs(notes) do
    print(tostring(row:integer(1)) .. ". " .. row:text(2))
  end
  assert(db:close())
  return 0
end
]==],
}

return SAMPLES
