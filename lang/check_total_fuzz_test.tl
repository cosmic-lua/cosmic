--- The checker never raises, whatever it is given. Programs are drawn by the generator of the totality property
--- ([`internal.build.check_draws`]: a well-formed program over the narrowing work's shapes, one in three cut and flipped at
--- random bytes). Each is read, scoped, lowered and checked, and none of them raises; each error it gives has a code, a
--- message and a place inside the source. The corpus of programs that once raised a checker (`testdata/fuzz/checker-total`)
--- is checked first, even at `FUZZ_ITERS=0`.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl). A few draws run by default so that the test fits a few
--- seconds; the nightly fuzz workflow draws from a seed of its own.
local Env = require("cosmic.env")
local Fuzz = require("cosmic.fuzz")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")
local drawn = require("internal.build.check_draws")

Test.policy{}

--- The library, lowered once, and how many programs it has checked, which name their modules.
local record Counter
  mut count: integer
end

local check_in = Programs.runner()
local made: Counter = { count = 0 }

local function count_lines(text: string): integer
  local _, n = text:gsub("\n", "\n")
  return n + 1
end

--- Why an error is not one a reader could act on, or nil.
local function malformed(code: string, msg: string, y: integer, x: integer, lines: integer): string?
  if code == "" then
    return "no code: " .. msg
  end
  if msg == "" then
    return "no message for code " .. code
  end
  if y < 1 or y > lines or x < 1 then
    return ("%s at %d:%d, outside a source of %d lines: %s"):format(code, y, x, lines, msg)
  end
  return nil
end

--- The first error of `run` that is not one a reader could act on, with what is wrong with it.
local function unplaced(run: Programs.Run, lines: integer): string?
  for _, e in ipairs(run.scoped.errors) do
    local why = malformed(e.code, e.msg, e.y, e.x, lines)
    if why ~= nil then
      return why
    end
  end
  for _, e in ipairs(run.lowered.errors) do
    local why = malformed(e.code, e.msg, e.y, e.x, lines)
    if why ~= nil then
      return why
    end
  end
  for _, e in ipairs(run.errors) do
    local why = malformed(e.code, e.msg, e.y, e.x, lines)
    if why ~= nil then
      return why
    end
  end
  return nil
end

--- Checks `source` and counts what it was: a program, refused or accepted, or not one. Raises what the checker raises,
--- which [`Fuzz.run`] reports (and attributes to its budget when the checker stops terminating).
local function check(source: string): boolean, string
  made.count = made.count + 1
  local run = check_in(source, "fuzz" .. tostring(made.count))
  Fuzz.label(if #run.before > 0 then "not a program" elseif #run.errors > 0 then "refused" else "accepted" end)
  local why = unplaced(run, count_lines(source))
  if why ~= nil then
    return false, why .. "\n--- program ---\n" .. source
  end
  return true, ""
end

--- How many programs to draw: `FUZZ_ITERS` where it is set, else 48, which a test of a few seconds under coverage allows.
local function iterations(): integer
  return math.tointeger(tonumber(Env.get("FUZZ_ITERS") or "")) or 48
end

local function fuzz_the_checker_never_raises_and_places_its_errors(): Fuzz.Target
  return Fuzz.target({
    name = "checker total",
    iters = iterations(),
    corpus = "testdata/fuzz/checker-total",
    gen = drawn.any,
    check = check,
    requires = { "accepted", "refused", "not a program" },
    shares = { refused = 0.1 },
  })
end
