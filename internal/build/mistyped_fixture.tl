--- A call handed a value its parameter does not declare. Test support.

local Test = require("cosmic.test")

local record mistyped_fixture
end

--- Lua source of a chunk for [`mistyped_fixture.raised`]: it calls the function it is given with `literal`, Lua source.
--- The checker does not type the text, so a test that loads it hands a function a value of a Lua type its parameter
--- does not declare, with no cast.
function mistyped_fixture.call_with(literal: string): string
  return "local entry = ...\nlocal ok, err = pcall(entry, " .. literal ..
    ")\nif ok then return \"no raise\" end\nreturn tostring(err)"
end

--- The message of the raise that `chunk`, the source [`mistyped_fixture.call_with`] returns, loaded, ends in when it calls `entry`.
--- `entry` is a function of the test's own file, so the raise is blamed on that file, the caller.
function mistyped_fixture.raised(chunk: function(...: any): any..., entry: any): string
  -- A checked run (`cosmic test --check-types`) checks a typed parameter on entry, so the
  -- mistyped value is refused there before the option's own check can see it.
  if Test.mode().types_checked then
    Test.skip("a checked run refuses the mistyped value at the typed parameter it is handed to, first")
  end
  local said = chunk(entry)
  assert(said is string, "the chunk answered no string")
  return said
end

return mistyped_fixture
