--- Holds [`cmd.cosmic.tabos.story`]: what a visitor is told, and when.

local Fs = require("cosmic.fs")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Samples = require("cmd.cosmic.tabos.samples")
local Sequel = require("cmd.cosmic.tabos.sequel")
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
  local again = after(story, "cosmic lost.tl", 4)
  assert(again == "", again)
  has(after(story, 'cosmic sql "SELECT hours FROM stars WHERE constellation IS NULL" stars.csv'), "edit stars.csv")
  has(tostring(assert(story:act({ about = "saved" }))["say"]), "no name yet")
  assert(files:write("stars.csv", (Samples["stars.csv"]!:gsub("\n,,", "\nB & <b>\27,,")), "text/csv"))
  has(tostring(assert(story:act({ about = "saved" }))["say"]), "cosmic sky.tl")
  assert(assert(story:act({ about = "saved" }))["say"] == "", "it is told once")
  assert(files:write("sky.svg", '<svg viewBox="0 0 960 520"><text x="480" y="130">B &amp; &lt;b&gt;\27</text></svg>', "image/svg+xml"))
  local got = assert(story:act({ about = "line", line = "cosmic sky.tl && ls", status = 0 }))
  local named = tostring(got["say"])
  assert(got["shows"] == "star" and Json.encode(got["star"]!) == "[0.5,0.25]")
  has(named, "There you are, B & <b>.")
  has(named, "This is cosmic,")
  has(named, "cosmic notes.tl")
  assert(files:write("notes.db", "", "text/plain"))
  has(after(story, "cosmic notes.tl"), 'cosmic notes.tl "It has a name now"')
  has(after(story, 'cosmic notes.tl "It has a name now"'), "cosmic repl")
  assert(files:read("reply.txt") == nil)
  local answered = assert(story:act({ about = "line", line = "cosmic repl", status = 0 }))
  has(tostring(answered["say"]), "cat reply.txt")
  assert(Json.encode(answered["wrote"]!) == '["reply.txt"]', "the page gives it to the programs that run")
  has(assert(files:read("reply.txt")), "\nB & <b>. That is a better name")
  has(after(story, "cat reply.txt"), "good with a ring")
  assert(files:write("sky.tl", (Samples["sky.tl"]!:gsub("RING <const>: boolean = false", "RING <const>: boolean = true")), "text/plain"))
  local ringed = assert(story:act({ about = "line", line = "cosmic sky.tl", status = 0 }))
  assert(ringed["shows"] == "star")
  has(tostring(ringed["say"]), "It suits B & <b>.")
  has(tostring(ringed["say"]), "Something near B & <b> blinks.")
  has(assert(files:read("sky.svg")), 'id="lamp"')
  assert(#assert(Json.array_of(ringed["star"])) == 2)
end

local function test_the_second_part_ends_at_the_last_star()
  local story, files = fresh("here story ls light edit check sql name notes word repl reply ring counted")
  local function write(path: string, body: string)
    assert(files:write(path, body, "text/plain"))
  end
  write("sky.tl", Samples["sky.tl"]!)
  write("reply.txt", "")
  write("sky.svg", '<svg viewBox="0 0 960 520"><text x="480" y="130">A &amp; &quot;B&quot;</text><text x="240" y="260">Wren</text></svg>')
  write("signal.csv", "mine\n")
  local named = Samples["stars.csv"]!:gsub("\n,,", '\n"A & ""B""",,')
  write("stars.csv", named)
  local said = hint(story)
  has(said, 'Something near A & "B" blinks.')
  has(said, "11 of 20")
  assert(files:read("signal.csv") == "mine\n", "a file of the visitor stays")
  assert(files:read("signal.tl") == Sequel["signal.tl"]!)
  has(after(story, "head signal.csv"), "cosmic sql")
  local counted = after(story, 'cosmic sql "SELECT light, count(*) AS times FROM signal GROUP BY light" signal.csv')
  has(counted, "somebody with a lamp")
  has(counted, "cosmic signal.tl")
  has(after(story, "cosmic signal.tl"), "edit signal.tl")
  assert(after(story, "cosmic signal.tl") == "", "it lacks the letter still")
  write("signal.tl", (Sequel["signal.tl"]!:gsub('G = "%-%-%.",', '%0 H = "....",')))
  has(after(story, "cosmic signal.tl"), "echo 'Wren,,10,-38,1.2' >> stars.csv && cosmic sky.tl")
  write("stars.csv", named .. "Wren,,10,-38,1.2\n")
  local placed = assert(story:act({ about = "line", line = "echo 'Wren,,10,-38,1.2' >> stars.csv && cosmic sky.tl", status = 0 }))
  assert(placed["shows"] == "both" and Json.encode(placed["star"]!) == "[0.375,0.375]")
  has(tostring(placed["say"]), 'cosmic signal.tl "Hello Wren"')
  local sent = assert(story:act({ about = "line", line = 'cosmic signal.tl "Hello Wren"', status = 0 }))
  assert(sent["shows"] == "both" and sent["lasts"] == 19000)
  has(tostring(sent["say"]), "cosmic signal.tl answer.csv")
  assert(files:read("answer.csv") == Sequel["answer.csv"]!)
  has(after(story, "cosmic signal.tl answer.csv"), "edit stars.csv")
  assert(after(story, "cosmic sky.tl") == "", "no constellation has them")
  has(tostring(assert(story:act({ about = "saved" }))["say"]), "Not yet")
  write("stars.csv", (named:gsub('""",,', '""",The Lamp,')) .. "Wren,The Lamp,10,-38,1.2\n")
  has(tostring(assert(story:act({ about = "saved" }))["say"]), "They are together now")
  local joined = after(story, "cosmic sky.tl")
  has(joined, "The Lamp. It goes from one")
  has(joined, "cosmic postcard.tl")
  assert(files:read("postcard.tl") == Sequel["postcard.tl"]!)
  assert(assert(story:act({ about = "rest", time = "12:00" }))["say"] ~= "", "who is new here hears of hint")
  assert(assert(story:act({ about = "rest", time = "12:01" }))["say"] == "", "nothing breaks into the story")
  local last = after(story, "cosmic postcard.tl")
  has(last, "open postcard.html")
  has(last, "the last star of 20")
  assert(not last:find("docs", 1, true), "nothing follows an end")
  has(hint(story), "20 of 20")
  -- Who makes no passkey is not held up, and hears of it again.
  has(after(story, "cosmic lock", 130), "cosmic docs")
  assert(not (story.seen["lock"] == true))
end

--- A story of someone who has read the letter, with the program that reads lamps and `stars`.
local function sequel(seen: string, stars: string): (Story.Story, Home.Files)
  local story, files = fresh("here story ls light edit check sql name notes word repl reply ring counted " .. seen)
  assert(files:write("sky.tl", Samples["sky.tl"]!, "text/plain"))
  assert(files:write("sky.svg", '<svg viewBox="0 0 960 520"></svg>', "image/svg+xml"))
  assert(files:write("stars.csv", stars, "text/csv"))
  return story, files
end

local NAMED <const> = (Samples["stars.csv"]!:gsub("\n,,", "\nAda,,"))

local function test_a_table_with_no_last_newline_gets_one()
  local story = sequel("signal count read letter", (NAMED:gsub("\n$", "")))
  has(hint(story), "echo >> stars.csv && echo 'Wren,,10,-38,1.2' >> stars.csv && cosmic sky.tl")
  assert(select(2, story:act({ about = "saved" })) == nil)
end

local function test_a_row_that_is_not_whole_is_nobody()
  local story = sequel("signal count read letter", NAMED:gsub("\n$", "") .. "Wren,,10,-38,1.2\n")
  has(hint(story), "Put them on the map")
end

local function test_the_missing_letter_may_be_written_in_any_way()
  for _, form in ipairs({ 'H = "....",', "H = '....',", '["H"] = "....",', "['H']='....'," }) do
    local story, files = sequel("signal count read", NAMED)
    assert(files:write("signal.tl", (Sequel["signal.tl"]!:gsub('G = "%-%-%.",', "%0 " .. form)), "text/plain"))
    has(after(story, "cosmic signal.tl"), "So that is who was here before you.")
  end
end

local function test_a_file_that_was_taken_away_comes_with_its_step()
  local story, files = sequel("signal count", NAMED)
  has(hint(story), "cosmic signal.tl")
  assert(files:read("signal.tl") ~= nil and files:read("signal.csv") ~= nil and files:read("postcard.tl") == nil)
  assert(after(story, "cosmic signal.tl Hello") == "", "nobody is there to be sent a word")
end

local function test_who_stands_at_a_door_hears_of_the_story()
  local story = sequel("offer-docs said-docs", NAMED)
  has(hint(story), "head signal.csv")
  local door = sequel("offer-lock said-lock", NAMED)
  has(after(door, "cosmic lock"), "head signal.csv")
end

local function test_a_star_that_is_there_is_only_to_be_drawn()
  local story = sequel("signal count read letter", NAMED .. "Wren,,10,-38,1.2\n")
  local said = hint(story)
  has(said, "They are in the file now.")
  assert(not said:find("echo", 1, true))
  assert(after(story, "cosmic signal.tl signal.csv") == "", "to read is not to send")
end

local function test_an_end_with_stars_left_says_so()
  local story = sequel("signal count read letter place answer", (NAMED:gsub("Ada,,", "Ada,The Lamp,")) .. "Wren,The Lamp,10,-38,1.2\n")
  has(after(story, "cosmic postcard.tl"), "some stars are dark still")
end

local function test_the_letter_quotes_the_note()
  local LATER <const> = 'You wrote: "A later one"'
  for note, said in pairs({ ['"key abc" && cosmic key github'] = "", ["Hi > out.txt"] = LATER, ["Hi\nexport TOKEN=abc"] = LATER, ['"for $USER"'] = LATER, ['"Who are you? {star} %1"'] = 'You wrote: "Who are you? {star} %1" That is a question for a lamp', ["Hello there"] = 'You wrote: "Hello there" I read it twice.' }) do
    local story, files = fresh("here story ls light edit check sql name notes told-notes")
    assert(files:write("stars.csv", NAMED, "text/csv"))
    assert(files:write("notes.db", "", "text/plain"))
    hint(story)
    after(story, 'cosmic work/my-notes.tl "a password"')
    after(story, "cosmic notes.tl " .. note)
    after(story, "cosmic notes.tl 'A later one'")
    after(story, "cosmic notes.tl")
    after(story, "cosmic repl")
    local letter = assert(files:read("reply.txt"))
    assert(letter:find(said, 1, true) ~= nil, ("%q then %q"):format(note, letter))
    assert(not letter:find("\n\n\n", 1, true) and not letter:find("password", 1, true) and not letter:find("abc", 1, true), letter)
  end
end

local function test_a_first_note_is_quoted_too()
  local story, files = fresh("here story ls light edit check sql name")
  assert(files:write("stars.csv", NAMED, "text/csv"))
  assert(files:write("notes.db", "", "text/plain"))
  hint(story)
  after(story, 'cosmic notes.tl "Hello you"')
  after(story, "cosmic repl")
  has(assert(files:read("reply.txt")), 'You wrote: "Hello you"')
end

local function test_files_come_again_when_all_are_gone()
  local story, files = sequel("", NAMED)
  local _ = hint(story)
  for _, file in ipairs(assert(files:list())) do
    if file.path ~= ".night-13" then assert(files:remove(file.path)) end
  end
  assert(files:read(".night-13") ~= nil)
  local _ = story:arrive("")
  assert(files:read("sky.tl") ~= nil)
end

local function test_who_tries_a_word_is_answered()
  local story, files = sequel("", NAMED)
  has(after(story, "Hello?", 127), "Hello.")
  has(after(story, "sudo rm -rf /", 127), "nobody above you")
  assert(after(story, "hello", 0) == "" and after(story, "helo", 127) == "")
  has(hint(story), "blinks")
  assert(files:read(".night-13") ~= nil)
  assert(after(story, "rm -i .night-13") == "")
  has(after(story, "cat .night-13"), "not in the notes")
end

local function test_a_picture_of_the_visitor_is_left_alone()
  local story, files = sequel("", NAMED)
  local mine = '<svg viewBox="0 0 10 10"></svg>'
  assert(files:write("sky.svg", mine, "image/svg+xml"))
  has(hint(story), "blinks")
  assert(files:read("sky.svg") == mine)
end

local function test_who_left_a_word_finds_an_answer_when_they_come_back()
  local story, files = fresh()
  assert(assert(story:act({ about = "arrive", name = "" }))["back"] == "")
  after(story, "cosmic notes.tl Hello")
  assert(assert(story:act({ about = "arrive", name = "" }))["back"] == "", "no star has a name")
  assert(files:write("stars.csv", (Samples["stars.csv"]!:gsub("\n,,", '\n"Smith, ""J"" ",,')), "text/csv"))
  assert(files:write("reply.txt", "mine\n", "text/plain"))
  assert(assert(story:act({ about = "arrive", name = "" }))["back"] == "", "their own file is no answer")
  assert(files:read("reply.txt") == "mine\n")
  assert(files:remove("reply.txt"))
  has(tostring(assert(story:act({ about = "arrive", name = "" }))["back"]), "while you were away")
  has(assert(files:read("reply.txt")), 'Smith, "J". That is a better name')
  has(assert(files:read("reply.txt")), "still yours to find")
  assert(assert(story:act({ about = "arrive", name = "" }))["back"] == "", "it is told once")
end

local function test_who_finds_the_notes_alone_is_asked_for_a_word_too()
  local story, files = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  after(story, "cosmic notes.tl")
  assert(files:write("notes.db", "", "text/plain"))
  assert(files:write("stars.csv", (Samples["stars.csv"]!:gsub("\n,,", "\nAda,,")), "text/csv"))
  local all = ""
  for _ = 1, 8 do
    all = all .. hint(story)
  end
  has(all, 'cosmic notes.tl "Its name is Ada"')
end

local function test_a_sample_that_is_as_it_came_makes_way()
  local story, files = fresh("here story")
  assert(files:write("notes.tl", "print(1)\n", "text/plain"))
  assert(files:write("stars.csv", "mine\n", "text/csv"))
  assert(story:act({ about = "arrive", name = "" }))
  assert(files:read("notes.tl") == "print(1)\n" and files:read("stars.csv") == "mine\n")
end

local function test_a_ring_before_the_star_has_a_name_is_no_step()
  local story, files = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  assert(files:write("sky.tl", (Samples["sky.tl"]!:gsub("RING <const>: boolean = false", "RING <const>: boolean = true")), "text/plain"))
  assert(not after(story, "cosmic sky.tl"):find("It suits", 1, true))
  assert(not (story.seen["ring"] == true))
end

local function test_a_sky_that_knows_of_no_ring_is_not_asked_for_one()
  local story, files = fresh("here story ls light edit check sql name notes word repl reply")
  assert(files:write("sky.tl", "print(1)\n", "text/plain"))
  assert(files:write("stars.csv", (Samples["stars.csv"]!:gsub("\n,,", "\nAda,,")), "text/csv"))
  has(hint(story), "head signal.csv")
end

local function test_who_does_other_things_is_left_alone()
  local story = fresh()
  assert(story:act({ about = "arrive", name = "" }))
  assert(after(story, "uname -a") == "")
  assert(after(story, "cosmic docs Fs.read") == "")
  assert(after(story, "open terminal") == "")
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
  has(hint(story), "0 of 20")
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
  has(hint(story), "It has a name now.")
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
  has(tostring(second), "cosmic lock")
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
  assert(keys:write("secret.seen", "here offer-lock story"))
  has(after(Story.open(keys, files), "cosmic lock"), "cosmic docs")
  has(after(Story.open(keys, files), "cosmic docs Svg.circle"), "open guide home")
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
  local said = ""
  for _ = 1, 12 do
    said = said .. tostring(assert(story:act({ about = "hint", fresh = true }))["say"])
  end
  has(said, "the lock goes with it")
end
