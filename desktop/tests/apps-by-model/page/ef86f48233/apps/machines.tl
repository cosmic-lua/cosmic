--- The machines of your tailnet. This window is the desktop's own; as apps/machines.tl among your files it is yours, and yours is
--- what `open machines` shows: type `edit apps/machines.tl`, change it, and save. Remove that file, and this one is back. The commands that
--- this one runs with [`Ui.open`] are for the desktop's own window alone: yours says in the log what to type.
local Json = require("cosmic.json")
local Ui = require("cosmic.ui")

--- How many seconds lie between two looks.
local EVERY <const> = 5

--- The string `name` of `one`, "" for none.
local function of(one: {string: Json.Value}, name: string): string
  return Json.string_of(one[name]) or ""
end

--- The row of `one`, a machine or a site.
local function row(one: {string: Json.Value}): {Ui.Node}
  local online, exit, open = one["online"] == true, of(one, "exit"), of(one, "open")
  local does: mut {Ui.Node} = {}
  if exit ~= "" then
    does[1] = Ui.button(if exit == "used" then "Stop as exit" else "Use as exit" end, function()
      Ui.open(of(one, "line"))
    end)
  end
  if open ~= "" then does[#does + 1] = Ui.button("Open", function() Ui.open(open) end) end
  local about = of(one, "about")
  if about == "" then
    about = of(one, "address") .. "  " .. of(one, "os") .. "  " .. of(one, "user")
  end
  return { Ui.column{ Ui.text(of(one, "name"), if online then "strong" else "soft" end), Ui.text(about, "soft") }, Ui.row(does) }
end

Ui.run{
  title = "Machines",
  every = EVERY,
  tick = function() end,
  draw = function(): Ui.Node
    local now, why = Ui.desk("machines")
    if now == nil then return Ui.text(why.message, "bad") end
    if now["joined"] ~= true then
      local exit = of(now, "exit")
      if exit ~= "" then
        return Ui.table({}, { row({ name = exit, about = "the exit node, which carries every site, but this tab is not on its tailnet now",
          exit = "used", line = "exit:" }) })
      end
      return Ui.column{
        Ui.text("This tab can be a machine on your Tailscale network: it then opens the sites of your other machines, and they can open the files here.", "soft"),
        Ui.button("Join a tailnet", function() Ui.open("cosmic tailscale up") end, { main = true }),
      }
    end
    local rows: mut {{Ui.Node}} = {}
    for _, one in ipairs(Json.array_of(now["machines"]) or {}) do
      rows[#rows + 1] = row(Json.object_of(one) or {})
    end
    if #rows == 0 then return Ui.text("No other machine is visible to this tab.", "soft") end
    return Ui.table({}, rows)
  end,
}
