// The guide: what cosmic does, each part shown by a command that runs. 
/** The files of a first visit, which the commands read. One is written again when a command wants it and it is gone. */
export const SAMPLES = {
  'stars.csv': String.raw`name,constellation,hours,degrees,magnitude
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
`,
  'sky.tl': String.raw`--- Draws stars.csv as a map of the sky. SQLite reads the file, and the picture is SVG.
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Svg = require("cosmic.svg")

local WIDTH <const>, HEIGHT <const> = 960, 520

local db = assert(Sqlite.memory())
assert(CsvFile.load(db, "stars", { path = "stars.csv" }))

local drawn: mut {Svg.Node} = { Svg.rect(0, 0, WIDTH, HEIGHT, { fill = "#0a0a0a" }) }

-- Each constellation is one line through its stars, in the order of the file.
local FIGURES <const> = [[
  SELECT group_concat(round(960 * (1 - hours / 24.0), 1) || ',' || round(520 * (92 - degrees) / 155.0, 1), ' ')
  FROM (SELECT * FROM stars ORDER BY rowid) GROUP BY constellation]]
for _, row in ipairs(assert(db:rows(FIGURES))) do
  drawn[#drawn + 1] = Svg.el("polyline", { points = row:text(1), fill = "none", stroke = "#009fff", opacity = 0.6 })
end

-- The brighter the star, the larger the dot. The brightest have names.
for _, row in ipairs(assert(db:rows("SELECT name, hours, degrees, magnitude FROM stars"))) do
  local x = WIDTH * (1 - (row:number(2) / 24))
  local y = (HEIGHT * (92 - row:number(3))) / 155
  local size = 4 - (row:number(4) * 0.9)
  drawn[#drawn + 1] = Svg.circle(x, y, size, { fill = "#fafafa" })
  if size > 2.6 then
    drawn[#drawn + 1] = Svg.text(x + 9, y + 4, row:text(1), { fill = "#97c4ff" })
  end
end
assert(db:close())

local picture = Svg.svg(WIDTH, HEIGHT, { ["font-family"] = "system-ui", ["font-size"] = 12 }, Svg.all(drawn))
assert(Fs.write("sky.svg", Svg.render(picture)))
print("Drew sky.svg from stars.csv")
`,
  'oops.tl': String.raw`--- Finds the faintest star. It has two mistakes: run it, and read what cosmic says.
local CsvFile = require("cosmic.csv.file")

print("Looking for the faintest star")
local faintest, most = "none", 0.0
for _, row in ipairs(assert(CsvFile.read("stars.csv"))) do
  local magnitude = tonumber(row[5])
  if magnitude > most then
    faintest, most = row[1]!, magnitude
  end
end
print("It is " .. faintst)
`,
  'notes.tl': String.raw`--- Notes in a SQLite database: 'cosmic notes.tl Buy milk' adds one, 'cosmic notes.tl' lists them.
local Sqlite = require("cosmic.sqlite")

return function(words: {string}): integer
  local db = assert(Sqlite.open("notes.db", { writable = true, create = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS note (id INTEGER PRIMARY KEY, text TEXT NOT NULL)"))
  if #words > 0 then
    assert(db:run("INSERT INTO note (text) VALUES (?1)", { table.concat(words, " ") }))
  end
  for _, row in ipairs(assert(db:rows("SELECT id, text FROM note ORDER BY id"))) do
    print(row:integer(1), row:text(2))
  end
  assert(db:close())
  return 0
end
`,
};
