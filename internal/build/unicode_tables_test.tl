--- Proves core/regex_unicode.c is what [`internal.build.unicode_tables`] makes of
--- the vendored Unicode files, so a version bump of them, or an edit of
--- the C by hand, cannot pass unseen.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local UnicodeTables = require("internal.build.unicode_tables")

Test.policy{ grants = {
  { path = "core/regex_unicode.c", letters = "r" },
  { path = "vendor/ucd-case-folding/CaseFolding.txt", letters = "r" },
  { path = "vendor/ucd-categories/DerivedGeneralCategory.txt", letters = "r" },
  { path = "vendor/ucd-scripts/Scripts.txt", letters = "r" },
} }

local function test_the_c_tables_are_made_from_the_vendored_files()
  local made = UnicodeTables.render({
    case_folding = Fs.read(UnicodeTables.CASE_FOLDING)!,
    categories = Fs.read(UnicodeTables.CATEGORIES)!,
    scripts = Fs.read(UnicodeTables.SCRIPTS)!,
  })
  assert(made == Fs.read(UnicodeTables.OUTPUT)!,
    UnicodeTables.OUTPUT .. " is not what the vendored files make: run bin/cosmic internal/build/write_unicode_tables.tl")
end

local function test_an_orbit_leads_back_to_its_start()
  local made = UnicodeTables.render({
    case_folding = "# CaseFolding-1.0.txt\n0041; C; 0061; # A\n004B; C; 006B; # K\n212A; C; 006B; # KELVIN\n" ..
      "00DF; F; 0073 0073; # sharp s\n",
    categories = "0041..005A ; Lu # A..Z\n0378 ; Cn # unassigned\n",
    scripts = "0041..005A ; Latin\n005B ; Latin\n",
  })
  assert(made:find("{0x41, 0x61}, {0x4B, 0x6B}, {0x61, 0x41}, {0x6B, 0x212A},", 1, true), made)
  assert(made:find("{0x212A, 0x4B},", 1, true), made)
  -- A full folding (F) is no simple one; Cn is left out; ranges that
  -- touch are one.
  assert(not made:find("0xDF", 1, true) and not made:find('"Cn"', 1, true), made)
  assert(made:find('{"Latin", 0, 1},\n  {"Lu", 1, 1},', 1, true), made)
  assert(made:find("0x41, 0x5B, 0x41, 0x5A,", 1, true), made)
end
