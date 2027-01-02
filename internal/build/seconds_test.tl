local seconds = require("internal.build.seconds")

local function test_a_limit_is_whole_or_a_fraction()
  for text, ns in pairs({ ["30"] = 30000000000, ["0.2"] = 200000000, ["1."] = 1000000000, ["007"] = 7000000000,
      ["0.000000001"] = 1, ["100"] = 100000000000 }) do
    local got, why = seconds.read(text, 100)
    assert(got == ns, text .. ": " .. tostring(got) .. " " .. why)
  end
end

local function test_any_other_text_is_refused_with_what_it_must_be()
  for text, says in pairs({
      [""] = "must be a number of seconds, such as 30 or 0.2, not \"\"",
      ["soon"] = "must be a number of seconds", ["-1"] = "must be a number of seconds",
      ["1e3"] = "must be a number of seconds", ["0x10"] = "must be a number of seconds",
      [".5"] = "must be a number of seconds", [" 1"] = "must be a number of seconds",
      ["0"] = "must be above 0, not 0", ["0.0"] = "must be above 0", ["0.0000000001"] = "must be above 0",
      ["100.1"] = "must be at most 100 seconds, not 100.1", ["99999999999999999999"] = "must be at most 100 seconds",
  }) do
    local got, why = seconds.read(text, 100)
    assert(got == nil and why:find(says, 1, true) == 1, text .. ": " .. tostring(got) .. " " .. why)
  end
end

local function test_a_limit_is_shown_in_seconds()
  assert(seconds.shown(30000000000) == "30 s")
  assert(seconds.shown(200000000) == "0.2 s")
  assert(seconds.shown(1500000000) == "1.5 s")
end
