--- `cosmic archive` (cmd/cosmic/archive.tl), run in this process with its
--- input and output stood in for: list (text and `--json`, each
--- format, standard input), extract (members, `-C`, `--force`, and the
--- refusals of a path that escapes), create and its round trip. Its
--- archives are built here with the modules' own writers. The exit
--- statuses and the absence of a summary, which only a process of
--- its own shows, are in cmd/cosmic/archive_tool_test.tl.

local bare_fixture = require("internal.build.bare_fixture")
local Archive = require("cosmic.archive")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")
local Test = require("cosmic.test")
local Zip = require("cosmic.zip")
local sys = require("cosmic.sys")
local archive = require("cmd.cosmic.archive")
local support = require("internal.build.test_support_fixture")
local ShapeFixture = require("internal.build.shape_fixture")

--- The fields of [`cosmic.fs`], for a test that stands in for its functions
--- a while.
local fs_fields = Fs as {string:any} -- checked: cast_refused

--- One line of `list --json`. `mtime` is a `number`, which
--- keeps an integer and a float apart where `integer` would read 5.0 as 5.
local record Row
  path: string
  type: string
  size: integer
  mode: string
  mtime: number
  linkpath: string?
end
local ROW <const> = Shape.record_of("Row")

--- `list --json`'s lines, each checked against [`Row`].
local function rows_of(text: string): {Row}
  return ShapeFixture.lines(text, ROW.spec)
end

--- One run: `words` after `cosmic archive`, `stdin` standing in for
--- standard input (bytes, or a Reader for input that is not to be held
--- whole), and `out_ok` false for a standard output that fails.
local function run(words: {string}, stdin?: string | Stream.Reader, out_ok?: boolean): bare_fixture.Ran
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return archive.run(bare_fixture.argv("archive", words), {
      out = io.out,
      err = io.err,
      stdin = function(): Stream.Reader?, string
        if stdin == nil then return nil, "no standard input in this test" end
        if stdin is string then return Stream.from_string(stdin), "" end
        return stdin as Stream.Reader, "" -- checked: cast_refused
      end,
    })
  end, { out_fails = if out_ok == false then "no space left" else nil end })
end

local record Member
  path: string
  body: string
  link: string
  dir: boolean
end

local function file_member(path: string, body: string): Member
  return { path = path, body = body, link = "", dir = false }
end

local function dir_member(path: string): Member
  return { path = path, body = "", link = "", dir = true }
end

local function link_member(path: string, target: string): Member
  return { path = path, body = "", link = target, dir = false }
end

--- A tar at `path`, gzipped when `gzip`, holding `members`.
local function make_tar(path: string, members: {Member}, gzip?: boolean): string
  local sink = assert(Stream.create(path))
  local w: Tar.Writer
  if gzip == true then
    w = Tar.writer(Stream.transform_writer(sink, (assert(Compress.encoder("gzip")))))
  else
    w = Tar.writer(sink)
  end
  for _, m in ipairs(members) do
    if m.dir then
      assert(w:add_dir(m.path))
    elseif m.link ~= "" then
      assert(w:add_symlink(m.path, m.link))
    else
      assert(w:add_file(m.path, m.body))
    end
  end
  assert(w:close())
  return path
end

local function make_zip(path: string, members: {Member}): string
  local w = Zip.writer((assert(Stream.create(path))))
  for _, m in ipairs(members) do
    if m.dir then
      assert(w:add_dir(m.path))
    else
      assert(w:add_file(m.path, m.body))
    end
  end
  assert(w:close())
  return path
end

local SAMPLE: {Member} = {
  dir_member("proj"),
  file_member("proj/a.txt", "alpha"),
  file_member("proj/sub/b.txt", "bravo!"),
  file_member("top.txt", "top"),
}

--- Each format's archive of `SAMPLE`, by a name that says nothing
--- about it: the format is read from the bytes.
local function each_format(tmp: string): {string:string}
  return {
    zip = make_zip(tmp .. "/one.bin", SAMPLE),
    tar = make_tar(tmp .. "/two.bin", SAMPLE),
    ["tar.gz"] = make_tar(tmp .. "/three.zip", SAMPLE, true),
  }
end

local function test_list_prints_path_size_mode_and_type_for_each_format(tmp: string)
  for format, path in pairs(each_format(tmp)) do
    local ran = run({ "list", path })
    assert(ran.code == 0 and ran.err == "", format .. ": " .. ran.err)
    local rows: mut {{string}} = {}
    for line in ran.out:gmatch("[^\n]+") do
      local cells: mut {string} = {}
      for cell in (line .. "\t"):gmatch("([^\t]*)\t") do
        cells[#cells + 1] = cell
      end
      assert(#cells == 4, format .. ": " .. line)
      rows[#rows + 1] = cells
    end
    assert(#rows == 4, format .. ": " .. ran.out)
    local top = support.nth(rows, 1)
    assert(support.nth(top, 1) == "proj" or support.nth(top, 1) == "proj/", format .. ": " .. support.nth(top, 1))
    assert(top[4] == "dir", format)
    local second = support.nth(rows, 2)
    assert(second[1] == "proj/a.txt" and second[2] == "5" and second[4] == "file",
      format .. ": " .. table.concat(second, "|"))
    assert(support.nth(rows, 3)[1] == "proj/sub/b.txt" and support.nth(rows, 3)[2] == "6", format)
    assert(support.nth(rows, 4)[1] == "top.txt" and support.nth(rows, 4)[2] == "3", format)
    local year = support.nth(support.nth(rows, 4), 3)
    assert(year:match("^%d%d%d%d$"), year)
  end
end

local function test_list_json_is_an_object_a_line_for_each_format(tmp: string)
  for format, path in pairs(each_format(tmp)) do
    local ran = run({ "list", "--json", path })
    assert(ran.code == 0 and ran.err == "", format .. ": " .. ran.err)
    local rows = rows_of(ran.out)
    assert(#rows == 4, format .. ": " .. ran.out)
    assert(rows[2].path == "proj/a.txt" and rows[2].size == 5 and rows[2].type == "file", format)
    assert(rows[2].mode == "0644" and math.type(rows[2].mtime) == "integer", format)
    assert(support.nth(rows, 1).type == "dir", format)
  end
end

local function test_list_json_of_an_empty_archive_prints_nothing(tmp: string)
  local path = make_zip(tmp .. "/empty.zip", {})
  local ran = run({ "list", "--json", path })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "", ran.out)
  assert(run({ "list", path }).out == "")
end

local function test_list_shows_a_symlink_and_escapes_a_name(tmp: string)
  local path = make_tar(tmp .. "/l.tar", { file_member("t.txt", "x"), link_member("ln", "t.txt"),
    file_member("odd\tname\n", "y"), file_member("a\u{202E}b\u{E9}", "z") })
  local ran = run({ "list", path })
  assert(ran.code == 0, ran.err)
  assert(ran.out:find("ln -> t.txt\t0\t", 1, true), ran.out)
  assert(ran.out:find("odd\\tname\\n\t1\t", 1, true), ran.out)
  assert(ran.out:find("a\\xE2\\x80\\xAEb\u{E9}\t1\t", 1, true), ran.out)
  local json = rows_of(run({ "list", "--json", path }).out)
  assert(support.nth(json, 2).linkpath == "t.txt" and support.nth(json, 2).type == "symlink")
  assert(support.nth(json, 3).path == "odd\tname\n")
end

local function test_list_reads_standard_input(tmp: string)
  local path = make_tar(tmp .. "/in.tar", SAMPLE, true)
  local bytes = assert(Fs.read(path))
  local ran = run({ "list", "-" }, bytes)
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(ran.out:find("proj/a.txt\t5\t", 1, true), ran.out)
  local json = run({ "list", "--json", "-" }, bytes)
  assert(json.code == 0 and json.out:find('"proj/a.txt"', 1, true) ~= nil, json.out)
end

local function test_list_and_extract_read_a_tgz_and_a_zip_from_standard_input(tmp: string)
  local formats: {string:string} = {
    zip = make_zip(tmp .. "/s.zip", SAMPLE),
    tgz = make_tar(tmp .. "/s.tgz", SAMPLE, true),
    tar = make_tar(tmp .. "/s.tar", SAMPLE),
  }
  for format, path in pairs(formats) do
    local bytes = assert(Fs.read(path))
    local listed = run({ "list", "-" }, bytes)
    assert(listed.code == 0 and listed.err == "", format .. ": " .. listed.err)
    assert(listed.out:find("proj/sub/b.txt\t6\t", 1, true), format .. ": " .. listed.out)
    local dest = tmp .. "/from-" .. format
    local ran = run({ "extract", "-", "-C", dest }, bytes)
    assert(ran.code == 0 and ran.err == "", format .. ": " .. ran.err)
    assert(assert(Fs.read(dest .. "/proj/sub/b.txt")) == "bravo!", format)
    assert(assert(Fs.read(dest .. "/top.txt")) == "top", format)
  end
end

local function test_list_spools_no_temporary_file_for_a_tar_stream_but_does_for_a_zip(tmp: string)
  local made = 0
  local real_mkdtemp = Fs.mkdtemp
  local patched = fs_fields
  patched.mkdtemp = function(prefix: string): (string) | (nil, Failure)
    made = made + 1
    return real_mkdtemp(prefix)
  end
  local ok, err = pcall(function(): string
    for _, gzip in ipairs({ false, true }) do
      local bytes = assert(Fs.read(make_tar(tmp .. "/t.tar", SAMPLE, gzip)))
      local ran = run({ "list", "-" }, bytes)
      assert(ran.code == 0 and ran.out:find("top.txt", 1, true) ~= nil, ran.err)
    end
    assert(made == 0, "a tar stream was written to a temporary file")
    local zip = assert(Fs.read(make_zip(tmp .. "/z.zip", SAMPLE)))
    local ran = run({ "list", "-" }, zip)
    assert(ran.code == 0 and ran.out:find("top.txt", 1, true) ~= nil, ran.err)
    assert(made == 1, "a zip needs its file")
    return ""
  end)
  patched.mkdtemp = real_mkdtemp
  assert(ok, err)
end

--- A file of `mib` MiB that deflate cannot shrink, so the .tar.gz
--- holds about as many bytes as it has.
local function write_big_tgz(path: string, mib: integer): integer
  local block: mut {string} = {}
  local state = 12345 -- fixed seed: the same bytes on every run
  for i = 1, 1 << 16 do
    state = (state * 1103515245 + 12345) & 0x7fffffff
    block[i] = string.char((state >> 16) & 255)
  end
  local chunk = table.concat(block)
  local rounds = mib * 16
  local left = rounds
  local sink = assert(Stream.create(path))
  local w = Tar.writer(Stream.transform_writer(sink, (assert(Compress.encoder("gzip")))))
  local body: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      if left == 0 then return false end
      left = left - 1
      return chunk
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  assert(w:add_file("big.bin", body, { size = #chunk * rounds }))
  assert(w:close())
  return #chunk * rounds
end

local function test_list_of_a_large_piped_tar_gz_keeps_memory_bounded(tmp: string)
  local total = write_big_tgz(tmp .. "/big.tar.gz", 24)
  collectgarbage()
  collectgarbage()
  local base = collectgarbage("count")
  -- Every read of standard input is preceded by a full collection and a
  -- sample of live memory: a run that held the input whole would show
  -- all of it at once.
  local inner = assert(Stream.open(tmp .. "/big.tar.gz"))
  local reads = 0
  local peak = 0.0
  local piped: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
      collectgarbage()
      peak = math.max(peak, collectgarbage("count"))
      reads = reads + 1
      return inner:read(max_bytes)
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return inner:close() end,
  }
  local ran = run({ "list", "-" }, piped)
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(ran.out:find("big.bin\t" .. tostring(total) .. "\t", 1, true), ran.out)
  assert(reads >= 100, "standard input was read " .. tostring(reads) .. " times")
  local grown = (peak - base) / 1024
  assert(grown < 4, ("memory grew %.1f MiB listing %d MiB"):format(grown, total >> 20))
end

local function test_an_unknown_format_or_a_missing_file_is_refused(tmp: string)
  local text = tmp .. "/notes.tar.gz"
  assert(Fs.write(text, "just some words, whatever its name says\n"))
  local ran = run({ "list", text })
  assert(ran.code == 5 and ran.out == "", ran.out)
  assert(ran.err:find("cosmic: archive: ", 1, true) == 1, ran.err)
  assert(ran.err:find("not a recognized archive format", 1, true), ran.err)
  local extracted = run({ "extract", text, "-C", tmp .. "/out" })
  assert(extracted.code == 5 and not assert(Fs.status(tmp .. "/out/notes")).exists, extracted.err)
  local missing = run({ "list", tmp .. "/nothing.zip" })
  assert(missing.code == 5 and missing.err:find("nothing.zip", 1, true) ~= nil, missing.err)
  local truncated = tmp .. "/cut.tar.gz"
  local whole = assert(Fs.read(make_tar(tmp .. "/whole.tar.gz", SAMPLE, true)))
  assert(Fs.write(truncated, whole:sub(1, #whole - 12)))
  assert(run({ "list", truncated }).code == 5)
end

local function test_extract_unpacks_each_format_into_the_directory(tmp: string)
  for format, path in pairs(each_format(tmp)) do
    local dest = tmp .. "/out-" .. format
    local ran = run({ "extract", path, "-C", dest })
    assert(ran.code == 0 and ran.err == "", format .. ": " .. ran.err)
    assert(assert(Fs.read(dest .. "/proj/a.txt")) == "alpha", format)
    assert(assert(Fs.read(dest .. "/proj/sub/b.txt")) == "bravo!", format)
    assert(assert(Fs.read(dest .. "/top.txt")) == "top", format)
    assert(ran.out:find("proj/a.txt\n", 1, true) and ran.out:find("top.txt\n", 1, true), ran.out)
  end
end

local function test_members_select_a_file_or_everything_under_a_directory(tmp: string)
  local path = make_tar(tmp .. "/m.tar", SAMPLE)
  local one = run({ "extract", path, "-C", tmp .. "/one", "top.txt" })
  assert(one.code == 0, one.err)
  assert(assert(Fs.read(tmp .. "/one/top.txt")) == "top")
  assert(not assert(Fs.status(tmp .. "/one/proj")).exists)
  local tree = run({ "extract", path, "-C", tmp .. "/two", "./proj/", "top.txt" })
  assert(tree.code == 0, tree.err)
  assert(assert(Fs.read(tmp .. "/two/proj/sub/b.txt")) == "bravo!")
  assert(assert(Fs.read(tmp .. "/two/top.txt")) == "top")
  -- A name is a whole path or a directory, not a prefix of a name.
  local prefix = run({ "extract", path, "-C", tmp .. "/three", "pro" })
  assert(prefix.code == 1 and prefix.err:find("no such member: pro", 1, true) ~= nil, prefix.err)
  assert(not assert(Fs.status(tmp .. "/three/proj")).exists)
end

local function test_a_missing_member_writes_nothing_and_exits_1(tmp: string)
  local path = make_zip(tmp .. "/z.zip", SAMPLE)
  local ran = run({ "extract", path, "-C", tmp .. "/o", "top.txt", "nope.txt" })
  assert(ran.code == 1 and ran.out == "", ran.out)
  assert(ran.err:find(path .. ": no such member: nope.txt", 1, true), ran.err)
  assert(not assert(Fs.status(tmp .. "/o/top.txt")).exists)
end

local function test_extract_reads_standard_input(tmp: string)
  local bytes = assert(Fs.read(make_zip(tmp .. "/s.zip", SAMPLE)))
  local ran = run({ "extract", "-", "-C", tmp .. "/o", "top.txt" }, bytes)
  assert(ran.code == 0, ran.err)
  assert(assert(Fs.read(tmp .. "/o/top.txt")) == "top")
end

--- `--max-entry-bytes` and `--max-bytes` cap what extract writes, from a file and from standard input alike;
--- a file within them is written.
local function test_extract_takes_its_size_limits(tmp: string)
  local members = { file_member("a.txt", "12345"), file_member("b.txt", "6789") }
  local tar = make_tar(tmp .. "/s.tar", members)
  local one = run({ "extract", "--max-entry-bytes", "4", tar, "-C", tmp .. "/one" })
  assert(one.code == 5 and one.err:find("max_entry_bytes", 1, true) ~= nil, one.err)
  local piped = run({ "extract", "--max-entry-bytes", "4", "-", "-C", tmp .. "/piped" }, assert(Fs.read(tar)))
  assert(piped.code == 5 and piped.err:find("max_entry_bytes", 1, true) ~= nil, piped.err)
  local all = run({ "extract", "--max-bytes", "8", tar, "-C", tmp .. "/all" })
  assert(all.code == 5 and all.err:find("max_bytes", 1, true) ~= nil, all.err)
  local fits = run({ "extract", "--max-bytes", "9", "--max-entry-bytes", "5", tar, "-C", tmp .. "/fits" })
  assert(fits.code == 0 and assert(Fs.read(tmp .. "/fits/b.txt")) == "6789", fits.err)
  local negative = run({ "extract", "--max-bytes", "-1", tar })
  assert(negative.code == 2 and negative.err:find("usage: cosmic archive extract", 1, true) ~= nil, negative.err)
end

local function test_a_missing_member_of_standard_input_names_it_so(tmp: string)
  -- A missing member of standard input is named "standard input", not
  -- "-": a zip there is spooled to a file first, a tar is streamed.
  local zip = assert(Fs.read(make_zip(tmp .. "/s.zip", SAMPLE)))
  local from_zip = run({ "extract", "-", "-C", tmp .. "/oz", "nope.txt" }, zip)
  assert(from_zip.code == 1 and
      from_zip.err:find("standard input: no such member: nope.txt", 1, true) ~= nil, from_zip.err)
  assert(from_zip.err:find("-: no such member", 1, true) == nil, from_zip.err)
  local tar = assert(Fs.read(make_tar(tmp .. "/s.tar", SAMPLE)))
  local from_tar = run({ "extract", "-", "-C", tmp .. "/ot", "nope.txt" }, tar)
  assert(from_tar.code == 1 and
      from_tar.err:find("standard input: no such member: nope.txt", 1, true) ~= nil, from_tar.err)
  assert(from_tar.err:find("-: no such member", 1, true) == nil, from_tar.err)
end

--- Nothing may land outside `dest`, whatever an archive says: `probe`
--- is where an escape would put a file.
local function refused(path: string, tmp: string, probe: string, why: string)
  local dest = tmp .. "/dest"
  local ran = run({ "extract", "--force", path, "-C", dest })
  assert(ran.code == 5, why .. ": exited " .. tostring(ran.code) .. " " .. ran.err)
  assert(ran.err:find("cosmic: archive: ", 1, true) == 1, ran.err)
  assert(not assert(Fs.status(probe)).exists, why .. ": wrote " .. probe)
end

local function test_a_dot_dot_member_is_refused_in_tar_and_zip(tmp: string)
  refused(make_tar(tmp .. "/a.tar", { file_member("../escape.txt", "x") }), tmp,
    tmp .. "/escape.txt", "tar ..")
  refused(make_tar(tmp .. "/b.tar", { file_member("sub/../../escape.txt", "x") }), tmp,
    tmp .. "/escape.txt", "tar nested ..")
  refused(make_zip(tmp .. "/c.zip", { file_member("../escape.txt", "x") }), tmp,
    tmp .. "/escape.txt", "zip ..")
end

local function test_an_absolute_member_is_refused(tmp: string)
  local target = tmp .. "/absolute.txt"
  refused(make_tar(tmp .. "/a.tar.gz", { file_member(target, "x") }, true), tmp, target, "tar")
  refused(make_zip(tmp .. "/b.zip", { file_member(target, "x") }), tmp, target, "zip")
end

local function test_a_symlink_out_of_the_target_is_refused(tmp: string)
  refused(make_tar(tmp .. "/a.tar", { link_member("out", "../../elsewhere") }), tmp,
    tmp .. "/dest/out", "a link out")
  refused(make_tar(tmp .. "/b.tar", { link_member("abs", "/etc") }), tmp,
    tmp .. "/dest/abs", "an absolute link")
  -- A file written through a link the archive just made would escape.
  refused(make_tar(tmp .. "/c.tar", { link_member("d", "."), file_member("d/../../up.txt", "x") }),
    tmp, tmp .. "/up.txt", "through a link")
  local through = tmp .. "/through"
  assert(Fs.mkdirs(through))
  local ran = run({ "extract", make_tar(tmp .. "/d.tar",
    { link_member("l", "sub"), file_member("l/f.txt", "x") }), "-C", through })
  assert(not assert(Fs.status(through .. "/sub/f.txt")).exists, ran.err)
end

local function test_extract_will_not_overwrite_without_force(tmp: string)
  local path = make_tar(tmp .. "/o.tar", SAMPLE)
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest .. "/proj"))
  assert(Fs.write(dest .. "/proj/a.txt", "mine"))
  local ran = run({ "extract", path, "-C", dest })
  assert(ran.code == 1 and ran.out == "", ran.out)
  assert(ran.err:find("would overwrite 1 existing path", 1, true), ran.err)
  assert(ran.err:find("proj/a.txt", 1, true) and ran.err:find("--force", 1, true), ran.err)
  assert(assert(Fs.read(dest .. "/proj/a.txt")) == "mine")
  assert(not assert(Fs.status(dest .. "/top.txt")).exists, "nothing is written on a refusal")
  local forced = run({ "extract", "--force", path, "-C", dest })
  assert(forced.code == 0, forced.err)
  assert(assert(Fs.read(dest .. "/proj/a.txt")) == "alpha")
  assert(assert(Fs.read(dest .. "/top.txt")) == "top")
  -- Only what a selection would write is looked at.
  local narrow = run({ "extract", path, "-C", dest, "proj/sub" })
  assert(narrow.code == 1 and narrow.err:find("proj/sub/b.txt", 1, true) ~= nil, narrow.err)
  assert(not narrow.err:find("top.txt", 1, true), narrow.err)
end

local function test_a_directory_that_exists_is_not_a_clash(tmp: string)
  local path = make_tar(tmp .. "/d.tar", SAMPLE)
  assert(Fs.mkdirs(tmp .. "/dest/proj/sub"))
  local ran = run({ "extract", path, "-C", tmp .. "/dest", "proj/sub" })
  assert(ran.code == 0, ran.err)
  assert(assert(Fs.read(tmp .. "/dest/proj/sub/b.txt")) == "bravo!")
end

--- A tree to pack, under `tmp/src`.
local function make_tree(tmp: string): string
  local src = tmp .. "/src"
  assert(Fs.mkdirs(src .. "/tree/sub"))
  assert(Fs.mkdirs(src .. "/tree/empty"))
  assert(Fs.write(src .. "/tree/z.txt", "zed"))
  assert(Fs.write(src .. "/tree/a.txt", "aye"))
  assert(Fs.write(src .. "/tree/sub/m.txt", "em"))
  assert(Fs.write(src .. "/loose.txt", "loose"))
  return src
end

--- `words` run in `dir`, which `archive` resolves paths against.
local function in_dir(dir: string, words: {string}): bare_fixture.Ran
  local here = assert(Fs.absolute("."))
  assert(sys.chdir(dir))
  local ok, ran = pcall(run, words)
  assert(sys.chdir(here))
  assert(ok, ran)
  return ran as bare_fixture.Ran -- checked: cast_refused
end

local function names(path: string): {string}
  local out: mut {string} = {}
  for line in run({ "list", path }).out:gmatch("[^\n]+") do
    out[#out + 1] = assert(line:match("^([^\t]*)"), line)
  end
  return out
end

local function test_create_a_zip_sorts_its_entries_and_round_trips(tmp: string)
  local src = make_tree(tmp)
  local ran = in_dir(src, { "create", tmp .. "/out.zip", "tree", "loose.txt" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  local expected = { "loose.txt", "tree", "tree/a.txt", "tree/empty", "tree/sub", "tree/sub/m.txt",
    "tree/z.txt" }
  assert(ran.out == table.concat(expected, "\n") .. "\n", ran.out)
  local listed = names(tmp .. "/out.zip")
  for index, name in ipairs(expected) do
    assert(listed[index] == name or listed[index] == name .. "/", tostring(listed[index]) .. " ~= " .. name)
  end
  local back = run({ "extract", tmp .. "/out.zip", "-C", tmp .. "/back" })
  assert(back.code == 0, back.err)
  assert(assert(Fs.read(tmp .. "/back/tree/a.txt")) == "aye")
  assert(assert(Fs.read(tmp .. "/back/tree/sub/m.txt")) == "em")
  assert(assert(Fs.read(tmp .. "/back/loose.txt")) == "loose")
  do
    assert(assert(Fs.status(tmp .. "/back/tree/empty")).is_dir)
  end
end

local function test_create_streams_a_large_file_into_a_zip_in_bounded_memory(tmp: string)
  local src = tmp .. "/src"
  assert(Fs.mkdirs(src))
  local line = "streamed into the archive a chunk at a time\n"
  local chunk = string.rep(line, 65536 // #line + 1)
  local rounds = 320 -- about 20 MiB
  local sink = assert(Stream.create(src .. "/big.txt"))
  for _ = 1, rounds do
    assert(sink:write(chunk))
  end
  assert(sink:close())
  local total = #chunk * rounds
  collectgarbage()
  collectgarbage()
  local base = collectgarbage("count")
  -- Every read the run makes of a source file is preceded by a full
  -- collection and a sample of live memory: a run that read the file
  -- whole would hold all of it at once, and one that never opened it
  -- as a Stream would make no read at all.
  local real_open = Stream.open
  local reads = 0
  local peak = 0.0
  local patched = Stream as {string:any} -- checked: cast_refused
  patched.open = function(path: string): (Stream.Reader) | (nil, Failure)
    local opened, why = real_open(path)
    if opened == nil then return nil, why end
    if path:sub(-7) ~= "big.txt" then return opened end
    local inner: Stream.Reader = opened
    local wrapped: Stream.Reader = { -- checked: literal_shape
      read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
        collectgarbage()
        peak = math.max(peak, collectgarbage("count"))
        reads = reads + 1
        return inner:read(max_bytes)
      end,
      close = function(_self: Stream.Reader): (true) | (nil, Failure) return inner:close() end,
    }
    return wrapped
  end
  local ok, ran = pcall(in_dir, src, { "create", tmp .. "/out.zip", "big.txt" })
  patched.open = real_open
  assert(ok, ran)
  local made = ran as bare_fixture.Ran -- checked: cast_refused
  assert(made.code == 0 and made.err == "", made.err)
  assert(reads >= rounds // 2, "the file was read " .. tostring(reads) .. " times")
  -- Reading the file whole would hold all of it, and its deflated copy.
  local grown = (peak - base) / 1024
  assert(grown < 4, ("memory grew %.1f MiB packing %d MiB"):format(grown, total >> 20))
  local r = assert(Zip.open(tmp .. "/out.zip"))
  local entries = assert(r:entries())
  assert(#entries == 1 and entries[1].size == total)
  local body = assert(entries[1]:open())
  local seen = 0
  while true do
    local got, why = body:read(1 << 16)
    assert(got ~= nil, tostring(why))
    if got == false then
      break
    end
    seen = seen + #got
  end
  assert(seen == total)
  assert(r:close())
end

--- Runs `create` of `out` from `src` with every [`Stream.open`] of a
--- ".txt" file counted, and each read past the end given `extra` more
--- bytes when it is not "" (a file that grows as it is read). Returns
--- the run, the opens and the closes the archive made.
local function create_counting(src: string, out: string, extra: string): bare_fixture.Ran, integer, integer
  local real_open = Stream.open
  local opens = 0
  local closes = 0
  local patched = Stream as {string:any} -- checked: cast_refused
  patched.open = function(path: string): (Stream.Reader) | (nil, Failure)
    local opened, why = real_open(path)
    if opened == nil then return nil, why end
    if path:sub(-4) ~= ".txt" then return opened end
    opens = opens + 1
    local inner: Stream.Reader = opened
    local grown = false
    local wrapped: Stream.Reader = { -- checked: literal_shape
      read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
        local got, trouble = inner:read(max_bytes)
        if got == false and extra ~= "" and grown ~= true then
          grown = true
          return extra
        end
        if got == nil then return nil, trouble end
        return got
      end,
      close = function(_self: Stream.Reader): (true) | (nil, Failure)
        closes = closes + 1
        return inner:close()
      end,
    }
    return wrapped
  end
  local ok, ran = pcall(in_dir, src, { "create", out, "tree" })
  patched.open = real_open
  assert(ok, ran)
  return ran as bare_fixture.Ran, opens, closes -- checked: cast_refused
end

local function test_create_closes_every_file_it_opens(tmp: string)
  local src = make_tree(tmp)
  for _, name in ipairs({ "out.zip", "out.tar.gz" }) do
    local ran, opens, closes = create_counting(src, tmp .. "/" .. name, "")
    assert(ran.code == 0, ran.err)
    assert(opens > 0 and opens == closes, name .. ": " .. tostring(opens) .. " opened, " ..
        tostring(closes) .. " closed")
  end
end

local function test_create_of_a_file_that_grew_fails_and_leaves_no_archive(tmp: string)
  local src = make_tree(tmp)
  for _, name in ipairs({ "grew.zip", "grew.tar.gz" }) do
    local out = tmp .. "/" .. name
    local ran, opens, closes = create_counting(src, out, "grown")
    assert(ran.code == 5 and (ran.err:find("bytes, not", 1, true) or ran.err:find("bytes as it was read", 1, true)) ~= nil,
      name .. ": " .. ran.err)
    assert(opens > 0 and opens == closes, name)
    assert(not assert(Fs.status(out)).exists, name .. ": a failed create left an archive behind")
  end
end

local function test_create_a_gzip_tar_round_trips_with_a_symlink(tmp: string)
  local src = make_tree(tmp)
  assert(Fs.symlink("a.txt", src .. "/tree/link"))
  for _, out in ipairs({ "out.tar.gz", "OUT.TGZ" }) do
    local ran = in_dir(src, { "create", tmp .. "/" .. out, "./tree/", "loose.txt" })
    assert(ran.code == 0 and ran.err == "", ran.err)
    assert(ran.out:find("tree/link\n", 1, true), ran.out)
    local dest = tmp .. "/back-" .. out
    local back = run({ "extract", tmp .. "/" .. out, "-C", dest })
    assert(back.code == 0, back.err)
    assert(assert(Fs.read(dest .. "/tree/z.txt")) == "zed")
    assert(assert(Fs.readlink(dest .. "/tree/link")) == "a.txt")
    assert(assert(Fs.read(dest .. "/loose.txt")) == "loose")
  end
  assert(run({ "list", tmp .. "/out.tar.gz" }).out:find("tree/link -> a.txt\t", 1, true))
end

local function test_reproducible_packs_the_same_bytes_whatever_the_times(tmp: string)
  local src = make_tree(tmp)
  for _, out in ipairs({ "r.zip", "r.tar.gz" }) do
    assert(in_dir(src, { "create", "--reproducible", tmp .. "/1-" .. out, "tree" }).code == 0)
    assert(Fs.set_mtime(src .. "/tree/a.txt", 1234567890))
    assert(in_dir(src, { "create", "--reproducible", tmp .. "/2-" .. out, "tree" }).code == 0)
    assert(assert(Fs.read(tmp .. "/1-" .. out)) == assert(Fs.read(tmp .. "/2-" .. out)), out)
    assert(Fs.set_mtime(src .. "/tree/a.txt", 1700000000))
    assert(in_dir(src, { "create", tmp .. "/3-" .. out, "tree" }).code == 0)
    assert(assert(Fs.read(tmp .. "/3-" .. out)) ~= assert(Fs.read(tmp .. "/1-" .. out)), out)
  end
end

local function test_create_refuses_what_it_cannot_name(tmp: string)
  local src = make_tree(tmp)
  local unknown = in_dir(src, { "create", tmp .. "/x.data", "loose.txt" })
  assert(unknown.code == 2 and unknown.err:find("end it in .tar.gz, .tgz, .tar.xz, .txz, .tar.bz2, .tbz2, .tbz, .tar.zst, .tzst, .tar or .zip", 1, true) ~= nil, unknown.err)
end

local function test_create_refuses_the_name_before_it_reads_the_paths(tmp: string)
  local src = make_tree(tmp)
  local ran = in_dir(src, { "create", tmp .. "/x.data", "nosuch" })
  assert(ran.code == 2 and ran.err:find("cannot tell the format from the name", 1, true) ~= nil, ran.err)
end

local function test_create_writes_an_xz_tar(tmp: string)
  local src = make_tree(tmp)
  for _, name in ipairs({ "x.tar.xz", "x.txz" }) do
    local ran = in_dir(src, { "create", tmp .. "/" .. name, "loose.txt" })
    assert(ran.code == 0 and ran.err == "", ran.err)
    assert(assert(Fs.read(tmp .. "/" .. name)):sub(1, 6) == "\253" .. "7zXZ\0")
    local listed = run({ "list", tmp .. "/" .. name })
    assert(listed.code == 0 and listed.out:find("loose.txt\t5\t", 1, true) ~= nil, listed.out .. listed.err)
  end
end

local function test_create_writes_a_zstd_tar(tmp: string)
  local src = make_tree(tmp)
  local ran = in_dir(src, { "create", tmp .. "/x.tar.zst", "loose.txt" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(assert(Fs.read(tmp .. "/x.tar.zst")):sub(1, 4) == "\40\181\47\253")
  local listed = run({ "list", tmp .. "/x.tar.zst" })
  assert(listed.code == 0 and listed.out:find("loose.txt\t5\t", 1, true) ~= nil, listed.out .. listed.err)
end

local function test_create_writes_a_bzip2_tar(tmp: string)
  local src = make_tree(tmp)
  local ran = in_dir(src, { "create", tmp .. "/x.tar.bz2", "loose.txt" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(assert(Fs.read(tmp .. "/x.tar.bz2")):sub(1, 4) == "BZh9")
  local listed = run({ "list", tmp .. "/x.tar.bz2" })
  assert(listed.code == 0 and listed.out:find("loose.txt\t5\t", 1, true) ~= nil, listed.out .. listed.err)
end

local function test_create_writes_a_plain_tar(tmp: string)
  local src = make_tree(tmp)
  local ran = in_dir(src, { "create", tmp .. "/x.tar", "loose.txt" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  local listed = run({ "list", tmp .. "/x.tar" })
  assert(listed.code == 0 and listed.out:find("loose.txt\t5\t", 1, true) ~= nil, listed.out .. listed.err)
end

local function test_create_refuses_paths_that_would_extract_outside(tmp: string)
  local src = make_tree(tmp)
  local up = in_dir(src, { "create", tmp .. "/u.zip", "../src/loose.txt" })
  assert(up.code == 2 and up.err:find("extract outside", 1, true) ~= nil, up.err)
  local absolute = in_dir(src, { "create", tmp .. "/a.zip", src .. "/loose.txt" })
  assert(absolute.code == 2 and absolute.err:find("extract outside", 1, true) ~= nil, absolute.err)
  assert(not assert(Fs.status(tmp .. "/u.zip")).exists and not assert(Fs.status(tmp .. "/a.zip")).exists)
  -- What is there or not there does not change it.
  assert(Fs.write(tmp .. "/there.zip", "x"))
  for _, words in ipairs({ { "create", tmp .. "/n.zip", "nope", "/etc/hosts" }, { "create", tmp .. "/n.zip", "nope", "" },
      { "create", tmp .. "/there.zip", "../x" } }) do
    local ran = in_dir(src, words)
    assert(ran.code == 2, ran.err)
  end
  local missing = in_dir(src, { "create", tmp .. "/m.zip", "nope" })
  assert(missing.code == 5 and missing.err:find("nope", 1, true) ~= nil, missing.err)
end

--- A zip holds a symlink as a tar does: its target is the entry's body,
--- and extraction makes the link again.
local function test_create_a_zip_round_trips_with_a_symlink(tmp: string)
  local src = make_tree(tmp)
  assert(Fs.symlink("a.txt", src .. "/tree/link"))
  local ran = in_dir(src, { "create", tmp .. "/out.zip", "tree" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(ran.out:find("tree/link\n", 1, true), ran.out)
  assert(run({ "list", tmp .. "/out.zip" }).out:find("tree/link -> a.txt\t", 1, true))
  local dest = tmp .. "/back"
  local back = run({ "extract", tmp .. "/out.zip", "-C", dest })
  assert(back.code == 0, back.err)
  assert(assert(Fs.readlink(dest .. "/tree/link")) == "a.txt")
  assert(assert(Fs.read(dest .. "/tree/z.txt")) == "zed")
end

local function test_create_leaves_an_existing_output_out_of_itself(tmp: string)
  local src = make_tree(tmp)
  assert(in_dir(src, { "create", "again.zip", ".", "loose.txt" }).code == 0)
  local second = in_dir(src, { "create", "--force", "again.zip", "." })
  assert(second.code == 0, second.err)
  assert(not second.out:find("again.zip", 1, true), second.out)
end

--- Only a path that ends in the output's name is resolved, whatever its case. A file of that name elsewhere is
--- archived.
local function test_create_resolves_no_path_but_the_output(tmp: string)
  local src = make_tree(tmp)
  assert(in_dir(src, { "create", "out.zip", "tree" }).code == 0)
  assert(Fs.write(src .. "/tree/out.zip", "another"))
  assert(Fs.write(src .. "/tree/sub/OUT.zip", "a third"))
  local real = Fs.absolute
  local resolved: mut {string} = {}
  fs_fields.absolute = function(path: string): (string) | (nil, Failure)
    resolved[#resolved + 1] = path
    return real(path)
  end
  local ran: bare_fixture.Ran?
  local ok, why = pcall(function()
    ran = in_dir(src, { "create", "--force", "out.zip", "." })
  end)
  fs_fields.absolute = real
  assert(ok, tostring(why))
  local out = assert(ran).out
  assert(out:find("\ntree/out.zip\n", 1, true) ~= nil and out:find("\nout.zip\n", 1, true) == nil, out)
  local asked = table.concat(resolved, ",")
  assert(asked:find("./out.zip", 1, true) ~= nil and asked:find("sub/OUT.zip", 1, true) ~= nil and asked:find(".txt", 1, true) == nil, asked)
end

local function test_create_refuses_an_output_that_exists(tmp: string)
  local src = make_tree(tmp)
  assert(Fs.write(src .. "/x.tar", "kept"))
  local ran = in_dir(src, { "create", "x.tar", "loose.txt" })
  assert(ran.code == 1 and ran.out == "", ran.out)
  assert(ran.err == "cosmic: archive: would overwrite x.tar; nothing written, use --force to replace\n", ran.err)
  assert(assert(Fs.read(src .. "/x.tar")) == "kept", "the file there was written over")
  assert(Fs.symlink("nowhere", src .. "/y.tar"))
  assert(in_dir(src, { "create", "y.tar", "loose.txt" }).code == 1, "a dangling link was replaced")
  local forced = in_dir(src, { "create", "--force", "x.tar", "loose.txt" })
  assert(forced.code == 0 and forced.out == "loose.txt\n", forced.err)
end

--- The output named as the only path leaves nothing to archive: refused
--- before anything is written, so the file that was there survives.
local function test_create_with_only_its_own_output_leaves_that_file_alone(tmp: string)
  local src = make_tree(tmp)
  assert(in_dir(src, { "create", "a.tar", "loose.txt" }).code == 0)
  local before = assert(Fs.read(src .. "/a.tar"))
  local ran = in_dir(src, { "create", "--force", "a.tar", "a.tar" })
  assert(ran.code == 5, tostring(ran.code) .. " " .. ran.err)
  assert(ran.err:find("a.tar: the archive being written is the only path given, and it is left out of itself; " ..
      "name a file or directory to put in it", 1, true) ~= nil, ran.err)
  assert(assert(Fs.read(src .. "/a.tar")) == before, "the existing archive was rewritten")
  local both = in_dir(src, { "create", "--force", "a.tar", "a.tar", "loose.txt" })
  assert(both.code == 0 and both.out == "loose.txt\n", both.out .. both.err)
end

local function test_a_failed_standard_output_exits_5(tmp: string)
  local path = make_tar(tmp .. "/w.tar", SAMPLE)
  local ran = run({ "list", path }, nil, false)
  assert(ran.code == 5 and ran.err:find("standard output: no space left", 1, true) ~= nil, ran.err)
end

local function test_a_command_line_that_is_not_one_is_refused(tmp: string)
  local path = make_tar(tmp .. "/c.tar", SAMPLE)
  for _, words in ipairs({ -- checked: cast_refused
      {}, { "bogus" }, { "list" }, { "list", path, "extra" }, { "extract" }, { "create" }, -- checked: literal_needs_type
      { "create", tmp .. "/o.zip" }, { "list", "--no-such", path }, { "list", "-C", tmp, path },
      { "extract", "--json", path }, { "list", "--force", path }, { "extract", "--reproducible", path },
      { "list", "" }, { "extract", path, "" },
  } as {{string}}) do
    local ran = run(words)
    assert(ran.code == 2 and ran.out == "", table.concat(words, " ") .. " exited " .. tostring(ran.code))
    assert(ran.err:find("cosmic: archive: ", 1, true) == 1, ran.err)
    -- The usage is the subcommand's own, or the verb's where none is named.
    local sub = words[1]
    local usage = if sub ~= nil and sub ~= "bogus" then "; usage: cosmic archive " .. sub .. " " else
      "; usage: cosmic archive <create|extract|list> ...\n" end
    assert(ran.err:find(usage, 1, true), ran.err)
  end
end

--- A ustar header, alone, for an entry of `flag` (`"1"` a hard link)
--- that [`Tar.Writer`] cannot write, followed by the end of the archive.
local function raw_entry(path: string, flag: string, linkname: string): string
  local function field(text: string, width: integer): string
    return text .. string.rep("\0", width - #text)
  end
  local head = field(path, 100) .. field("0000644", 8) .. field("0000000", 8) ..
    field("0000000", 8) .. field("00000000000", 12) .. field("00000000000", 12) ..
    "        " .. flag .. field(linkname, 100) .. "ustar\0" .. "00"
  head = head .. string.rep("\0", 512 - #head)
  local sum = 0
  for index = 1, #head do
    sum = sum + assert(head:byte(index), "the header has a byte at " .. tostring(index))
  end
  local check = string.format("%06o\0 ", sum)
  return head:sub(1, 148) .. check .. head:sub(157) .. string.rep("\0", 1024)
end

local function test_a_fifo_in_a_directory_is_refused_by_name(tmp: string)
  local src = make_tree(tmp)
  assert(sys.mkfifo(src .. "/tree/sub/pipe"))
  for _, out in ipairs({ "f.zip", "f.tar.gz" }) do
    local ran = in_dir(src, { "create", tmp .. "/" .. out, "tree" })
    assert(ran.code == 5 and ran.out == "", ran.out)
    assert(ran.err:find("tree/sub/pipe: neither a file, a directory nor a symlink", 1, true), ran.err)
    assert(not assert(Fs.status(tmp .. "/" .. out)).exists, "nothing is written")
  end
  local named = in_dir(src, { "create", tmp .. "/n.zip", "tree/sub/pipe" })
  assert(named.code == 5 and named.err:find("tree/sub/pipe", 1, true) ~= nil, named.err)
end

local function test_a_refusal_partway_leaves_the_entries_before_it(tmp: string)
  local dest = tmp .. "/dest"
  local link = make_tar(tmp .. "/a.tar", { file_member("first.txt", "1"),
    link_member("out", "../../elsewhere"), file_member("last.txt", "2") })
  local ran = run({ "extract", link, "-C", dest })
  assert(ran.code == 5, ran.err)
  assert(assert(Fs.read(dest .. "/first.txt")) == "1", "the entry before the refusal stays written")
  assert(not assert(Fs.status(dest .. "/out")).exists and not assert(Fs.status(dest .. "/last.txt")).exists)
  local dots = make_tar(tmp .. "/b.tar", { file_member("kept.txt", "1"),
    file_member("../gone.txt", "2") })
  assert(run({ "extract", dots, "-C", tmp .. "/dest2" }).code == 5)
  assert(assert(Fs.read(tmp .. "/dest2/kept.txt")) == "1")
  assert(not assert(Fs.status(tmp .. "/gone.txt")).exists)
end

--- A file is read once where its directory is new, and is looked over first
--- where it is not or a member is named.
local function test_a_new_directory_takes_a_file_in_one_reading(tmp: string)
  local path = make_tar(tmp .. "/n.tgz", SAMPLE, true)
  local real_list = Archive.list
  local looks = 0
  local patched = Archive as {string:any} -- checked: cast_refused
  patched.list = function(source: string | Archive.Reader): ({Archive.Entry}) | (nil, Failure)
    looks = looks + 1
    return real_list(source)
  end
  local ok, why = pcall(function()
    local ran = run({ "extract", path, "-C", tmp .. "/deep/new" })
    assert(ran.code == 0 and looks == 0, ran.err .. tostring(looks))
    assert(assert(Fs.read(tmp .. "/deep/new/proj/sub/b.txt")) == "bravo!")
    local again = run({ "extract", path, "-C", tmp .. "/deep/new" })
    assert(again.code == 1 and looks == 1, again.err .. tostring(looks))
    local member = run({ "extract", path, "-C", tmp .. "/member", "nope" })
    assert(member.code == 1 and looks == 2, member.err .. tostring(looks))
    assert(not assert(Fs.status(tmp .. "/member")).exists)
    -- A name mkdir does not take, and a file in the way, go the other way.
    local dot = run({ "extract", path, "-C", tmp .. "/dot/." })
    assert(dot.code == 0 and assert(Fs.read(tmp .. "/dot/top.txt")) == "top" and looks == 3, dot.err)
    local blocked = run({ "extract", path, "-C", path })
    assert(blocked.code == 5 and looks == 4, blocked.err)
    -- A directory that another process made is looked over.
    assert(Fs.mkdirs(tmp .. "/theirs"))
    local theirs = run({ "extract", path, "-C", tmp .. "/theirs" })
    assert(theirs.code == 0 and looks == 5, theirs.err)
  end)
  patched.list = real_list
  assert(ok, tostring(why))
end

local function test_what_is_no_archive_or_opens_with_a_refusal_leaves_no_directory(tmp: string)
  assert(Fs.write(tmp .. "/text", "no archive"))
  local text = run({ "extract", tmp .. "/text", "-C", tmp .. "/a" })
  assert(text.code == 5 and not assert(Fs.status(tmp .. "/a")).exists, text.err)
  local escape = run({ "extract", make_tar(tmp .. "/e.tar", { file_member("../x", "1") }), "-C", tmp .. "/b" })
  assert(escape.code == 5 and not assert(Fs.status(tmp .. "/b")).exists, escape.err)
end

local function test_a_hard_link_is_refused(tmp: string)
  local path = tmp .. "/h.tar"
  assert(Fs.write(path, raw_entry("hard", "1", "target")))
  local ran = run({ "extract", path, "-C", tmp .. "/dest" })
  assert(ran.code == 5 and ran.err:find("hardlink", 1, true) ~= nil, ran.err)
  assert(not assert(Fs.status(tmp .. "/dest/hard")).exists)
  assert(run({ "list", path }).out:find("hard -> target\t0\t0644\thardlink", 1, true))
end

local function test_force_never_writes_through_a_symlink_in_the_target(tmp: string)
  local outside = tmp .. "/outside.txt"
  assert(Fs.write(outside, "precious"))
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest))
  assert(Fs.symlink(outside, dest .. "/file"))
  assert(Fs.mkdirs(tmp .. "/outdir"))
  assert(Fs.symlink(tmp .. "/outdir", dest .. "/dir"))
  -- A file named for a link replaces the link, not what it leads to.
  local replace = run({ "extract", "--force", make_tar(tmp .. "/a.tar",
    { file_member("file", "new") }), "-C", dest })
  assert(replace.code == 0, replace.err)
  assert(assert(Fs.read(outside)) == "precious", "the file the link led to is untouched")
  assert(assert(Fs.read(dest .. "/file")) == "new")
  -- A path through a link that is already there is refused.
  local through = run({ "extract", "--force", make_tar(tmp .. "/b.tar",
    { file_member("dir/f.txt", "x") }), "-C", dest })
  assert(through.code == 5, through.err)
  assert(not assert(Fs.status(tmp .. "/outdir/f.txt")).exists)
end

local function test_symlink_chains_and_a_directory_then_a_link_are_refused(tmp: string)
  -- a -> b, b -> ..: the second leaves the target.
  local chain = run({ "extract", make_tar(tmp .. "/a.tar",
    { link_member("a", "b"), link_member("b", "..") }), "-C", tmp .. "/one/dest" })
  assert(chain.code == 5, chain.err)
  assert(not assert(Fs.status(tmp .. "/one/dest/b")).exists)
  -- b -> ., a -> b/..: a target through another link is refused.
  local hop = run({ "extract", make_tar(tmp .. "/b.tar",
    { link_member("b", "."), link_member("a", "b/..") }), "-C", tmp .. "/two/dest" })
  assert(hop.code == 5, hop.err)
  -- A directory, then a link of its name, then a file under it.
  local dir_link = run({ "extract", make_tar(tmp .. "/c.tar",
    { dir_member("d"), link_member("d", "."), file_member("d/f.txt", "x") }),
    "-C", tmp .. "/three/dest" })
  assert(dir_link.code == 5, dir_link.err)
  assert(not assert(Fs.status(tmp .. "/three/dest/f.txt")).exists)
end

--- The names under `dir`, recursively, sorted: what a destination holds.
local function tree_of(dir: string): {string}
  local out: mut {string} = {}
  local function walk(at: string, prefix: string)
    local listed, _ = Fs.list(at)
    if listed == nil then return end
    for _, name in ipairs(listed) do
      out[#out + 1] = prefix .. name
      local st = sys.lstat(at .. "/" .. name)
      if st ~= nil and st.kind == "dir" then walk(at .. "/" .. name, prefix .. name .. "/") end
    end
  end
  walk(dir, "")
  return out
end

--- Runs `body` with [`Fs.mkdtemp`] counted: how many temporary
--- directories it made, which is how many copies of standard input.
local function counting_mkdtemp(body: function()): integer
  local made = 0
  local real = Fs.mkdtemp
  local patched = fs_fields
  patched.mkdtemp = function(prefix: string): (string) | (nil, Failure)
    made = made + 1
    return real(prefix)
  end
  local ok, err = pcall(function(): string
    body()
    return ""
  end)
  patched.mkdtemp = real
  assert(ok, err)
  return made
end

local function test_extract_of_a_tar_stream_makes_no_temporary_copy(tmp: string)
  for _, gzip in ipairs({ false, true }) do
    local bytes = assert(Fs.read(make_tar(tmp .. "/t.tar", SAMPLE, gzip)))
    local dest = tmp .. (if gzip then "/tgz" else "/tar" end)
    local made = counting_mkdtemp(function()
      local ran = run({ "extract", "-", "-C", dest }, bytes)
      assert(ran.code == 0 and ran.err == "", ran.err)
      assert(ran.out:find("proj/sub/b.txt", 1, true), ran.out)
    end)
    assert(made == 0, "a tar stream was written to a temporary file")
    assert(assert(Fs.read(dest .. "/proj/sub/b.txt")) == "bravo!")
    assert(#assert(Fs.list(tmp .. "/")) >= 1 and not assert(Fs.status(dest .. "/stdin")).exists)
  end
  local zip = assert(Fs.read(make_zip(tmp .. "/z.zip", SAMPLE)))
  local made = counting_mkdtemp(function()
    local ran = run({ "extract", "-", "-C", tmp .. "/zdest" }, zip)
    assert(ran.code == 0, ran.err)
  end)
  assert(made == 1, "a zip still needs its file")
end

--- Extracting `bytes` from a file named `name` and from standard input,
--- with `words` after, each into a destination `prepare` readies: the
--- two runs, then what each run's directory holds after.
local function both_ways(tmp: string, name: string, bytes: string, words: {string},
                         prepare: function(string)): bare_fixture.Ran, bare_fixture.Ran, {string}, {string}
  assert(Fs.mkdirs(tmp))
  assert(Fs.write(tmp .. "/" .. name, bytes))
  local results: mut {bare_fixture.Ran} = {}
  local trees: mut {{string}} = {}
  for slot, from in ipairs({ "file", "stdin" }) do
    local dest = tmp .. "/" .. from .. "/dest"
    assert(Fs.mkdirs(tmp .. "/" .. from))
    prepare(dest)
    local argv: mut {string} = { "extract", if from == "file" then (tmp .. "/" .. name) else "-" end, "-C", dest }
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
    results[slot] = run(argv, if from == "stdin" then bytes else nil end)
    trees[slot] = tree_of(tmp .. "/" .. from)
  end
  return support.nth(results, 1), support.nth(results, 2), support.nth(trees, 1), support.nth(trees, 2)
end

--- `err` with the input file's path read as standard input's name, and
--- a destination's path as DEST, so a file's run and a stream's compare.
local function anonymous(err: string, tmp: string, name: string): string
  return (err:gsub(tmp:gsub("%p", "%%%0") .. "/" .. name .. ": ", "standard input: "):gsub(
    tmp:gsub("%p", "%%%0") .. "/[%w/]*dest", "DEST"))
end

local function test_a_member_that_fails_mid_stream_leaves_the_destination_untouched(tmp: string)
  local hostile: {{string}} = {
    { "unsafe" }, { "escape" }, { "thru" },
  }
  local archives: {string:{Member}} = {
    unsafe = { file_member("first.txt", "1"), file_member("../evil.txt", "2"), file_member("last.txt", "3") },
    escape = { file_member("first.txt", "1"), link_member("out", "../../x"), file_member("last.txt", "3") },
    thru = { file_member("first.txt", "1"), link_member("l", "sub"), file_member("l/f.txt", "2") },
  }
  for _, pair in ipairs(hostile) do
    local members = archives[support.nth(pair, 1)]
    if members ~= nil then
      local bytes = assert(Fs.read(make_tar(tmp .. "/" .. support.nth(pair, 1) .. ".tgz", members, true)))
      -- No destination yet, and one that holds a file of its own.
      for _, holds in ipairs({ false, true }) do
        local case = tmp .. "/" .. support.nth(pair, 1) .. (if holds then "-holds" else "-new" end)
        assert(Fs.mkdirs(case))
        local dest = case .. "/deep/dest"
        if holds then
          assert(Fs.mkdirs(dest))
          assert(Fs.write(dest .. "/mine.txt", "mine"))
        end
        local ran = run({ "extract", "-", "-C", dest }, bytes)
        assert(ran.code == 5 and ran.out == "", support.nth(pair, 1) .. ": " .. tostring(ran.code) .. ran.err)
        local seen = tree_of(case)
        -- The directory above a new one stays: another extraction may be about to use it.
        local want = if holds then "deep,deep/dest,deep/dest/mine.txt" else "deep" end
        assert(table.concat(seen, ",") == want, support.nth(pair, 1) .. " left " .. table.concat(seen, ","))
      end
    end
  end
  -- A stream that ends early.
  local whole = assert(Fs.read(make_tar(tmp .. "/whole.tgz", { file_member("a", "1"),
    file_member("b", string.rep("x", 200000)) }, true)))
  local ran = run({ "extract", "-", "-C", tmp .. "/cut/dest" }, whole:sub(1, #whole // 2))
  assert(ran.code == 5 and ran.err:find("standard input: ", 1, true) ~= nil, ran.err)
  assert(#tree_of(tmp .. "/cut") == 0, "a truncated stream wrote " .. table.concat(tree_of(tmp .. "/cut"), ","))
  -- The same failure from a file leaves what was written before it.
  local direct = run({ "extract", tmp .. "/unsafe.tgz", "-C", tmp .. "/direct" })
  assert(direct.code == 5 and assert(Fs.read(tmp .. "/direct/first.txt")) == "1", direct.err)
end

--- A new directory whose name rename does not take (`new/.`), with a member named and with none.
local function test_a_stream_goes_into_a_new_directory_named_with_a_dot(tmp: string)
  local bytes = assert(Fs.read(make_tar(tmp .. "/d.tgz", SAMPLE, true)))
  local whole = run({ "extract", "-", "-C", tmp .. "/whole/." }, bytes)
  assert(whole.code == 0, whole.err)
  assert(table.concat(tree_of(tmp .. "/whole"), ",") == "proj,proj/a.txt,proj/sub,proj/sub/b.txt,top.txt",
    table.concat(tree_of(tmp .. "/whole"), ","))
  local member = run({ "extract", "-", "-C", tmp .. "/member/.", "top.txt" }, bytes)
  assert(member.code == 0, member.err)
  assert(table.concat(tree_of(tmp .. "/member"), ",") == "top.txt", table.concat(tree_of(tmp .. "/member"), ","))
  local missing = run({ "extract", "-", "-C", tmp .. "/missing/.", "nope" }, bytes)
  assert(missing.code == 1 and #tree_of(tmp .. "/missing") == 0, missing.err)
end

--- Reads `inner`, and runs `during` once, at its end.
local class ReadsAfter is Stream.Reader
  inner: Stream.Reader
  during: function()
  mut ran: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local chunk, why = self.inner:read(max_bytes)
    if chunk == false and not self.ran then
      self.ran = true
      self.during()
    end
    if chunk == nil then return nil, why end
    return chunk
  end

  function close(self): (true) | (nil, Failure) return self.inner:close() end
end

--- Two extractions from standard input into one new directory: the second runs whole before the first moves its files in.
--- The first then adds its files, or fails and leaves the second's.
local function test_two_streams_share_one_new_directory(tmp: string)
  local one = assert(Fs.read(make_tar(tmp .. "/one.tar", { file_member("one.txt", "1") })))
  local two = assert(Fs.read(make_tar(tmp .. "/two.tar", { file_member("two.txt", "2") })))
  for name, whole in pairs({ good = true, cut = false }) do
    local dest = tmp .. "/" .. name .. "/deep/dest"
    local inner_code = -1
    -- Cut inside the body, or before the blocks that end the archive.
    local first: ReadsAfter = {
      inner = Stream.from_string(one:sub(1, if whole then 1024 else 700 end)), ran = false, skip = nil,
      during = function() inner_code = run({ "extract", "-", "-C", dest }, two).code end,
    }
    local ran = run({ "extract", "-", "-C", dest }, first)
    assert(inner_code == 0, "the second extraction: " .. tostring(inner_code))
    assert(ran.code == (if whole then 0 else 5 end), ran.err)
    local held = table.concat(tree_of(dest), ",")
    assert(held == (if whole then "one.txt,two.txt" else "two.txt" end), name .. ": " .. held)
  end
end

--- Extracts a tar of `members` from standard input into `dest`, and runs `before` just before the move into place
--- renames the first path onto `dest`/`rel`.
local function run_moving(tmp: string, members: {Member}, dest: string, rel: string, before: function()): bare_fixture.Ran
  local bytes = assert(Fs.read(make_tar(tmp .. "/moving.tar", members)))
  local real = Fs.rename
  local ran_before = false
  local result: bare_fixture.Ran?
  fs_fields.rename = function(from: string, to: string): (true) | (nil, Failure)
    if to == dest .. "/" .. rel and not ran_before then
      ran_before = true
      before()
    end
    return real(from, to)
  end
  local ok, why = pcall(function() result = run({ "extract", "-", "-C", dest }, bytes) end)
  fs_fields.rename = real
  assert(ok, tostring(why))
  assert(ran_before, "nothing was moved to " .. rel)
  return assert(result)
end

--- A directory that another extraction puts in place after the look at the destination is moved into, not refused.
local function test_a_move_goes_into_a_directory_that_appeared_since(tmp: string)
  local members: {Member} = { file_member("a.txt", "a"), file_member("proj/one/f.txt", "1"),
    file_member("proj/x.txt", "x"), file_member("z.txt", "z") }
  local dest = tmp .. "/dest"
  local ran = run_moving(tmp, members, dest, "proj", function()
    assert(Fs.mkdirs(dest .. "/proj/two"))
    assert(Fs.write(dest .. "/proj/two/f.txt", "2"))
  end)
  assert(ran.code == 0, ran.err)
  assert(table.concat(tree_of(dest), ",") == "a.txt,proj,proj/one,proj/one/f.txt,proj/two,proj/two/f.txt,proj/x.txt,z.txt",
    table.concat(tree_of(dest), ","))
  -- One that holds a file of the archive's is a file in the way: refused, and what was moved is undone.
  local held = tmp .. "/held"
  local clash = run_moving(tmp, members, held, "proj", function()
    assert(Fs.mkdirs(held .. "/proj"))
    assert(Fs.write(held .. "/proj/x.txt", "mine"))
  end)
  assert(clash.code == 1 and clash.err:find("(proj/x.txt)", 1, true) ~= nil, clash.err)
  assert(table.concat(tree_of(held), ",") == "proj,proj/x.txt", table.concat(tree_of(held), ","))
  assert(assert(Fs.read(held .. "/proj/x.txt")) == "mine")
end

--- A move that fails takes out its own files alone: a directory it moved in keeps what another extraction added.
local function test_an_undone_move_leaves_what_another_extraction_added(tmp: string)
  local dest = tmp .. "/dest"
  local ran = run_moving(tmp, { file_member("a/1/f.txt", "1"), file_member("a/top.txt", "t"),
    file_member("b/x.txt", "ours"), file_member("only/y.txt", "y") }, dest, "b", function()
      assert(Fs.mkdirs(dest .. "/b"))
      assert(Fs.write(dest .. "/b/x.txt", "theirs"))
      assert(Fs.mkdirs(dest .. "/a/2"))
      assert(Fs.write(dest .. "/a/2/f.txt", "2"))
    end)
  assert(ran.code == 1, ran.err)
  assert(ran.err == "cosmic: archive: would overwrite 1 existing path under " .. dest ..
      " (b/x.txt); nothing written, use --force to replace\n", ran.err)
  assert(table.concat(tree_of(dest), ",") == "a,a/2,a/2/f.txt,b,b/x.txt", table.concat(tree_of(dest), ","))
  assert(assert(Fs.read(dest .. "/b/x.txt")) == "theirs")
end

--- A directory the destination holds has its time back after a move that fails inside it, and one above it that the move
--- changed nothing in keeps the time another process gave it since.
local function test_a_move_that_fails_in_a_directory_gives_its_time_back(tmp: string)
  local dest = tmp .. "/dest"
  local sub = dest .. "/top/sub"
  assert(Fs.mkdirs(sub))
  assert(Fs.set_mtime(sub, 1000000000))
  assert(Fs.set_mtime(dest .. "/top", 1100000000))
  local ran = run_moving(tmp, { file_member("top/sub/a.txt", "a"), file_member("top/sub/b.txt", "b") }, dest,
    "top/sub/b.txt", function()
      assert(Fs.set_mtime(dest .. "/top", 1200000000))
      assert(Fs.mkdirs(sub .. "/b.txt"))
      assert(Fs.write(sub .. "/b.txt/theirs", "theirs"))
    end)
  assert(ran.code == 5, ran.err)
  assert(table.concat(tree_of(dest), ",") == "top,top/sub,top/sub/b.txt,top/sub/b.txt/theirs", table.concat(tree_of(dest), ","))
  local st = assert(sys.lstat(sub))
  assert(st.mtime == 1000000000, tostring(st.mtime))
  local above = assert(sys.lstat(dest .. "/top"))
  assert(above.mtime == 1200000000, tostring(above.mtime))
end

--- A directory the destination holds, whose first file could not be moved in, keeps the time another process gave it since.
local function test_a_move_that_changed_nothing_in_a_directory_leaves_its_time(tmp: string)
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest .. "/sub"))
  local ran = run_moving(tmp, { file_member("sub/a.txt", "a") }, dest, "sub/a.txt", function()
    assert(Fs.mkdirs(dest .. "/sub/a.txt"))
    assert(Fs.set_mtime(dest .. "/sub", 1200000000))
  end)
  assert(ran.code == 5, ran.err)
  assert(assert(sys.lstat(dest .. "/sub")).mtime == 1200000000)
end

--- Where the disk takes two spellings for one directory, an undone move takes out what came under either,
--- in a directory it moved or in one the destination holds.
local function test_an_undone_move_takes_out_the_files_of_both_spellings(tmp: string)
  assert(Fs.mkdirs(tmp .. "/case"))
  if not assert(Fs.status(tmp .. "/CASE")).exists then
    Test.skip("this disk tells names apart by case")
    return
  end
  for _, held in ipairs({ false, true }) do
    local dest = tmp .. "/" .. tostring(held)
    if held then assert(Fs.mkdirs(dest .. "/a")) end
    local ran = run_moving(tmp, { file_member("a/x.txt", "x"), file_member("A/y.txt", "y"), file_member("b.txt", "b") },
      dest, "b.txt", function() assert(Fs.mkdirs(dest .. "/b.txt")) end)
    assert(ran.code == 5, ran.err)
    local left = table.concat(tree_of(dest), ",")
    assert(left == (if held then "a,b.txt" else "b.txt" end), left)
  end
end

--- A replaced file that can be neither replaced nor put back is kept in the stage, which the complaint names.
local function test_a_file_that_cannot_be_put_back_is_kept(tmp: string)
  local bytes = assert(Fs.read(make_tar(tmp .. "/k.tar", { file_member("f.txt", "new") })))
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest))
  assert(Fs.write(dest .. "/f.txt", "precious"))
  local real = Fs.rename
  fs_fields.rename = function(from: string, to: string): (true) | (nil, Failure)
    if to == dest .. "/f.txt" then return nil, Failure.new("injected failure", from) end
    return real(from, to)
  end
  local result: bare_fixture.Ran?
  local ok, why = pcall(function()
    result = run({ "extract", "--force", "-", "-C", dest }, bytes)
  end)
  fs_fields.rename = real
  assert(ok, tostring(why))
  local ran = assert(result)
  local stage = assert(ran.err:match("and ([^ ]*/%.cosmic%-extract%-%w+)/aside the replaced files"), ran.err)
  assert(ran.code == 5 and assert(Fs.read(stage .. "/aside/1")) == "precious", ran.err)
end

--- A destination that is there and takes nothing is refused, not tried for ever.
local function test_a_destination_that_takes_no_directory_is_refused(tmp: string)
  local bytes = assert(Fs.read(make_tar(tmp .. "/g.tar", SAMPLE)))
  local gone = tmp .. "/gone"
  assert(Fs.mkdirs(gone))
  local here = assert(Fs.absolute("."))
  assert(sys.chdir(gone))
  assert(sys.rmdir(gone))
  local ok, why = pcall(function()
    local ran = run({ "extract", "-" }, bytes)
    assert(ran.code == 5 and ran.err ~= "", tostring(ran.code) .. ran.err)
  end)
  assert(sys.chdir(here))
  assert(ok, tostring(why))
end

--- A new directory that the extraction which made it removes again, as it fails, is made anew.
local function test_a_new_directory_removed_before_it_is_used_is_made_again(tmp: string)
  local bytes = assert(Fs.read(make_tar(tmp .. "/g.tar", SAMPLE)))
  local dest = tmp .. "/dest"
  local real = Fs.mkdirs
  local removed = false
  fs_fields.mkdirs = function(path: string): (true) | (nil, Failure)
    local made, why = real(path)
    if path == dest and not removed then
      removed = true
      assert(sys.rmdir(dest))
    end
    if not made then return nil, why end
    return true
  end
  local code = -1
  local ok, why = pcall(function() code = run({ "extract", "-", "-C", dest }, bytes).code end)
  fs_fields.mkdirs = real
  assert(ok and removed and code == 0, tostring(why) .. tostring(code))
  assert(assert(Fs.read(dest .. "/top.txt")) == "top")
end

local function test_a_stream_and_a_file_are_refused_alike(tmp: string)
  local cases: {string:{Member}} = {
    unsafe = { file_member("first.txt", "1"), file_member("../evil.txt", "2") },
    escape = { file_member("first.txt", "1"), link_member("out", "../../x") },
  }
  for name, members in pairs(cases) do
    local bytes = assert(Fs.read(make_tar(tmp .. "/" .. name .. ".tar", members)))
    local file, stdin = both_ways(tmp .. "/" .. name .. ".d", name .. ".tar", bytes, {},
      function(_dest: string) end)
    assert(file.code == stdin.code and file.out == stdin.out, name)
    assert(anonymous(file.err, tmp .. "/" .. name .. ".d", name .. ".tar") ==
        anonymous(stdin.err, tmp .. "/" .. name .. ".d", name .. ".tar"), file.err .. stdin.err)
  end
end

local function test_a_stream_overwrite_refusal_writes_nothing(tmp: string)
  -- The clash is the last member: everything before it has been read
  -- by then, and none of it may reach the destination.
  local members: {Member} = { file_member("new1.txt", "1"), dir_member("sub"),
    file_member("sub/new2.txt", "2"), file_member("mine.txt", "theirs") }
  local bytes = assert(Fs.read(make_tar(tmp .. "/c.tgz", members, true)))
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest))
  assert(Fs.write(dest .. "/mine.txt", "mine"))
  local ran = run({ "extract", "-", "-C", dest }, bytes)
  assert(ran.code == 1 and ran.out == "", ran.out)
  assert(ran.err:find("would overwrite 1 existing path under", 1, true) and ran.err:find("(mine.txt)", 1, true), ran.err)
  assert(table.concat(tree_of(tmp), ",") ==
      "c.tgz,dest,dest/mine.txt", table.concat(tree_of(tmp), ","))
  assert(assert(Fs.read(dest .. "/mine.txt")) == "mine")
  local direct = run({ "extract", tmp .. "/c.tgz", "-C", dest })
  assert(direct.code == 1 and direct.err:gsub("[^\n]*: would", "would") == ran.err:gsub("[^\n]*: would", "would"),
    direct.err)
  -- Forced, it moves in and replaces.
  local forced = run({ "extract", "--force", "-", "-C", dest }, bytes)
  assert(forced.code == 0, forced.err)
  assert(assert(Fs.read(dest .. "/mine.txt")) == "theirs" and assert(Fs.read(dest .. "/sub/new2.txt")) == "2")
  assert(table.concat(tree_of(tmp), ",") ==
      "c.tgz,dest,dest/mine.txt,dest/new1.txt,dest/sub,dest/sub/new2.txt", table.concat(tree_of(tmp), ","))
end

local function test_a_stream_is_moved_into_a_destination_that_holds_files(tmp: string)
  local bytes = assert(Fs.read(make_tar(tmp .. "/m.tar", SAMPLE, false)))
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest .. "/proj"))
  assert(Fs.write(dest .. "/proj/keep.txt", "kept"))
  assert(Fs.write(dest .. "/other.txt", "other"))
  local ran = run({ "extract", "-", "-C", dest }, bytes)
  assert(ran.code == 0, ran.err)
  assert(assert(Fs.read(dest .. "/proj/keep.txt")) == "kept" and assert(Fs.read(dest .. "/other.txt")) == "other")
  assert(assert(Fs.read(dest .. "/proj/a.txt")) == "alpha" and assert(Fs.read(dest .. "/proj/sub/b.txt")) == "bravo!")
  assert(assert(Fs.read(dest .. "/top.txt")) == "top")
  assert(table.concat(tree_of(tmp), ",") == "dest,dest/other.txt,dest/proj,dest/proj/a.txt," ..
      "dest/proj/keep.txt,dest/proj/sub,dest/proj/sub/b.txt,dest/top.txt,m.tar", table.concat(tree_of(tmp), ","))
  -- A link may lead through a directory only the destination holds.
  local via = assert(Fs.read(make_tar(tmp .. "/v.tar", { link_member("via", "proj/keep.txt") })))
  assert(run({ "extract", "-", "-C", dest }, via).code == 0)
  assert(assert(Fs.readlink(dest .. "/via")) == "proj/keep.txt")
  -- A path through a symlink the destination holds is refused, and
  -- nothing else moves.
  local out = tmp .. "/outdir"
  assert(Fs.mkdirs(out))
  assert(Fs.symlink(out, dest .. "/lnk"))
  local hostile = assert(Fs.read(make_tar(tmp .. "/h.tar", { file_member("aaa.txt", "1"),
    file_member("lnk/f.txt", "x") })))
  local refused_run = run({ "extract", "--force", "-", "-C", dest }, hostile)
  assert(refused_run.code == 5 and refused_run.err:find("through a symlink", 1, true) ~= nil, refused_run.err)
  assert(not assert(Fs.status(dest .. "/aaa.txt")).exists and not assert(Fs.status(out .. "/f.txt")).exists)
  assert(#tree_of(out) == 0)
  local listed_names, _ = Fs.list(dest)
  for _, name in ipairs(listed_names or {}) do
    assert(not name:find("cosmic-extract", 1, true), name)
  end
end

local function test_a_move_that_fails_partway_is_undone(tmp: string)
  local bytes = assert(Fs.read(make_tar(tmp .. "/f.tar", { file_member("a.txt", "new a"),
    file_member("b.txt", "new b"), file_member("c.txt", "new c") })))
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest))
  for _, name in ipairs({ "a", "b", "c" }) do
    assert(Fs.write(dest .. "/" .. name .. ".txt", "old " .. name))
  end
  local real = Fs.rename
  local patched = fs_fields
  local into = 0
  patched.rename = function(from: string, to: string): (true) | (nil, Failure)
    if to:find(dest .. "/", 1, true) == 1 and from:find("/tree/", 1, true) ~= nil then
      into = into + 1
      if into == 3 then return nil, Failure.new("injected failure", from) end
    end
    return real(from, to)
  end
  local ok, ran = pcall(run, { "extract", "--force", "-", "-C", dest }, bytes)
  patched.rename = real
  assert(ok, ran)
  local result = ran as bare_fixture.Ran -- checked: cast_refused
  assert(result.code == 5 and result.err:find("injected failure", 1, true), result.err)
  -- The complaint names the destination, not the staging directory the
  -- rename moved from.
  assert(result.err:find(dest .. "/", 1, true) and not result.err:find("cosmic-extract", 1, true), result.err)
  for _, name in ipairs({ "a", "b", "c" }) do
    assert(assert(Fs.read(dest .. "/" .. name .. ".txt")) == "old " .. name, name .. " not restored")
  end
  assert(table.concat(tree_of(tmp), ",") == "dest,dest/a.txt,dest/b.txt,dest/c.txt,f.tar",
    table.concat(tree_of(tmp), ","))
end

--- A move that really fails (a directory the destination holds that
--- cannot be written to), not one injected: what it replaced comes back
--- and the complaint names the destination, not the staging directory.
local function test_a_real_failure_in_the_move_restores_and_names_the_destination(tmp: string)
  if sys.getuid() == 0 then
    Test.skip("this process is root, which writes anywhere")
    return
  end
  local bytes = assert(Fs.read(make_tar(tmp .. "/r.tar", { file_member("a.txt", "new a"),
    dir_member("sub"), file_member("sub/x.txt", "new x"), file_member("z.txt", "new z") })))
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest .. "/sub"))
  assert(Fs.write(dest .. "/a.txt", "old a"))
  assert(Fs.write(dest .. "/z.txt", "old z"))
  assert(Fs.chmod(dest .. "/sub", 0x16d))
  local ran = run({ "extract", "--force", "-", "-C", dest }, bytes)
  assert(Fs.chmod(dest .. "/sub", 0x1ed))
  assert(ran.code == 5 and ran.err:find(dest .. "/sub/x.txt", 1, true) ~= nil, ran.err)
  assert(not ran.err:find("cosmic-extract", 1, true), ran.err)
  assert(assert(Fs.read(dest .. "/a.txt")) == "old a" and assert(Fs.read(dest .. "/z.txt")) == "old z")
  assert(table.concat(tree_of(tmp), ",") == "dest,dest/a.txt,dest/sub,dest/z.txt,r.tar", table.concat(tree_of(tmp), ","))
end

local function test_extract_of_a_large_piped_tar_gz_keeps_memory_bounded(tmp: string)
  local total = write_big_tgz(tmp .. "/big.tar.gz", 24)
  collectgarbage()
  collectgarbage()
  local base = collectgarbage("count")
  local inner = assert(Stream.open(tmp .. "/big.tar.gz"))
  local reads = 0
  local peak = 0.0
  local dest = tmp .. "/dest"
  local piped: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
      collectgarbage()
      peak = math.max(peak, collectgarbage("count"))
      reads = reads + 1
      return inner:read(max_bytes)
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return inner:close() end,
  }
  local ran = run({ "extract", "-", "-C", dest }, piped)
  assert(ran.code == 0 and ran.err == "", ran.err)
  local st = assert(sys.stat(dest .. "/big.bin"))
  assert(st.size == total, "extracted " .. tostring(st.size) .. " of " .. tostring(total))
  assert(reads >= 100, "standard input was read " .. tostring(reads) .. " times")
  local grown = (peak - base) / 1024
  assert(grown < 4, ("memory grew %.1f MiB extracting %d MiB"):format(grown, total >> 20))
  assert(table.concat(tree_of(tmp), ",") == "big.tar.gz,dest,dest/big.bin", table.concat(tree_of(tmp), ","))
end

--- An empty `-C`, as of an unset variable, is refused: each member would land under `/`.
local function test_extract_refuses_an_empty_directory(tmp: string)
  local ran = run({ "extract", make_tar(tmp .. "/e.tar", {}), "-C", "" })
  assert(ran.code == 2 and ran.err:find("extract: -C: an empty directory name; usage: ", 1, true) ~= nil, ran.err)
end

--- JSON is UTF-8, so a listing with another name in it cannot be printed as such.
local function test_a_name_json_cannot_hold_exits_5(tmp: string)
  local ran = run({ "list", "--json", make_tar(tmp .. "/raw.tar", { file_member("\255", "1") }) })
  assert(ran.code == 5 and ran.out == "" and ran.err:find("UTF-8", 1, true) ~= nil, ran.err)
end

--- A subcommand's own refusals name it, as the refusals of its options do.
local function test_a_refusal_of_a_subcommand_names_it()
  local lines: {{string}} = { { "list" }, { "extract", "" }, { "extract", "x.tar", "" }, { "create", "out.tar" },
    { "list", "--bogus", "x" } }
  for _, words in ipairs(lines) do
    local ran = run(words)
    local label = "cosmic: archive: " .. words[1]! .. ": "
    assert(ran.code == 2 and ran.err:find(label, 1, true) == 1, ran.err)
  end
  local none = run({})
  assert(none.code == 2 and none.err:find("cosmic: archive: needs a command: create, extract, list;", 1, true) == 1,
    none.err)
end

--- A Reader of `inner` that makes a FIFO at `fifo` when it is closed: once a staged extraction has written its
--- stage, before the stage moves into place.
local class PlantsOnClose is Stream.Reader
  inner: Stream.Reader
  fifo: string
  mut planted: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    return self.inner:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    if not self.planted then
      self.planted = true
      assert(sys.mkfifo(self.fifo, 384))
    end
    return self.inner:close()
  end
end

--- A FIFO that appears in the destination while a staged extraction reads its input is refused when the stage moves
--- into place, and left as it was: the move never replaces a FIFO with a regular file.
local function test_a_staged_move_refuses_a_fifo_that_appeared_since(tmp: string)
  local tar = make_tar(tmp .. "/a.tar", { file_member("a", "new") })
  local dest = tmp .. "/dest"
  assert(Fs.mkdirs(dest))
  local piped: PlantsOnClose = { inner = assert(Stream.open(tar)), fifo = dest .. "/a", planted = false, skip = nil }
  local ran = run({ "extract", "--force", "-", "-C", dest }, piped)
  assert(piped.planted, "the input was never closed")
  assert(ran.code == 5 and ran.err:find("/dest/a: a FIFO, which writing a file here would replace", 1, true) ~= nil,
    ran.err)
  assert(assert(sys.lstat(dest .. "/a")).kind == "fifo", "the FIFO was replaced")
end
