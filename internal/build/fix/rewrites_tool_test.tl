--- `cosmic fix` writes the checker's rewrites ([`internal.build.fix.rewrites`]) into a file of a project the build refused, with
--- what it requires from the project, and builds again. It declares `tool` because it starts this program.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

--- The program itself, which its test starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function fix(root: string, args: {string}, verb?: string): string
  local words: mut {string} = { verb or "fix" }
  for _, a in ipairs(args) do
    words[#words + 1] = a
  end
  local started = Test.cosmic(words, { cwd = root, stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(120) })
  return assert((assert(Child.run(started.argv, started.options))).stdout)
end

local OTHER <const> = "local record other\nend\n\n--- Answers one.\nfunction other.thing(): integer\n  return 1\nend\n\n" ..
  "return other\n"

local USER <const> = "local Other = require(\"other\")\n\nlocal n = Other.thing()\nprint(\"n=\" .. n)\n" ..
  "print(\"m=\" .. n) -- checked: concat_type\n"

--- A map read by a field and an `or` of a boolean and an optional text in a condition are rewritten in place.
local function test_a_map_field_and_a_mixed_condition_are_rewritten_in_a_file(tmp: string)
  local root = tmp .. "/mapped"
  assert(Fs.mkdirs(root))
  local path = root .. "/user.tl"
  assert(Fs.write(path, "local row: {string: string} = { name = \"Ada\" }\n" ..
      "local function show(ok: boolean, matched: string?)\n" ..
      "  if ok or matched then print(row.name) end\nend\nshow(false, \"yes\")\n"))
  local out = fix(root, { "user.tl" })
  assert(out:find("map_field", 1, true) ~= nil and out:find("or_mix", 1, true) ~= nil, out)
  local text = assert(Fs.read(path))
  assert(text:find("ok or matched ~= nil", 1, true) ~= nil and
      text:find("row[\"name\"]", 1, true) ~= nil, text)
end

--- In a file whose [`Shape.record_of`] calls the build completes, a rewrite is made where the file has it: the build checks
--- the text with the calls' specs spliced in, whose places are past the file's own after the first call.
local function test_a_rewrite_after_a_spliced_call_lands_at_its_place_in_the_file(tmp: string)
  local root = tmp .. "/spliced"
  assert(Fs.mkdirs(root))
  local path = root .. "/user.tl"
  local source = "local Shape = require(\"cosmic.shape\")\n\nlocal record Item\n  name: string\n  count: integer\n" ..
    "  note?: string\nend\nlocal ITEM <const> = Shape.record_of(\"Item\")\n\n" ..
    "local function pick(c: boolean, a: string, b: string): string\n  return c and a or b\nend\n\n" ..
    "-- a comment past the call, where a rewrite placed by the spliced text's places would land\n" ..
    "print(pick(true, \"a\", \"b\"), ITEM)\n"
  assert(Fs.write(path, source))
  local out = fix(root, { "user.tl" })
  assert(out:find("fix: rewrote user.tl:11:10: and_ternary: `c and a or b` -> `if c then a else b end`", 1, true), out)
  local text = assert(Fs.read(path))
  assert(text == source:gsub("c and a or b", "if c then a else b end"), text)
end

--- A rewrite before the call makes the text longer, and a later round checks that text with its own splices: the
--- second round's rewrite of a chained map read and a rewrite past the call both land.
local function test_rounds_of_rewrites_around_a_spliced_call_each_land(tmp: string)
  local root = tmp .. "/rounds"
  assert(Fs.mkdirs(root))
  local path = root .. "/user.tl"
  local head = "local Shape = require(\"cosmic.shape\")\n\n" ..
    "local m: {string: {string: integer}} = { inner = { value = 2 } }\n"
  local tail = "\nlocal record Item\n  name: string\n  count: integer\nend\nlocal ITEM <const> = Shape.record_of(\"Item\")\n\n" ..
    "local function pick(c: boolean, a: string, b: string): string\n  return "
  local source = head .. "print(m.inner.value)" .. tail .. "c and a or b\nend\n\nprint(pick(true, \"a\", \"b\"), ITEM)\n"
  assert(Fs.write(path, source))
  local out = fix(root, { "user.tl" })
  local text = assert(Fs.read(path))
  assert(text == head .. "print(m[\"inner\"]![\"value\"])" .. tail .. "if c then a else b end\nend\n\n" ..
      "print(pick(true, \"a\", \"b\"), ITEM)\n", out .. "\n" .. text)
end

--- Each syntax error of a file is told once, by the file's own check or by the build, however the file is named.
local function test_each_syntax_error_of_a_file_is_told_once(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/user.tl", "local t = { 1; 2 }\nlocal x = = #t\nlocal y = = x\n"))
  -- the build reads the file for this one
  assert(Fs.write(root .. "/uses.tl", "local _ = require(\"user\")\n"))
  for _, named in ipairs({ "user.tl", "./user.tl", root .. "/user.tl" }) do
    local out = fix(root, { named, "uses.tl" }, "check")
    for _, place in ipairs({ "user%.tl:1:14: ", "user%.tl:2:11: ", "user%.tl:3:11: " }) do
      local _, times = out:gsub(place, "")
      assert(times == 1, named .. ": " .. place .. " is told " .. tostring(times) .. " times: " .. out)
    end
  end
end

--- A module's name that nothing declares gets its `require`; one the file requires under another name is written so.
local function test_a_missing_require_is_added_and_a_modules_other_name_is_written(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/adds.tl", "--- Prints a number.\n\nprint(Json.encode(1))\n"))
  assert(Fs.write(root .. "/other.tl", "local J = require(\"cosmic.json\")\n\nprint(J.encode(1), Json.encode(2))\n"))
  local out = fix(root, { "adds.tl", "other.tl" })
  assert(out:find("fix: rewrote other.tl:3:20: unknown_variable: `Json` -> `J`", 1, true), out)
  assert(out:find("unknown_variable: `local Json = require(\"cosmic.json\")` written", 1, true), out)
  local adds, other = assert(Fs.read(root .. "/adds.tl")), assert(Fs.read(root .. "/other.tl"))
  assert(adds == "--- Prints a number.\n\nlocal Json = require(\"cosmic.json\")\n\nprint(Json.encode(1))\n", adds)
  assert(other == "local J = require(\"cosmic.json\")\n\nprint(J.encode(1), J.encode(2))\n", other)
  local many = "print(Json.encode(1), Codec.hex(\"a\"), Hash.hex_sha256(\"a\"), Clock.seconds(1), Url.escape(\"a\"))\n"
  assert(Fs.write(root .. "/many.tl", many))
  out = fix(root, { "many.tl" })
  local all = assert(Fs.read(root .. "/many.tl"))
  assert(all == "local Clock = require(\"cosmic.clock\")\nlocal Codec = require(\"cosmic.codec\")\n" ..
      "local Hash = require(\"cosmic.hash\")\nlocal Json = require(\"cosmic.json\")\nlocal Url = require(\"cosmic.url\")\n\n" .. many,
    out .. "\n" .. all)
end

--- The run tells each rewrite and writes it; a finding a marker holds is left. `cosmic check` writes nothing.
local function test_a_refused_file_gets_the_checkers_rewrites(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/user.tl", USER))
  local checked = fix(root, { "user.tl" }, "check")
  assert(checked:find("user.tl:4:15: ", 1, true) and checked:find("rewrite", 1, true) == nil, checked)
  assert(checked:find("`cosmic fix <paths>` mends errors here, with 1 edit", 1, true), checked)
  local unchanged, _ = Fs.read(root .. "/user.tl")
  assert(unchanged == USER, "a check writes nothing")
  local out = fix(root, { "user.tl" })
  assert(out:find("fix: rewrote user.tl:4:15: concat_type: `n` -> `tostring(n)`", 1, true), out)
  assert(out:find("mends errors here", 1, true) == nil, out)
  local text = assert(Fs.read(root .. "/user.tl"))
  assert(text:find("print(\"n=\" .. tostring(n))\n", 1, true) and text:find("print(\"m=\" .. n) -- checked: concat_type\n", 1,
    true), text)
end

--- A check tells the fix of a syntax error as it tells a rewrite, and writes nothing.
local function test_a_check_tells_a_syntax_error_that_fix_mends(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  local source = "local Other = require(\"other\")\n\nlocal n: integer | nil = Other.thing()\nprint(n)\n"
  assert(Fs.write(root .. "/user.tl", source))
  local out = fix(root, { "user.tl" }, "check")
  assert(out:find("user.tl:3:20: ", 1, true) and out:find("rewrite", 1, true) == nil, out)
  assert(out:find("`cosmic fix <paths>` mends errors here, with 1 edit", 1, true), out)
  local unchanged, _ = Fs.read(root .. "/user.tl")
  assert(unchanged == source, "a check writes nothing")
end

--- The writes to one view are one error, which one `mut` mends; another view of the same name, in another function, is its
--- own.
local function test_the_writes_to_one_view_are_told_once(tmp: string)
  local root = tmp .. "/views"
  assert(Fs.mkdirs(root))
  local source = "local function a(): integer\n  local out: {string} = {}\n  out[#out + 1] = \"a\"\n  out[#out + 1] = \"b\"\n" ..
    "  return #out\nend\n\nlocal out: {string} = {}\nout[#out + 1] = \"c\"\nprint(#out, a())\n"
  assert(Fs.write(root .. "/user.tl", source))
  local out = fix(root, { "user.tl" }, "check")
  assert(select(2, out:gsub("%(view_written%)", "")) == 2, out)
  assert(out:find("; the same change mends line 4\n", 1, true) and out:find("mends these 2 errors", 1, true), out)
  local _ = fix(root, { "user.tl" })
  assert(assert(Fs.read(root .. "/user.tl")) == source:gsub("out: {string}", "out: mut {string}"), out)
end

--- The missing `end` of an `if` expression is written, and a pattern that ended its long string early gets longer brackets.
local function test_a_missing_end_and_a_string_ended_early_are_mended(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/user.tl", "local n = if #arg > 0 then 1 else 2\nprint(n, (\"a]\"):find([[[^/]]]))\n"))
  local out = fix(root, { "user.tl" })
  assert(out:find("fix: rewrote user.tl:1:35: unclosed: `end` written", 1, true), out)
  local text = assert(Fs.read(root .. "/user.tl"))
  assert(text == "local n = if #arg > 0 then 1 else 2 end\nprint(n, (\"a]\"):find([=[[^/]]=]))\n", out .. "\n" .. text)
  -- One error hides the next: each is mended in its turn.
  local hidden = "local function f(a: boolean): integer\n  return if a then 1 else 2\nend\nprint(f(true))\n" ..
    "print((\"x\"):find([[[^/]]]), (\"x\"):find([[[^a]]]))\n"
  assert(Fs.write(root .. "/two.tl", hidden))
  out = fix(root, { "two.tl" })
  text = assert(Fs.read(root .. "/two.tl"))
  assert(text == "local function f(a: boolean): integer\n  return if a then 1 else 2 end\nend\nprint(f(true))\n" ..
      "print((\"x\"):find([=[[^/]]=]), (\"x\"):find([=[[^a]]=]))\n", out .. "\n" .. text)
end

--- A file outside the project is rewritten and laid out too, a rewrite that bares another included, and a check of it says so.
local function test_a_file_outside_the_project_gets_the_checkers_rewrites(tmp: string)
  local root, file = tmp .. "/project", tmp .. "/apart.tl"
  assert(Fs.mkdirs(root))
  local source = "local m: {string: integer} = {}\nprint(\"x\" .. (m[\"a\"]   + (m[\"b\"] + 1)))\n"
  assert(Fs.write(file, source))
  local checked = fix(root, { file }, "check")
  assert(checked:find("`cosmic fix " .. file .. "` mends these 3 errors, ", 1, true), checked)
  assert(assert(Fs.read(file)) == source, "a check writes nothing")
  local out = fix(root, { file })
  assert(out:find("fix: rewrote " .. file .. ":2:", 1, true) and out:find("refused", 1, true) == nil, out)
  local again = fix(root, { file }, "check")
  assert(again:find("0 to fix", 1, true), again)
end

--- The rewrites keep the mode of a file, in the project and outside it, and leave a link and what it names, saying why.
--- A file with an error left is not told as fixed.
local function test_the_rewrites_keep_the_mode_and_leave_a_link(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  local source = "local n: integer = 1\nprint(\"n=\" .. n)\n"
  local with_other = "local Other = require(\"other\")\n\nlocal n = Other.thing()\nprint(\"n=\" .. n)\n"
  for file, text in pairs({ [root .. "/user.tl"] = with_other, [tmp .. "/apart.tl"] = source }) do
    assert(Fs.write(file, text, 0x180))
    local out = fix(root, { if text == source then file else "user.tl" end })
    assert(out:find("fix: rewrote ", 1, true) ~= nil and out:find("refused", 1, true) == nil, out)
    assert((assert(Fs.stat(file)).mode & 0xfff) == 0x180, "the mode of " .. file)
  end
  assert(Fs.write(tmp .. "/real.tl", source))
  assert(Fs.symlink("real.tl", tmp .. "/link.tl"))
  local linked = fix(root, { tmp .. "/link.tl" })
  assert(linked:find("not written: " .. tmp .. "/link.tl is a link; fix its target", 1, true) ~= nil and
      linked:find("rewrote", 1, true) == nil and linked:find("fixed  ", 1, true) == nil, linked)
  assert(Fs.readlink(tmp .. "/link.tl") == "real.tl" and Fs.read(tmp .. "/real.tl") == source)
  assert(Fs.write(tmp .. "/left.tl", source .. "local s: string = 4\nprint(s)\n"))
  local left = fix(root, { tmp .. "/left.tl" })
  assert(left:find("fix: rewrote ", 1, true) ~= nil and left:find("fixed  ", 1, true) == nil and
      left:find("laid out  " .. tmp .. "/left.tl; it does not check (above)", 1, true) ~= nil, left)
end

--- A link written into a comment keeps the mode of the file too.
local function test_a_link_written_keeps_the_mode(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local text = "--- A library.\nlocal record lib\nend\n\n--- Goes.\nfunction lib.go(): integer\n  return 1\nend\n\n" ..
    "--- As `lib.go` goes.\nfunction lib.come(): integer\n  return 2\nend\n\nreturn lib\n"
  assert(Fs.write(root .. "/lib.tl", text))
  assert(Fs.chmod(root .. "/lib.tl", 0x1ed))
  local out = fix(root, { "lib.tl" })
  assert(out:find("fixed  lib.tl (links)", 1, true) ~= nil, out)
  assert((assert(Fs.stat(root .. "/lib.tl")).mode & 0xfff) == 0x1ed, "the mode was lost")
end

--- A file whose errors all have a rewrite builds once they are written: the run passes.
local function test_a_file_put_right_by_its_rewrites_builds(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/user.tl", "local Other = require(\"other\")\n\nlocal n = Other.thing()\nprint(\"n=\" .. n)\n"))
  local out = fix(root, { "user.tl" })
  assert(out:find("fix: rewrote user.tl:4:15", 1, true) ~= nil, out)
  assert(out:find("refused", 1, true) == nil and out:find("FAIL", 1, true) == nil, out)
  local again = fix(root, { "user.tl" }, "check")
  assert(again:find("rewrite", 1, true) == nil and again:find("FAIL", 1, true) == nil, again)
end
