local RelativeName = require("internal.cosmic.relative_name")

local function test_parts_drop_empty_and_dot_parts()
  local parts = assert(RelativeName.parts("a//./b/"))
  assert(#parts == 2 and parts[1] == "a" and parts[2] == "b")
  assert(#assert(RelativeName.parts("./.")) == 0, "a name of dots gives no parts")
  assert(#assert(RelativeName.parts("a..b/..c")) == 2, "dots inside a part are no `..`")
end

local function test_parts_refuse_names_that_leave_the_root()
  local cases: {string:RelativeName.Trouble} = {
    [""] = "empty",
    ["/etc/passwd"] = "absolute",
    ["a\0b"] = "foreign",
    ["a\\b"] = "foreign",
    ["C:x"] = "foreign",
    [".."] = "leaves",
    ["a/../../b"] = "leaves",
    ["a/.."] = "leaves",
    ["../a"] = "leaves",
    ["a//..//b"] = "leaves",
  }
  for name, want in pairs(cases) do
    local parts, why = RelativeName.parts(name)
    assert(parts == nil and why == want, name .. ": " .. tostring(why))
    assert(RelativeName.trouble(name) == want, name)
  end
end

local function test_is_git_reads_every_spelling()
  for _, part in ipairs({ ".git", ".GIT", ".git.", ".git ", ".git::$INDEX_ALLOCATION", "git~1",
      "GIT~1", ".g\u{200c}it", "\u{feff}.git" }) do
    assert(RelativeName.is_git(part), part)
  end
  for _, part in ipairs({ "git", ".gitignore", "git~2", ".gi", "x.git" }) do
    assert(not RelativeName.is_git(part), part)
  end
end
