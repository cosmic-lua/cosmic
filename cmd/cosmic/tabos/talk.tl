--- What a command of the terminal says to the person and asks of them while it runs, where it is the tab's own work. The page does each
--- (static/desktop/commands.js): in the terminal, or in the window that the command was begun in.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local bare = require("internal.build.bare")

local type Ask = {string: Json.Value}

--- How a line is asked for: one that is `hidden` as it is typed; one that is `by_hand`, which is shown once it is entered, and which the shell of an agent does not
--- answer, as it answers no hidden one; or `words`, whose lines are one answer where several are pasted.
local record Asking
  hidden?: boolean
  by_hand?: boolean
  words?: boolean
end

--- What a passkey gave: its secret, and what it is called where its keeper lists it, "" where that is not known.
local record Passkey
  secret: string
  title: string
end

--- Whether a passkey seals what this browser keeps, and else whether one is to be offered.
local record Lock
  locked: boolean
  offered: boolean
end

--- What runs in a window: the window's name, in quotes, and what runs there, in words.
local record Running
  window: string
  runs: string
end

local TWICE <const> = "The browser asks twice: to make a passkey, then to use it.\n"
local LOCKED <const> = "Locked. The page asks for the passkey when it loads.\n"

--- Why a command line is refused: exit status 2.
local function refused(why: string): nil, Failure
  return nil, Failure.coded(why, bare.refused, nil, "other")
end

--- That the answer is no: exit status 1.
local function declined(why: string): nil, Failure
  return nil, Failure.coded(why, bare.failed, nil, "other")
end

--- A command that talks with the person.
local class Conversation
  --- Has the page do `what` with `with`, and waits for it. It fails where the page did, and always once the person gave the command up.
  page: function(what: string, with: Ask): (Ask) | (nil, Failure)

  --- Has the page do `what`, which answers nothing.
  function does(self, what: string, with?: Ask): (true) | (nil, Failure)
    local ok, why = self.page(what, with or {})
    if ok == nil then return nil, why end
    return true
  end

  --- Shows `text` at once, before what is asked next. What the command says at its end is what it returns.
  function say(self, text: string)
    -- Where the person gave the command up, the next question tells so.
    local _, _ = self:does("say", { text = text })
  end

  --- Shows the address `url` as a link.
  function link(self, url: string)
    local _, _ = self:does("link", { url = url })
  end

  --- What the person types at `question`, with no blanks around it.
  function ask(self, question: string, how?: Asking): (string) | (nil, Failure)
    local with: Asking = how or {}
    local got, why = self.page("ask", { question = question, hidden = with.hidden == true, by_hand = with.by_hand == true, words = with.words == true })
    if got == nil then return nil, why end
    return (Json.string_of(got["typed"]) or ""):match("^%s*(.-)%s*$") or ""
  end

  --- Shows a complaint of `verb` at once, as a program writes it to standard error.
  function warn(self, verb: string, text: string)
    local _, _ = self:does("warn", { text = "cosmic: " .. verb .. ": " .. text .. "\n" })
  end

  --- Asks `question`, which y or yes agrees to; any other answer ends the command, with `left`, which says what was not done.
  function sure(self, question: string, left: string, how?: Asking): (true) | (nil, Failure)
    local typed, over = self:ask(question .. " [y/n] ", how)
    if typed == nil then return nil, over end
    local said = typed:lower()
    if said == "y" or said == "yes" then return true end
    return declined(left)
  end

  --- The passkey that the person gives: `own`, which seals this browser's desktop and is made where there is none, or `any`.
  function passkey(self, which: "own" | "any"): (Passkey) | (nil, Failure)
    local got, why = self.page("passkey", { which = which })
    if got == nil then return nil, why end
    local secret = Codec.unbase64(Json.string_of(got["secret"]) or "")
    if secret == nil or #secret ~= 32 then
      return nil, Failure.new("the passkey gave no secret that this page knows")
    end
    return { secret = secret, title = Json.string_of(got["title"]) or "" }
  end

  function lock(self): (Lock) | (nil, Failure)
    local got, why = self.page("state", {})
    if got == nil then return nil, why end
    return { locked = got["locked"] == true, offered = got["offered"] == true }
  end

  --- What runs in the windows, but for this command.
  function running(self): ({Running}) | (nil, Failure)
    local got, why = self.page("runs", {})
    if got == nil then return nil, why end
    local out: mut {Running} = {}
    for i, one in ipairs(Json.array_of(got["runs"]) or {}) do
      local row = Json.object_of(one) or {}
      out[i] = { window = Json.string_of(row["window"]) or "", runs = Json.string_of(row["runs"]) or "" }
    end
    return out
  end

  --- `at`, in milliseconds since 1970, as the person's browser writes a time.
  function time(self, at: integer): (string) | (nil, Failure)
    local got, why = self.page("time", { at = at })
    if got == nil then return nil, why end
    return Json.string_of(got["text"]) or ""
  end

  --- What is typed from here on is hidden, and waits for a question, until `on` is false or the command ends.
  function hush(self, on: boolean)
    local _, _ = self:does("hush", { on = on })
  end

  --- Offers a passkey before the first secret is kept, so that it is written open only for whoever says so, once. `begins` is how the
  --- key does that is asked for next, "" where none is: one that was typed here already is what this returns, and else "".
  function offer(self, begins: string): (string) | (nil, Failure)
    local question, early = "Lock this desktop with a passkey first? A lost passkey means lost files. [Y/n] ", ""
    while true do
      local before, why = self:lock()
      if before == nil then return nil, why end
      if not before.offered then return early end
      local typed, over = self:ask(question, { hidden = true })
      if typed == nil then return nil, over end
      question = "Lock this desktop with a passkey first? [Y/n] "
      local said = typed:lower()
      if said == "n" or said == "no" then
        local ok, lost = self:does("leave open")
        if ok == nil then return nil, lost end
        return early
      elseif said ~= "" and said ~= "y" and said ~= "yes" then
        -- Anything else is no answer. A key that came already is for the next question.
        if begins ~= "" and #typed >= 12 and typed:find("%s") == nil and typed:sub(1, #begins) == begins then
          early = typed
        end
        continue
      end
      -- Another terminal may have made one meanwhile.
      local now, lost = self:lock()
      if now == nil then return nil, lost end
      if not now.offered then return early end
      self:say(TWICE)
      local made, unmade = self:does("lock")
      if made ~= nil then
        self:say(LOCKED)
        return early
      end
      local after, gone = self:lock()
      if after == nil then return nil, gone end
      self:warn("desktop", (if after.locked then "" else "not locked: " end) .. unmade.message)
    end
  end
end

local record Talk
  --- Why a command line is refused: exit status 2.
  refused: function(why: string): nil, Failure
  --- That the answer is no: exit status 1.
  declined: function(why: string): nil, Failure
  type Conversation = Conversation
  --- What is said before a passkey is made, and after.
  TWICE: string
  LOCKED: string
  type Asking = Asking
  type Passkey = Passkey
  type Lock = Lock
  type Running = Running
end

Talk.refused, Talk.declined, Talk.TWICE, Talk.LOCKED = refused, declined, TWICE, LOCKED

--- A conversation whose other end is `page`: see [`Conversation.page`].
function Talk.new(page: function(what: string, with: Ask): (Ask) | (nil, Failure)): Conversation
  return { page = page }
end

return Talk
