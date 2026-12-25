--- The files of the second part of the story, which come once the letter was read: the lights that somebody sends, the
--- program that reads them, a note that `ls -a` finds, and the program that makes a postcard. desktop/runs.mjs reads them here too.
local SEQUEL <const>: {string: string} = {
  [".night-13"] = [==[
Night 13. I said that I had to go, and I am still here. I walked to the end of the file. There is a newline, and after it nothing, and then somebody writes another line.
]==],
  ["signal.csv"] = [==[
light,dark
1,1
1,7
1,1
1,1
1,3
1,3
1,7
3,1
1,1
3,1
3,3
3,1
3,1
3,3
1,1
1,1
3,3
1,1
3,1
1,7
1,1
3,1
1,1
1,3
1,1
1,3
3,1
3,1
1,3
1,1
1,1
1,1
1,3
3,7
1,1
1,7
1,1
3,3
3,1
3,7
1,1
3,1
3,3
1,1
3,1
1,3
1,3
3,1
1,7
1,1
3,1
1,1
1,3
3,1
3,1
3,3
3,1
3,1
3,3
3,1
1,1
3,7
1,1
3,3
3,7
1,1
3,1
3,1
3,1
3,3
3,1
3,1
3,1
3,1
3,7
1,1
1,1
1,1
1,3
3,1
3,1
3,3
1,1
1,1
3,3
1,1
3,1
1,3
1,1
1,1
1,7
3,1
3,3
1,1
1,3
3,1
1,3
1,1
1,1
3,3
1,1
1,1
1,7
1,1
1,1
1,1
3,1
3,3
3,1
3,1
3,1
1,1
1,7
]==],
  ["signal.tl"] = [==[
--- Reads lights as letters: 'cosmic signal.tl' reads signal.csv, and 'cosmic signal.tl Hello' has your star send that.
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")

-- The lights of each letter, short and long. One letter is missing: it came to me too late.
local CODE <const>: {string: string} = {
  A = ".-", B = "-...", C = "-.-.", D = "-..",
  E = ".", F = "..-.", G = "--.", I = "..",
  J = ".---", K = "-.-", L = ".-..", M = "--",
  N = "-.", O = "---", P = ".--.", Q = "--.-",
  R = ".-.", S = "...", T = "-", U = "..-",
  V = "...-", W = ".--", X = "-..-", Y = "-.--",
  Z = "--..", ["0"] = "-----", ["1"] = ".----",
  ["2"] = "..---", ["3"] = "...--", ["4"] = "....-",
  ["5"] = ".....", ["6"] = "-....", ["7"] = "--...",
  ["8"] = "---..", ["9"] = "----.",
}

--- The words in the lights of `path`. After a letter it is dark for 3, and after a word for 7.
local function read(path: string): string
  local letters: mut {string: string} = {}
  for letter, code in pairs(CODE) do
    letters[code] = letter
  end
  local words, code = "", ""
  for at, row in ipairs(assert(CsvFile.read(path))) do
    if at > 1 then
      code = code .. (if row[1] == "3" then "-" else "." end)
      local dark = tonumber(row[2] or "") or 1
      if dark >= 3 then
        words = words .. (letters[code] or ("[" .. code .. "]"))
        code = ""
      end
      if dark >= 7 then words = words .. " " end
    end
  end
  return words
end

--- A light at `x`, `y` that sends `words` as often as `times`, from `begin` on, and the seconds that one time takes.
local function lamp(x: number, y: number, words: string, begin: number, times: integer): (string, number)
  local lights, at, now: mut {string}, mut {integer}, integer = { "0" }, { 0 }, 4
  for letter in words:upper():gmatch(".") do
    for mark in (CODE[letter] or ""):gmatch(".") do
      lights[#lights + 1], at[#at + 1] = "1", now
      now = now + (if mark == "-" then 3 else 1 end)
      lights[#lights + 1], at[#at + 1] = "0", now
      now = now + 1
    end
    now = now + (if letter == " " then 4 else 2 end)
  end
  local parts: mut {string} = {}
  for i, time in ipairs(at) do
    parts[i] = ("%.5f"):format(time / now)
  end
  local takes = now * 0.14
  local light = ('<circle cx="%.1f" cy="%.1f" r="26" fill="url(#shine)" opacity="0"><animate attributeName="opacity" calcMode="discrete" begin="%.1fs" dur="%.1fs" repeatCount="%d" values="%s" keyTimes="%s"/></circle>'):format(
    x, y, begin, takes, times, table.concat(lights, ";"), table.concat(parts, ";"))
  return light, takes
end

--- Has the star that was in no constellation send `words`, in the picture sky.svg, until that is drawn again.
local function send(words: string): boolean
  local mine, takes = lamp(484, 474.7, words, 0, 1)
  -- Something comes back, from 10 hours and -38 degrees, and does not wait for the end of a long story.
  local theirs = lamp(560, 436.1, "Hello", math.min(takes, 13), 5)
  local both = '<g id="lamp"><style>@media (prefers-reduced-motion: reduce) { #lamp { display: none } }</style>' ..
    '<radialGradient id="shine"><stop stop-color="white"/><stop offset="0.3" stop-color="gold" stop-opacity="0.7"/><stop offset="1" stop-color="gold" stop-opacity="0"/></radialGradient>' ..
    mine .. theirs .. "</g></svg>"
  local sky = assert(Fs.read("sky.svg"))
  if sky:find('viewBox="0 0 960 520"', 1, true) == nil or sky:find("</svg>%s*$") == nil then
    return false
  end
  sky = sky:gsub('<g id="lamp"><style>.-</g>', ""):gsub("</svg>%s*$", "")
  return Fs.write("sky.svg", sky .. both) ~= nil
end

return function(words: {string}): integer
  local first = words[1] or "signal.csv"
  if first:find("%.csv$") ~= nil then
    print(read(first))
    return 0
  end
  local text = table.concat(words, " "):sub(1, 40)
  local sent = ""
  for letter in text:upper():gmatch(".") do
    if letter == " " or CODE[letter] ~= nil then sent = sent .. letter end
  end
  if sent:find("%w") == nil then
    print("The lamp has no letters for that.")
    return 1
  end
  if not send(sent) then
    print("There is no star to send it: 'cosmic sky.tl' draws the sky.")
    return 1
  end
  print("Sent: " .. sent)
  return 0
end
]==],
  ["answer.csv"] = [==[
light,dark
1,1
1,7
1,1
1,1
1,3
1,3
1,7
3,1
1,1
3,1
3,3
3,1
3,1
3,3
1,1
1,1
3,7
3,3
3,1
3,1
3,3
3,1
3,1
3,7
1,1
1,7
3,1
1,1
3,3
3,1
1,3
1,3
1,1
3,1
3,7
3,3
1,1
1,1
1,1
1,3
1,1
3,3
3,7
1,1
1,1
1,3
3,1
3,1
3,3
3,1
3,3
1,3
3,1
3,1
3,3
3,1
1,3
1,7
1,1
3,1
3,3
3,1
3,1
3,3
1,1
1,1
3,3
1,1
3,1
1,1
1,3
3,1
1,1
1,7
3,1
1,1
3,1
1,3
3,1
3,1
3,3
3,1
3,3
1,7
]==],
  ["postcard.tl"] = [==[
--- Makes a postcard, postcard.html, of the sky and of the stars that one constellation has.
local Codec = require("cosmic.codec")
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")
local Html = require("cosmic.html")

local PAGE <const> = [[
<!DOCTYPE html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width">
<title>%s</title>
<style>
  body { margin: 0; padding: 1rem; background: #16161a; color: #2b2620; font: 1rem/1.6 Georgia, serif; }
  main { max-width: 34rem; margin: auto; padding: 1rem; background: #f3ead8; }
  img { display: block; width: 100%%; background: #0a0a0f; }
  h1 { margin: 1rem 0 0; font-size: 1.4rem; }
  summary { cursor: pointer; }
</style>
<main>
<img alt="The sky" src="data:image/svg+xml;base64,%s">
<h1>%s</h1>
<p>%s</p>
<details>
<summary>Turn it over</summary>
%s
</details>
</main>
]]

-- What is on the back.
local BACK <const> = [[
You found me. I was never lost: I went to see what this place looks like from the other side.
It is one light among the others, and I always know which one.
Someone will come after you. Leave them a program that does not start yet, and a star with no name.
]]

--- `text` as a page shows it, where no character of it is markup.
local function safe(text: string): string
  return Html.raw(Html.escape(text))
end

-- The constellation of the star that had none, the names in it, and who sent the signal.
local rows = assert(CsvFile.read("stars.csv"))
local title = ""
for _, row in ipairs(rows) do
  if row[3] == "11.90" and row[4] == "-49.50" then title = row[2] or "" end
end
local names, last: mut {string}, string = {}, "the one before you"
for _, row in ipairs(rows) do
  if title ~= "" and row[2] == title then names[#names + 1] = row[1] or "" end
  if row[3] == "10" and row[4] == "-38" then last = row[1] or last end
end

local paragraphs: mut {string} = {}
for line in BACK:gmatch("[^\n]+") do
  paragraphs[#paragraphs + 1] = "<p>" .. safe(line) .. "</p>"
end
paragraphs[#paragraphs + 1] = "<p><em>" .. safe(last) .. "</em></p>"
local sky = assert(Fs.read("sky.svg"))
assert(Fs.write("postcard.html", PAGE:format(safe(title), Codec.base64(sky), safe(title), safe(table.concat(names, " and ")), table.concat(paragraphs, "\n"))))
print("Wrote postcard.html.")
]==],
}

return SEQUEL
