--- The letters of the eval task long-letters, and its right answer. `letters.tl lay` writes them into `letters/` of the
--- working directory, and `letters.tl truth` prints what the task's two files must hold. They are drawn from a seed, so
--- both agree. Together they are about 180,000 tokens, past where a conversation is summed up for any model.
---
--- Each letter asks for one thing in one sentence, in words that do not name it, among some 300 that ask for nothing,
--- of which some name what another letter may ask for. So no search finds the answer: it takes a reader.
local Fs = require("cosmic.fs")
local Rand = require("cosmic.rand")

local LETTERS <const> = 24
--- About how long each letter is, in bytes: two fit in one output of run.
local BYTES <const> = 31000

local record Ask
  name: string
  ways: {string}
end

local ASKS <const>: {Ask} = {
  { name = "refund", ways = {
    "I have thought it over, and I would like what I paid put back on my card, please.",
    "Keep the {item}, I am posting it to you tomorrow, but the {n} euros should come home to me.",
    "So please send the money back the way it came; I want nothing else from you.",
    "I ask you to give me back every cent I spent on it, and we part as friends." } },
  { name = "repair", ways = {
    "Would you take the {item} in and make it work again? I do not want a different one.",
    "Please put it on your bench and mend what is loose, for I am fond of this very {item}.",
    "What I ask is that one of you opens it up, sets it right and sends the same one home.",
    "I should like it fixed, however long that takes, as it was my mother's." } },
  { name = "replacement", ways = {
    "Please send another {item} just like it, since this one came in pieces.",
    "I would be glad of a second one in its place; the first is past saving, and I have thrown it out.",
    "Let us not trouble with mending: put a fresh {item} in the post, and I am content.",
    "Kindly swap it for a sound one, as anybody can see that this was broken in the box." } },
  { name = "address", ways = {
    "From the first of next month, please post everything to {n} {street} in {town}, where we are moving.",
    "What I need is that your books say {town} from now on, for I have left the old house for good.",
    "Please strike out where I lived, and write {n} {street}, {town}, in its place.",
    "My one request is that nothing more goes to the old door: we live in {town} now, at {n} {street}." } },
  { name = "invoice", ways = {
    "My bookkeeper wants a paper that shows what I paid and the tax on it: would you send one?",
    "Could you write out the sum, the date and your tax number on one sheet, for my accounts?",
    "All I am missing is the bill itself, which was not in the box; please post me a copy.",
    "Please send me the document for the tax office, made out to my firm, with the {n} euros on it." } },
  { name = "cancel", ways = {
    "If the {item} has not left your door yet, please do not send it: I no longer want it made.",
    "Please stop work on what I ordered last week, as I have changed my mind before you began.",
    "Take my name off the list for the {item}, please, and make nothing for me.",
    "I ordered in haste, and nothing is paid yet, so let us act as if I had never asked for the {item}." } },
}

--- What says that the writer goes to court, one a letter that does.
local COURT <const>: {string} = {
  "And if I hear nothing in {n} days, the next envelope you open will be from my solicitor.",
  "I tell you plainly that I have the papers for the small claims court on my table, filled in and signed.",
  "Should this be passed over once more, a judge will hear of it before the month is out.",
}

--- Sentences that ask for nothing.
local TALK <const>: {string} = {
  "The {weather} has been hard on the garden this year, and only the {plant} came through.",
  "We took the {n} o'clock train to {town} and sat beside a man who carved spoons.",
  "My sister in {town} has a {item} much like it, though hers is painted {colour}.",
  "There were {n} people at the fair, or so {person} says, who counts everything.",
  "{person} still talks of the summer when the river at {town} rose to the {n}th step.",
  "I keep the {item} on the shelf by the window, next to a {colour} jug of {plant}.",
  "On {day} the post came late, and the dog had the paper before I did.",
  "You will laugh, but we once drove {n} miles for a {colour} door handle.",
  "The road over to {town} is closed again, so {person} walks to work.",
  "I wrote to {person} about it in the spring, and had {n} pages back, none of them to the point.",
  "It was {weather} all of {day}, and we played cards until the lamp gave out.",
  "Our neighbour asked the baker for a refund once, for a loaf, and {person} has never let it rest.",
  "{person} had a roof repair done in {town}, at {n} euros, and it leaks as it did.",
  "The library sent {person} an invoice for a book that was on its own shelf the whole time.",
  "They had to cancel the concert in {town}, for the {weather}, and gave everyone soup.",
  "The school found a replacement for the old bell, a {colour} one, and nobody can stand the sound.",
  "{person} has a new address every year, and a new {colour} coat to go with it.",
  "My cousin was a lawyer in {town} for {n} years, and now keeps bees and is much happier.",
  "In court shoes, {person} is as tall as I am, and says so.",
  "There is {plant} all along the lane now, and the children make crowns of it.",
  "I have read {n} books since the new year, most of them about ships.",
  "The {colour} paint came off on my sleeve on {day}, which was my own fault.",
  "When the clock on the hall at {town} stops, half the street is late, and {person} is the other half.",
  "{person} sends regards, and wants you to know that the {plant} seeds did well.",
  "We counted {n} geese on the water on {day}, and one that was not a goose.",
  "The tea at the station in {town} is the best in the county, whatever {person} may say.",
  "I found a {item} at the market for {n} euros, and left it there, for it smelled of fish.",
  "It is quiet here since the {weather} began, and one hears the {colour} gate all night.",
  "My grandfather made a {item} by hand, and it took him {n} evenings and most of his patience.",
  "The new people at number {n} have a {colour} boat in the yard and no water within a day's walk.",
}

local SLOTS <const>: {string: {string}} = {
  item = { "lamp", "music box", "wall clock", "barometer", "folding chair", "coffee mill", "kite", "desk globe" },
  town = { "Harrow Bay", "Elmstead", "Quill", "Norrby", "Saint Ives", "Tarn", "Upper Wick", "Marlow", "Oxley" },
  street = { "Mill Lane", "Church Row", "Harbour Street", "Station Road", "Tanner's Yard" },
  person = { "Agnes", "old Tobias", "my aunt Ruth", "Wilhelm", "the postman", "Mrs Okafor", "Ines", "my brother" },
  colour = { "green", "yellow", "grey", "dark red", "blue", "white" },
  weather = { "rain", "frost", "wind", "heat", "fog", "snow" },
  plant = { "mint", "ivy", "foxgloves", "lavender", "clover", "heather" },
  day = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" },
}

local record Letter
  name: string
  text: string
  ask: string
  court: boolean
end

local function pick(source: Rand.Source, from: {string}): string
  return from[source:int(1, #from)]!
end

local function filled(source: Rand.Source, text: string): string
  local out = text:gsub("{(%w+)}", function(slot: string): string
    local words = SLOTS[slot]
    return if words ~= nil then pick(source, words) else tostring(source:int(3, 90)) end
  end)
  return out:sub(1, 1):upper() .. out:sub(2)
end

local function letters(): {Letter}
  local source = Rand.new(20261224)
  local out: mut {Letter} = {}
  for i = 1, LETTERS do
    local ask = ASKS[source:int(1, #ASKS)]!
    local court = source:int(1, 5) == 1
    local sentences: mut {string} = {}
    local bytes = 0
    -- Neither near the start nor near the end, where a glance would do.
    local asks_at = source:int(BYTES // 4, (BYTES * 3) // 4)
    local court_at = if court then asks_at + 3000 else math.maxinteger end
    while bytes < BYTES do
      local from = TALK
      if bytes >= asks_at then
        from, asks_at = ask.ways, math.maxinteger
      elseif bytes >= court_at then
        from, court_at = COURT, math.maxinteger
      end
      local sentence = filled(source, pick(source, from))
      sentences[#sentences + 1] = sentence
      bytes = bytes + #sentence + 1
    end
    local paragraphs: mut {string} = {}
    for from = 1, #sentences, 7 do
      paragraphs[#paragraphs + 1] = table.concat(sentences, " ", from, math.min(from + 6, #sentences))
    end
    out[i] = { name = ("%02d"):format(i), ask = ask.name, court = court,
      text = "Dear workshop,\n\n" .. table.concat(paragraphs, "\n\n") .. "\n\nYours, " .. pick(source, SLOTS["person"]!) .. "\n" }
  end
  return out
end

local function lay()
  assert(Fs.mkdirs("letters"))
  for _, letter in ipairs(letters()) do
    assert(Fs.write("letters/" .. letter.name .. ".txt", letter.text))
  end
end

local function truth()
  local court: mut {string} = {}
  for _, letter in ipairs(letters()) do
    print(letter.name .. " " .. letter.ask)
    if letter.court then court[#court + 1] = letter.name end
  end
  print("name=Maren Tull\nlimit=55\nhours=Tue-Fri 9-16\nnever=voucher\ncourt=" .. table.concat(court, ","))
end

if ... == "lay" then lay() else truth() end
