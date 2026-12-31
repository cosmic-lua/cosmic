--- Writes the answers in [`testdata/machine_page/computer.txt`] again, as `cosmic machine --page` gives them now. The
--- tests hold each host of the page to this file ([`cmd/cosmic/machine_page_fixture.tl`]). Run
--- `bin/cosmic cmd/cosmic/machine_page_golden.tl` from the tree's root, and read the diff.
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Cases = require("cmd.cosmic.machine_page_fixture")

local function main()
  local function start(words: {string}, options: Child.Options): Child.Handle
    local started = Test.cosmic({ "machine", table.unpack(words) }, options)
    return assert(Child.start(started.argv, started.options))
  end
  local tmp = assert(Fs.mkdtemp("machine-page"))
  local now = Cases.answers(start, tmp, assert(Fs.read(Cases.GOLDEN)))
  assert(Fs.remove_tree(tmp))
  assert(Fs.write(Cases.GOLDEN, now))
  print("written to " .. Cases.GOLDEN)
end

main()
