--- Reads whole public test sets with cosmic and with Python, and compares what the two make of each case: the W3C's XML
--- conformance suite ([`cosmic.xml`] beside expat) and the archives of libarchive's tests ([`cosmic.tar`] and
--- [`cosmic.zip`] beside tarfile and zipfile). The cases that say most are in the tree, and the suite runs those
--- (`cosmic/*_suite_test.tl`); these are too many, or do not say that they may be copied.
---
---     bin/cosmic test/format_sets/run.tl
---
--- It exits 1 where a case differs and `differs.tl` does not list it, and where one it lists for every Python agrees,
--- so the list stays true. It needs python3 and the network; each download is held to its digest. [`.github/workflows/format-sets.yml`] runs
--- it weekly and by hand.
local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tar = require("cosmic.tar")
local Xml = require("cosmic.xml")
local Zip = require("cosmic.zip")

local DIFFERS = require("test.format_sets.differs")

local HERE <const> = "test/format_sets"

local record Set
  name: string
  url: string
  sha256: string
  --- The directory of the archive that holds the cases.
  directory: string
end

local LIBARCHIVE <const> = "2d3a853910193791ca11e71784542603e17f4924"
local SETS <const>: {Set} = {
  {
    name = "xml",
    url = "https://registry.npmjs.org/@xml-conformance-suite/test-data/-/test-data-3.0.0.tgz",
    sha256 = "27ee6fa17e4371147756d8f4d3c1463b0bfcd4ace6cd3680ee4ced2c02889795",
    directory = "package/build/dist/xmlconf",
  },
  {
    name = "archives",
    -- GitHub makes this file, and does not promise the same bytes for ever: a digest that no longer matches may be that.
    url = "https://github.com/libarchive/libarchive/archive/" .. LIBARCHIVE .. ".tar.gz",
    sha256 = "092a8a05bad714a5eeeda00d74130c0eebc9582ef29b3897f26a352adf6436d1",
    directory = "libarchive-" .. LIBARCHIVE .. "/libarchive/test",
  },
}

--- `data` with each byte that is not printable ASCII, and `\`, as `\xNN`.
local function spelled(data: string): string
  return (data:gsub("[%c\\\128-\255]", function(c: string): string
    return ("\\x%02x"):format(String.byte_at(c, 1))
  end))
end

--- The lines of the document `data`, and why it was refused, "" where it was not.
local function xml_lines(data: string): {string}, string
  local events, why = Xml.events(data)
  if events == nil then return { "refused" }, tostring(why) end
  local lines: mut {string} = {}
  for _, event in ipairs(events) do
    local line = event.kind .. " " .. spelled(event.name or event.text or "")
    if event.kind == "start" then
      local pairs_of: mut {string} = {}
      for name, value in pairs(event.attributes or {}) do
        pairs_of[#pairs_of + 1] = " " .. spelled(name) .. "=" .. spelled(value)
      end
      table.sort(pairs_of)
      line = line .. table.concat(pairs_of)
    elseif event.kind == "instruction" then
      line = line .. " " .. spelled(event.text or "")
    end
    lines[#lines + 1] = line
  end
  return lines, ""
end

--- The lines of the archive that `reader` reads, each with its time and a link's target where it is a `tar`, and why it or an entry was refused last.
local function archive_lines(reader: Stream.ArchiveReader?, refusal: Failure?, tar: boolean): {string}, string
  if reader == nil then return { "refused" }, tostring(refusal) end
  local last = ""
  local lines: mut {string} = {}
  while true do
    local entry, why = reader:next()
    if entry == false then break end
    if entry == nil then
      lines[#lines + 1], last = "refused", tostring(why)
      break
    end
    local name = spelled((entry.path:gsub("/+$", "")))
    local source, trouble = entry:open()
    local body: string? = nil
    if source ~= nil then body, trouble = Stream.read_all(source) end
    if body == nil then
      lines[#lines + 1], last = name .. " unread", tostring(trouble)
    else
      local kind = entry.kind .. (if tar and entry.linkpath ~= "" then ":" .. spelled(entry.linkpath) else "" end)
      lines[#lines + 1] = ("%s %s %d %s%s"):format(name, kind, #body, Hash.hex_sha256(body):sub(1, 16),
        if tar then " " .. tostring(entry.mtime) else "" end)
    end
  end
  return lines, last
end

local function lines_of(kind: string, data: string): {string}, string
  if kind == "xml" then return xml_lines(data) end
  if kind == "tar" then return archive_lines(Tar.reader(Stream.from_string(data)), nil, true) end
  local reader, why = Zip.open_string(data)
  return archive_lines(reader, why, false)
end

--- Fetches the sets into `dir`/sets.
local function fetch(dir: string)
  for _, set in ipairs(SETS) do
    local archive = dir .. "/" .. set.name .. ".tar.gz"
    Http.download(set.url, archive, { timeout_ns = Clock.minutes(10), roots = "mozilla", classical = true,
      digests = { sha256 = set.sha256 } })!
    Archive.extract(archive, dir .. "/sets/" .. set.name, { strip_prefix = set.directory, links = "skip" })!
  end
end

--- Compares what cosmic makes of each case in `dir` with what Python did; how many come out other than differs.tl says.
local function compare(dir: string): integer
  local reasons: mut {string: string} = {}
  local sometimes: mut {string: boolean} = {}
  for reason, names in pairs(DIFFERS.always) do
    for _, name in ipairs(names) do
      reasons[name] = reason
    end
  end
  for reason, names in pairs(DIFFERS.sometimes) do
    for _, name in ipairs(names) do
      reasons[name] = reason
      sometimes[name] = true
    end
  end
  local wrong, count = 0, 0
  for _, file in ipairs(Fs.list(dir)!) do
    local name = file:match("^(.*)%.lines$")
    if name ~= nil then
      count = count + 1
      local want = Fs.read(dir .. "/" .. file)!
      local lines, why = lines_of(name:sub(1, 3), Fs.read(dir .. "/" .. name)!)
      local got = table.concat(lines, "\n")
      local reason = reasons[name]
      reasons[name] = nil
      if got == want and reason ~= nil and not (sometimes[name] == true) then
        wrong = wrong + 1
        print(name .. " agrees, and differs.tl lists it: " .. reason)
      elseif got ~= want and reason == nil then
        wrong = wrong + 1
        print(("%s differs\n  python: %s\n  cosmic: %s\n  refusal: %s"):format(name, want:gsub("\n", "\n          "):sub(1, 1000),
          got:gsub("\n", "\n          "):sub(1, 1000), why))
      end
    end
  end
  for name in pairs(reasons) do
    wrong = wrong + 1
    print(name .. " is no case, and differs.tl lists it")
  end
  print(("%d cases compared, %d of them other than differs.tl says"):format(count, wrong))
  return wrong
end

return function(_: {string}): integer
  local dir = Fs.mkdtemp("format-sets-")!
  local _removed <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
  fetch(dir)
  local cases = dir .. "/cases"
  Fs.mkdirs(cases)!
  local python = assert(Proc.find("python3"), "python3 is not on PATH")
  local judged = Child.run({ python, "-I", HERE .. "/judge.py", dir .. "/sets", cases }, { stdin = "null",
    timeout_ns = Clock.minutes(10) })!
  if not judged.ok then return 1 end
  return if compare(cases) == 0 then 0 else 1 end
end
