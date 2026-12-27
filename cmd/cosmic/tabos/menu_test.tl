--- Holds what stands in the menu of the desktop.

local Menu = require("cmd.cosmic.tabos.menu")

local OWN <const> = "terminal chat agent files search machines log guide pen"

local function shown(defaults: string, paths: {string}): string
  local out: mut {string} = {}
  for i, item in ipairs(Menu.items(defaults, paths, "open cosmic")) do
    out[i] = if item.line == "open " .. item.text then item.text else "<" .. item.line .. ">" end
  end
  return table.concat(out, " ")
end

local function same(got: string, want: string)
  assert(got == want, "\n" .. got .. "\n" .. want)
end

local function test_the_windows_and_then_the_apps_of_the_person()
  same(shown("", {}), OWN)
  same(shown("", { "apps/tasks.tl", "notes.tl", "apps/a/b.tl", "apps/clock.tl", "apps/été.tl", "apps/x.md" }), OWN .. " clock tasks été")
  -- One that takes the place of the desktop's own stands there once, and what is no window stands nowhere.
  same(shown("", { "apps/files.tl", "apps/chat.tl", "apps/edit.tl", "apps/view.tl", "apps/clock_test.tl", "apps/my app.tl" }), OWN)
end

local function test_the_tag_of_the_desktop_comes_first()
  same(shown("terminal: tag ls\ndesktop: tag cosmic check; open files\n", {}), "<cosmic check> <open files> terminal chat agent search machines log guide pen")
  same(shown("desktop: layout columns\n", {}), OWN)
  -- Words for the agent have a star.
  same(shown("desktop: tag what changed here today?; ✦ tidy; Settings\n", {}), "<what changed here today?> <tidy> <Settings> " .. OWN)
  assert(Menu.items("desktop: tag ✦ tidy; ls\n", {}, "")[1]!.text == "✦ tidy" and not Menu.items("desktop: tag ✦ tidy; ls\n", {}, "")[2]!.words)
  -- No window has a file here.
  same(shown("desktop: tag wc $file; Settings\n", {}), "<Settings> " .. OWN)
end
