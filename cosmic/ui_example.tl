--- Worked examples for [`cosmic.ui`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other test.

local Ui = require("cosmic.ui")

local record Example
end

--- An app is tested with no desktop: [`Ui.hear`] gives it what the
--- desktop would, and returns the view that it draws.
function Example.hear()
  local names: mut {string} = { "Ada" }
  local typed = ""
  local window = Ui.window({
    title = "Guests",
    draw = function(): Ui.Node
      local rows: mut {Ui.Node} = {}
      for _, name in ipairs(names) do
        rows[#rows + 1] = Ui.keyed(name, Ui.text(name))
      end
      return Ui.column({
        Ui.field("Name", typed, {
          hint = "Who comes?",
          change = function(text: string) typed = text end,
          enter = function(text: string)
            names[#names + 1] = text
            typed = ""
          end,
        }),
        Ui.column(rows),
      })
    end,
  })
  local first = Ui.hear(window, "{}")!
  assert(first:find('"Who comes?"', 1, true) ~= nil)
  local second = Ui.hear(window, '{"view": 1, "node": 1, "event": "enter", "value": "Grace", "count": 1}')!
  assert(second:find('"text":"Grace"', 1, true) ~= nil)
end

return Example
