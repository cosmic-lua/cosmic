--- The pictures a chat's line names (cmd/cosmic/agent_named.tl).

local Named = require("cmd.cosmic.agent_named")

local function test_names_as_terminals_write_them_and_as_people_do()
  local cases: {string: string} = {
    ["what is in shot.png?"] = "shot.png",
    ["shot.png"] = "shot.png",
    ["/home/me/a\\ b\\(1\\).JPG and '/tmp/c d.webp', please"] = "/home/me/a b(1).JPG|/tmp/c d.webp",
    ["what's in \"my cat.gif\" (and dog.jpeg)?"] = "my cat.gif|dog.jpeg",
    ["compare a.png a.png b.png."] = "a.png|b.png",
    ["the .png files, notes.txt and x.png.txt"] = "",
    ["it's the user's 'thing"] = "",
    ["C:\\"] = "",
    [""] = "",
  }
  for line, want in pairs(cases) do
    local got = table.concat(Named.pictures(line), "|")
    assert(got == want, ("%s: %s"):format(line, got))
  end
end
