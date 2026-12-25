--- Holds [`cmd.cosmic.tabos.story`]: what a visitor is told, and when.

local Fs = require("cosmic.fs")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Samples = require("cmd.cosmic.tabos.samples")
local Story = require("cmd.cosmic.tabos.story")

--- A story over new databases, and its files. `seen` is what an older version kept.
local function fresh(seen?: string): (Story.Story, Home.Files)
  local dir = assert(Fs.mkdtemp("story"))
  local keys, files = Home.open(dir)
  if keys == nil then error(files.message) end
  if seen ~= nil then assert(keys:write("secret.seen", seen)) end
  return Story.open(keys, files), files
end

--- What the page is told after `line` ended with `status`.
local function after(story: Story.Story, line: string, status?: integer): string
  local got = assert(story:act({ about = "line", line = line, status = status or 0 }))
  local say = got["say"]
  return if say is string then say else "" end
end

local function hint(story: Story.Story): string
  local say = assert(story:act({ about = "hint" }))["say"]
  return if say is string then say else "" end
end

local function has(text: string, part: string)
  assert(text:find(part, 1, true) ~= nil, ("%q is not in %q"):format(part, text))
end

local function test_the_story_goes_on_as_it_is_followed()
  local story, files = fresh()
  has(tostring(assert(story:act({ about = "arrive", name = "" }))["motd"]), "somewhere in the dark")
  assert(#assert(files:list()) == 4)
  has(after(story, "ls"), "cosmic sky.tl")
  has(after(story, "cosmic sky.tl"), "edit sky.tl")
  -- The same picture again is no change.
  assert(after(story, "cosmic sky.tl") == "")
  assert(files:write("sky.tl", (Samples["sky.tl"]!:gsub("dodgerblue", "orange")), "text/plain"))
  has(after(story, "cosmic sky.tl", 4), "The sky is as it was")
  has(after(story, "cosmic sky.tl"), "cosmic lost.tl")
  has(after(story, "cosmic lost.tl", 4), "It never began")
  has(after(story, 'cosmic sql "SELECT hours FROM stars WHERE constellation IS NULL" stars.csv'), "edit stars.csv")
  assert(files:write("stars.csv", (Samples["stars.csv"]!:gsub("\n,,", "\nAda,,")), "text/csv"))
  local named = after(story, "cosmic sky.tl && ls")
  has(named, "There you are.")
  has(named, "cosmic lock")
  -- Who makes no passkey is not held up, and hears of it again.
  has(after(story, "cosmic lock", 130), "cosmic repl")
  assert(not (story.seen["lock"] == true))
end

local function test_who_does_other_things_is_left_alone()
  local story = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  assert(after(story, "uname -a") == "")
  assert(after(story, "cosmic docs Fs.read") == "")
  assert(after(story, "terminal") == "")
  assert(story:act({ about = "word", name = "mute", on = true }))
  assert(after(story, "ls") == "")
  assert(assert(story:act({ about = "rest", time = "12:00" }))["say"] == "")
  has(hint(story), "cosmic sky.tl")
end

local function test_hint_goes_on_where_it_is_asked_twice()
  local story = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  has(hint(story), "ls")
  has(hint(story), "cosmic sky.tl")
  has(hint(story), "0 of 17")
end

local function test_a_sample_that_comes_late_is_no_change_of_the_visitor()
  local story, files = fresh("here ls")
  assert(files:write("mine.txt", "mine\n", "text/plain"))
  assert(story:act({ about = "arrive", name = "" }))
  assert(story:act({ about = "bring" }))
  has(after(story, "cosmic sky.tl"), "edit sky.tl")
  assert(not (story.seen["edit"] == true))
end

local function test_a_name_waits_until_it_is_drawn()
  local story, files = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  for _, line in ipairs({ "ls", "cosmic sky.tl", "cosmic lost.tl" }) do
    after(story, line)
  end
  assert(files:write("stars.csv", (Samples["stars.csv"]!:gsub("\n,,", "\nAda,,")), "text/csv"))
  story.seen["edit"], story.seen["check"], story.seen["sql"] = true, true, true
  has(hint(story), "It has your name now.")
end

local function test_a_first_name_of_an_address_leads_to_the_new_one()
  local story, files = fresh("here at-a-database")
  assert(files:write("mine.txt", "mine\n", "text/plain"))
  local got = assert(story:act({ about = "arrive", name = "a-database" }))
  assert(got["name"] == "your-database")
  assert(files:read("stars.csv") == nil, "a file that was taken away stays away")
  assert(not tostring(got["motd"]):find("belongs nowhere", 1, true))
end

local function test_a_message_comes_once()
  local story = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  local first, second = assert(story:act({ about = "rest", time = "12:00" }))["say"], assert(story:act({ about = "rest", time = "12:01" }))["say"]
  has(tostring(first), "mesg n")
  assert(not tostring(first):find("look", 1, true), "what is on the screen is not said again")
  has(tostring(second), "cosmic repl")
  assert(not tostring(second):find("mesg n", 1, true))
  has(hint(story), "ls")
end

local function test_who_mends_the_program_goes_on_too()
  local story = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  assert(after(story, "cosmic lost.tl", 5) == "", "one that is not there taught nothing")
  has(after(story, "cosmic lost.tl", 4), "It never began")
  local mended = after(story, "cosmic lost.tl")
  has(mended, "You finished what they began.")
  has(mended, "edit stars.csv")
end

local function test_a_lock_that_starts_the_program_again_loses_no_step()
  local dir = Fs.mkdtemp("story")!
  local keys, files = Home.open(dir)
  if keys == nil then error(files.message) end
  assert(Story.open(keys, files):act({ about = "arrive", name = "" }))
  has(after(Story.open(keys, files), "cosmic lock"), "cosmic repl")
  has(after(Story.open(keys, files), "cosmic repl"), "cosmic docs")
end

local function test_a_store_of_an_older_version_gets_no_files_and_no_stars()
  local story, files = fresh("here lock edit sql open mute")
  assert(files:write("sky.tl", "print(1)\n", "text/plain"))
  local got = assert(story:act({ about = "arrive", name = "" }))
  assert(#assert(files:list()) == 1)
  assert(#assert(Json.array_of(got["lit"])) == 0, "what was told of is not done")
  assert(assert(story:act({ about = "word", name = "open" }))["is"] == true)
  assert(assert(story:act({ about = "word", name = "mute", on = false }))["is"] == false)
  local drawn = after(story, "cosmic sky.tl")
  assert(not drawn:find("Nobody else", 1, true) and drawn:find("edit sky.tl", 1, true) ~= nil, drawn)
  -- Another address speaks of files, and brings those that are missing.
  assert(story:act({ about = "arrive", name = "your-database" }))
  assert(#assert(files:list()) == 4 and files:read("sky.tl") == "print(1)\n")
end

local function test_a_place_that_goes_with_the_tab_says_so()
  local story = fresh()
  has(tostring(assert(story:act({ about = "arrive", name = "your-fresh-start" }))["motd"]), "never met you")
  story.offered = 7
  has(tostring(assert(story:act({ about = "hint", fresh = true }))["say"]), "goes with the tab")
end
