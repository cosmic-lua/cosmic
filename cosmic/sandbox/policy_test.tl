--- What [`cosmic.sandbox.policy`] reads of the host to tell which files a mount shows.

local Fs = require("cosmic.fs")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")

--- The files behind a device are those of each loop device it is made of, found through a partition and through the
--- devices of a target; one that lists itself ends.
local function test_backing_files_reads_the_devices_a_device_is_made_of(tmp: string)
  local base = assert(sys.realpath(tmp))
  for _, dir in ipairs({ "loop0/loop", "loop0/loop0p1", "loop1/loop", "dm-0/slaves", "dm-1/slaves", "sda/slaves" }) do
    assert(Fs.mkdirs(base .. "/" .. dir))
  end
  assert(Fs.write(base .. "/loop0/loop/backing_file", "/images/a b.img\n"))
  assert(Fs.write(base .. "/loop1/loop/backing_file", "/images/two.img\n"))
  assert(sys.symlink("../../loop0/loop0p1", base .. "/dm-0/slaves/loop0p1"))
  assert(sys.symlink("../../loop1", base .. "/dm-0/slaves/loop1"))
  assert(sys.symlink("../../dm-0", base .. "/dm-1/slaves/dm-0"))
  assert(sys.symlink("../../dm-1", base .. "/dm-1/slaves/dm-1"))
  assert(sys.symlink("dm-1", base .. "/253:1"))
  local function files(name: string): string
    local found: mut {string} = {}
    for _, file in ipairs(rules.backing_files(base .. "/" .. name)) do
      found[#found + 1] = file
    end
    table.sort(found)
    return table.concat(found, "|")
  end
  assert(files("loop0/loop0p1") == "/images/a b.img", files("loop0/loop0p1"))
  assert(files("253:1") == "/images/a b.img|/images/two.img", files("253:1"))
  assert(files("sda") == "" and files("missing") == "", files("sda"))
end
