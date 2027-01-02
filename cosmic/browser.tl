--- Drives a web page in Chromium, as a person does: for tests of a page, and for pictures of one. It needs Chromium or
--- Chrome on the machine, and nothing else.
---
---     Poll.run(function()
---       local browser <close> = assert(Browser.start())
---       local page = assert(browser:page({ width = 1000, height = 700 }))
---       assert(page:go("http://localhost:8080/"))
---       assert(page:click("#name"))
---       assert(page:type("Ada"))
---       assert(page:press("Enter"))
---       assert(page:wait("() => document.querySelector('h1').textContent == 'Hello, Ada'"))
---       assert(Fs.write("hello.png", assert(page:screenshot())))
---       assert(#page.errors == 0, page.errors[1])
---     end)
---
--- All of it runs in a task of [`Poll.run`]. So one program can serve the page too, as
--- [`Server.serving`] does.
---
--- Each page of [`Browser.page`] is a person of its own: it has its own size, cookies and storage, and no other page
--- sees them. All of it is gone once the page is closed.
---
--- JavaScript goes to [`Page.run`] as one expression. Where that is a function, it is called with the arguments that
--- follow, which are JSON. [`Page.wait`] asks one until it says yes.
---
--- A test waits for what it needs with [`Page.wait`], and never for a time. [`Page.click`] and [`Page.tap`] wait
--- until the element is there, stands still, and is not covered.
---
--- If the process of a page crashes, each call on the page fails at once with "browser: the page crashed", until
--- [`Page.go`] or [`Page.reload`] loads it again.
---
--- A dialog that a page opens closes at once, as nobody is there to answer: `confirm` gives false and `prompt` null.
---
--- Chrome does not start for root, as in a container, without `args = { "--no-sandbox" }`.
---
--- A sandboxed test worker cannot start Chromium, so such tests run unsandboxed. Give the file
--- `Test.policy{ timeout = 60, loopback = { "127.0.0.1" }, env = { "PATH", "COSMIC_BROWSER" }, requires = { "env:COSMIC_BROWSER" } }`,
--- which counts its tests as not applicable elsewhere, and run
--- `COSMIC_BROWSER=google-chrome COSMIC_TEST_SANDBOX=0 cosmic test page_test.tl`.
---
--- The driver speaks the DevTools protocol over a pipe, so no port is open. [`Page.send`] sends any command of it, for
--- what this module has no call for.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Devtools = require("internal.cosmic.devtools")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local keys = require("internal.cosmic.browser_keys")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

--- An object of JSON.
local type Object = Devtools.Object

local part, text_of = Devtools.part, Devtools.text

--- Adds `text` to `list`.
local function add(list: mut {string}, text: string)
  list[#list + 1] = text
end

--- How long a call waits where the page's options do not say.
local PATIENCE <const> = Clock.seconds(10)
--- The code of a command that Chromium could not do, as it is of one whose page went away.
local REFUSED <const> = -32000
--- How long Chromium has to start.
local STARTING <const> = Clock.seconds(30)

--- The names that Chromium goes by on a PATH, and where macOS keeps it.
local PROGRAMS: {string} = { "chromium", "chromium-browser", "google-chrome", "google-chrome-stable", "chrome" }
local APPLICATIONS: {string} = {
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
}

--- The time that is `ns` from now.
local function by(ns: integer): integer
  return Clock.monotonic_ns() + ns
end

--- A place in a page, in its pixels from the top left of what shows.
local record Point
  --- From the left.
  x: number
  --- From the top.
  y: number
end

--- A rectangle in a page, in its pixels from the top left of the document.
local record Area
  --- Its left.
  x: number
  --- Its top.
  y: number
  --- How wide it is.
  width: number
  --- How high it is.
  height: number
end

--- Which button of the mouse.
local enum Button
  "left"
  "middle"
  "right"
end

--- How [`Page.click`] presses.
local record ClickOptions
  --- The words that the element has in it, where several match the selector.
  text?: string
  --- "left" by default.
  button?: Button
  --- 2 for a double click.
  count?: integer
end

--- What a page asks for.
local record Request
  --- The whole address.
  url: string
  --- "GET", "POST" or another.
  method: string
  --- The headers that the page set, and some of the browser's own.
  headers: {string: string}
  --- "" for none. Files in it are left out.
  body: string
end

--- The answer to a [`Request`].
local record Reply
  --- 200 by default.
  status?: integer
  --- None by default. A page of another address reads the reply only with `access-control-allow-origin`.
  headers?: {string: string}
  --- "" by default.
  body?: string
end

local record PageOptions
  --- How wide what shows is, 1280 by default.
  width?: integer
  --- How high it is, 720 by default.
  height?: integer
  --- How many pixels of the screen one of the page has: 1 by default, and 3 on many phones.
  scale?: number
  --- Whether it is a phone: the page has fingers and no mouse, and heeds its `viewport`.
  phone?: boolean
  --- How long each call waits for the page before it fails: 10 seconds by default.
  timeout_ns?: integer
end

--- An address that this program answers.
local record Answer
  pattern: string
  answer: function(request: Request): Reply?
end

--- The numbers that JSON has no way to write, by the names that Chromium gives them.
local UNWRITTEN: {string: number} = { ["Infinity"] = math.huge, ["-Infinity"] = -math.huge, ["NaN"] = 0 / 0, ["-0"] = 0 }

--- In a page: finds the element to press, and gives its box once it stands still and nothing is over it.
local FIND <const> = [[async (selector, text) => {
  const all = [...document.querySelectorAll(selector)].filter(it => !text || it.textContent.includes(text));
  if (!all.length) throw 'nothing matches';
  const it = all.find(it => { const {width, height} = it.getBoundingClientRect(); return width && height && getComputedStyle(it).visibility == 'visible'; });
  if (!it) throw 'it does not show';
  const middle = () => { const {x, y, width, height} = it.getBoundingClientRect(); return {x: x + width / 2, y: y + height / 2}; };
  const seen = at => { const {x, y} = at; let top = document.elementFromPoint(x, y); for (; top; top = top.parentNode ?? top.host) if (top == it) return true; return false; };
  it.scrollIntoViewIfNeeded();
  let was = middle();
  // That does nothing for one that is larger than what shows.
  if (!seen(was)) { it.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'}); was = middle(); }
  await new Promise(done => requestAnimationFrame(done));
  const is = middle();
  if (is.x != was.x || is.y != was.y) throw 'it moves';
  let over = document.elementFromPoint(is.x, is.y);
  while (over?.shadowRoot && over != it) { const inner = over.shadowRoot.elementFromPoint(is.x, is.y); if (!inner || inner == over) break; over = inner; }
  for (let up = over; up != it; up = up.parentNode ?? up.host) if (!up) throw over ? `it is under ${over.cloneNode().outerHTML}` : 'it is out of sight';
  return is;
}]]

--- The words of an exception, as the page's console has them.
local function words_of(details: Object): string
  local exception = part(details, "exception")
  return Json.string_of(exception["description"]) or Json.string_of(exception["value"]) or Json.string_of(details["text"]) or "an exception"
end

--- The object of JSON that `headers` is, as a list of the names and values that Chromium takes.
local function listed(headers: {string: string}): Json.Value
  local list: mut {Json.Value} = {}
  for name, value in pairs(headers) do
    list[#list + 1] = { name = name, value = value }
  end
  return Json.array(list)
end

--- Whether `text` is one that `pattern` stands for, where "*" is any text.
local function fits(pattern: string, text: string): boolean
  local escaped = pattern:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*")
  return text:find("^" .. escaped .. "$") ~= nil
end

--- A page that is open. A call that fails gives nil and why.
local class Page
  --- What the page and its workers raised and nothing caught, each with its stack.
  errors: mut {string}
  --- What they wrote to the console, and what the browser added there, such as an address that did not load.
  console: mut {string}
  _link: Devtools.Link
  --- Those of the browser, by the context of each.
  _pages: mut {string: Page}
  _context: string
  _phone: boolean
  _patience: integer
  mut _session: string
  --- The main frame of the page.
  mut _frame: string
  --- The page and all that runs for it, such as its workers, by session.
  _sessions: mut {string: boolean}
  _answers: mut {Answer}
  --- Each document that the page has shown, whether the last one has loaded, and the address that it is an error page
  --- for, "" for a good one.
  _documents: mut {string}
  mut _loaded: boolean
  mut _refused: string
  mut _scale: number
  --- The bits of the modifiers that are down.
  mut _held: integer
  mut _at: Point
  mut _pressed: Button | "none"
  mut _fingers: integer

  --- Sends the command `command` of the DevTools protocol, such as "Page.getAppManifest", and gives its result.
  function send(self, command: string, with?: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    return self._link:ask(self._session, command, with or {}, by(self._patience))
  end

  --- Sends commands in their order, and waits for the last.
  function _send_all(self, commands: {Devtools.Command}): (true) | (nil, Failure)
    for i, one in ipairs(commands) do
      if i == #commands then
        local done, why = self:send(one.name, one.with)
        if done == nil then return nil, why end
      else
        local sent, why = self._link:post(self._session, one.name, one.with)
        if sent == nil then return nil, why end
      end
    end
    return true
  end

  --- Waits until `came` says that the page has got to a new document, and that one, or one that it leads to, has loaded.
  function _arrive(self, came: function(): boolean, deadline: integer, url: string): (true) | (nil, Failure)
    local there, why = self._link:await(self._session, deadline, "the load of " .. url, function(): boolean?
      return if self._loaded and came() then true else nil end
    end)
    if there == nil then return nil, why end
    if self._refused ~= "" then
      return nil, Failure.new("browser: " .. self._refused .. " did not load")
    end
    return true
  end

  --- Goes to `url`, and waits until the page there has loaded, or the one that it leads to before it has.
  function go(self, url: string): (true) | (nil, Failure)
    local deadline = by(self._patience)
    local gone, why = self._link:load(self._session, "Page.navigate", { url = url }, deadline)
    if gone == nil then return nil, why end
    local trouble = Json.string_of(gone["errorText"])
    if trouble ~= nil then return nil, Failure.new("browser: " .. url .. ": " .. trouble) end
    local loader = Json.string_of(gone["loaderId"])
    -- One within the page that is there, as to "#part", loads nothing.
    if loader == nil then return true end
    return self:_arrive(function(): boolean
      for _, one in ipairs(self._documents) do
        if one == loader then return true end
      end
      return false
    end, deadline, url)
  end

  --- Loads the page again, and waits until it has loaded.
  function reload(self): (true) | (nil, Failure)
    local deadline = by(self._patience)
    local before = #self._documents
    local sent, why = self._link:load(self._session, "Page.reload", {}, deadline)
    if sent == nil then return nil, why end
    return self:_arrive(function(): boolean return #self._documents > before end, deadline, "the page")
  end

  --- Runs `script` and gives its value, as JSON says it; [`Json.null`] for `undefined`, and `true` for an element.
  function _evaluate(self, script: string, deadline: integer): (Json.Value) | (nil, Failure)
    local reply, why = self._link:ask(self._session, "Runtime.evaluate",
      { expression = script, awaitPromise = true, returnByValue = true, userGesture = true }, deadline)
    if reply == nil then return nil, why end
    local raised = Json.object_of(reply["exceptionDetails"])
    if raised ~= nil then
      return nil, Failure.new("browser: the page raised " .. words_of(raised))
    end
    local result = part(reply, "result")
    local unwritten = Json.string_of(result["unserializableValue"])
    if unwritten ~= nil then return UNWRITTEN[unwritten] or unwritten end
    local value = result["value"]
    return if value == nil then Json.null else value end
  end

  --- Runs the JavaScript expression `script` in the page and gives its value, once it is there if it is a promise. A
  --- function is called with the arguments that follow. `undefined` gives [`Json.null`], and an element `true`.
  ---
  ---     assert(page:run("document.title")! == "Map")
  ---     local wide = page:run("selector => document.querySelector(selector).clientWidth", "#map")
  function run(self, script: string, ...: Json.Value): (Json.Value) | (nil, Failure)
    local with, unfit = Json.encode(Json.array({ ... }))
    if with == nil then return nil, unfit end
    return self:_evaluate("(async () => { const it = (" .. script .. "\n), value = await (typeof it == 'function' ? it(..." ..
        with .. ") : it); return value instanceof Node || value; })()", by(self._patience))
  end

  --- What [`Page.wait`] does, with `what` to name in a failure. `given` is what it gives for the `value` in the page.
  function _look(self, what: string, script: string, with: string, given: string): (Json.Value) | (nil, Failure)
    local deadline = by(self._patience)
    while true do
      -- The page gives up shortly before the command does, to say why.
      local left = ((math.max(deadline - Clock.monotonic_ns(), 0) // 1000000) * 9) // 10
      local reply, why = self:_evaluate("(async () => { const end = performance.now() + " .. tostring(left) ..
          "; for (let why;;) { try { why = 'not yet'; const it = (" .. script .. "\n), value = await (typeof it == 'function' ? it(..." .. with ..
          ") : it); if (value) return {value: " .. given .. "}; } catch (error) { why = String(error?.stack ?? error); }" ..
          " if (performance.now() > end) return {why}; await new Promise(done => { requestAnimationFrame(done); setTimeout(done, 100); }); } })()", deadline)
      if reply ~= nil then
        local said = Json.object_of(reply) or {}
        local value = said["value"]
        if value ~= nil then return value end
        return nil, Failure.timeout("browser: waited in vain for " .. what .. ": " .. text_of(said, "why"))
      end
      if why.kind == "timeout" then
        return nil, Failure.timeout("browser: waited in vain for " .. what)
      end
      -- A new load takes the old page's scripts with it.
      local gone = why.code == REFUSED
      if not gone or Clock.monotonic_ns() >= deadline then return nil, why end
      local slept, stopped = Clock.sleep(Clock.ms(10))
      if slept == nil then return nil, stopped end
    end
  end

  --- Runs `script` as [`Page.run`] does, once for each picture of the page, until its value is true to JavaScript. An exception counts as a no, and is told if the time runs out. It goes on over a new load of the page.
  ---
  ---     assert(page:wait("() => document.querySelectorAll('li').length == 3"))
  function wait(self, script: string, ...: Json.Value): (true) | (nil, Failure)
    local with, unfit = Json.encode(Json.array({ ... }))
    if with == nil then return nil, unfit end
    local value, why = self:_look(script, script, with, "true")
    if value == nil then return nil, why end
    return true
  end

  --- Waits until the first element that shows, matches the CSS `selector`, and has the words `text` in it where they are
  --- given, can be pressed: it stands still, and nothing is over it. Gives its middle. One out of sight is scrolled to.
  function find(self, selector: string, text?: string): (Point) | (nil, Failure)
    local with, unfit = Json.encode(Json.array({ selector, text or "" }))
    if with == nil then return nil, unfit end
    local box, why = self:_look(selector .. (if text == nil then "" else " with " .. text end), FIND, with, "value")
    if box == nil then return nil, why end
    local it = Json.object_of(box) or {}
    return { x = Json.number_of(it["x"]) or 0, y = Json.number_of(it["y"]) or 0 }
  end

  function _mouse(self, kind: string, count: integer): (true) | (nil, Failure)
    local bits: {string: integer} = { left = 1, right = 2, middle = 4 }
    local done, why = self:send("Input.dispatchMouseEvent", {
      type = kind, x = self._at.x, y = self._at.y, button = self._pressed, modifiers = self._held, clickCount = count,
      buttons = if kind == "mouseReleased" then 0 else bits[self._pressed] or 0 end,
    })
    if done == nil then return nil, why end
    return true
  end

  --- Moves the mouse to `x`, `y`, in `steps` equal ones, 1 by default. With a button down, that is a drag.
  function move(self, x: number, y: number, steps?: integer): (true) | (nil, Failure)
    local from, many = self._at, math.max(steps or 1, 1)
    for step = 1, many do
      self._at = { x = from.x + ((x - from.x) * step) / many, y = from.y + ((y - from.y) * step) / many }
      local done, why = self:_mouse("mouseMoved", 0)
      if done == nil then return nil, why end
    end
    return true
  end

  --- Presses a button of the mouse, "left" by default, and holds it until [`Page.release`]. `count` is 2 for the
  --- second press of a double click.
  function hold(self, button?: Button, count?: integer): (true) | (nil, Failure)
    self._pressed = button or "left"
    return self:_mouse("mousePressed", count or 1)
  end

  --- Lets go of the button that [`Page.hold`] pressed.
  function release(self, count?: integer): (true) | (nil, Failure)
    local done, why = self:_mouse("mouseReleased", count or 1)
    self._pressed = "none"
    if done == nil then return nil, why end
    return true
  end

  --- The place that `target` names, as [`Page.find`] finds one.
  function _place(self, target: string | Point, text: string?): (Point) | (nil, Failure)
    if target is string then return self:find(target, text) end
    return target
  end

  --- Clicks on `target` with the mouse: a CSS selector, which [`Page.find`] waits for, or a place.
  ---
  ---     assert(page:click("nav a", { text = "Settings" }))
  ---     assert(page:click({ x = 40, y = 200 }, { count = 2 }))
  function click(self, target: string | Point, options?: ClickOptions): (true) | (nil, Failure)
    local how: ClickOptions = options or {}
    local place, why = self:_place(target, how.text)
    if place == nil then return nil, why end
    local moved, unmoved = self:move(place.x, place.y)
    if moved == nil then return nil, unmoved end
    for count = 1, how.count or 1 do
      local down, not_down = self:hold(how.button, count)
      if down == nil then return nil, not_down end
      local up, not_up = self:release(count)
      if up == nil then return nil, not_up end
    end
    return true
  end

  --- Turns the wheel of the mouse where it is: `down` pixels, and `right` ones. A negative one goes the other way.
  function wheel(self, down: number, right?: number): (true) | (nil, Failure)
    local done, why = self:send("Input.dispatchMouseEvent",
      { type = "mouseWheel", x = self._at.x, y = self._at.y, deltaX = right or 0, deltaY = down, modifiers = self._held })
    if done == nil then return nil, why end
    return true
  end

  --- Says where the fingers on the screen are now, each with a place of its own in the list. More than before is a
  --- touch, as many is a move, and none lifts all.
  ---
  ---     assert(page:fingers({ { x = 200, y = 600 } }))
  ---     assert(page:fingers({ { x = 200, y = 300 } }))
  ---     assert(page:fingers({}))
  function fingers(self, places: {Point}): (true) | (nil, Failure)
    local points: mut {Json.Value} = {}
    for i, at in ipairs(places) do
      points[i] = { x = at.x, y = at.y, id = i }
    end
    local kind = if #places > self._fingers then "touchStart" elseif #places < self._fingers then "touchEnd" else "touchMove" end
    if #places == 0 and self._fingers == 0 then return true end
    self._fingers = #places
    local done, why = self:send("Input.dispatchTouchEvent", { type = kind, touchPoints = Json.array(points), modifiers = self._held })
    if done == nil then return nil, why end
    return true
  end

  --- Taps `target` with a finger: a CSS selector, which [`Page.find`] waits for with the words `text`, or a place.
  function tap(self, target: string | Point, text?: string): (true) | (nil, Failure)
    local place, why = self:_place(target, text)
    if place == nil then return nil, why end
    local down, not_down = self:fingers({ place })
    if down == nil then return nil, not_down end
    return self:fingers({})
  end

  --- The command that presses the key `name`, or lets go of it.
  function _key(self, name: string, down: boolean): (Devtools.Command) | (nil, Failure)
    local bit = keys.modifiers[name] or 0
    self._held = if down then self._held | bit else self._held & ~bit end
    local key = keys.find(name, (self._held & keys.modifiers["Shift"]!) ~= 0)
    if key == nil then return nil, Failure.new("browser: no key is named " .. name) end
    -- With Control, Alt or Meta down, a key is a command and types nothing.
    local text = if down and (self._held & ~keys.modifiers["Shift"]!) == 0 then key.text else "" end
    return { name = "Input.dispatchKeyEvent", with = {
      type = if not down then "keyUp" elseif text == "" then "rawKeyDown" else "keyDown" end,
      key = key.key, code = key.code, windowsVirtualKeyCode = key.number, text = text, unmodifiedText = text, modifiers = self._held,
    } }
  end

  --- Types `text` with the keyboard, a key for each character. One that a US keyboard does not have goes in without a key.
  function type(self, text: string): (true) | (nil, Failure)
    local commands: mut {Devtools.Command} = {}
    for _, code in utf8.codes(text) do
      local character = utf8.char(code)
      if keys.find(character, false) == nil then
        commands[#commands + 1] = { name = "Input.insertText", with = { text = character } }
      else
        commands[#commands + 1] = assert(self:_key(character, true))
        commands[#commands + 1] = assert(self:_key(character, false))
      end
    end
    return self:_send_all(commands)
  end

  --- Presses a key, such as "Enter", "ArrowLeft" or "a", or several at once, such as "Control+Shift+z". The names are
  --- those of `KeyboardEvent.key`.
  function press(self, chord: string): (true) | (nil, Failure)
    local names, held = keys.chord(chord), self._held
    local commands: mut {Devtools.Command} = {}
    for _, name in ipairs(names) do
      local one, why = self:_key(name, true)
      if one == nil then
        self._held = held
        return nil, why
      end
      commands[#commands + 1] = one
    end
    for i = #names, 1, -1 do
      commands[#commands + 1] = assert(self:_key(names[i]!, false))
    end
    return self:_send_all(commands)
  end

  --- Presses the key `name` and holds it until [`Page.key_up`], as Shift for a click.
  function key_down(self, name: string): (true) | (nil, Failure)
    local one, why = self:_key(name, true)
    if one == nil then return nil, why end
    return self:_send_all({ one })
  end

  --- Lets go of the key that [`Page.key_down`] pressed.
  function key_up(self, name: string): (true) | (nil, Failure)
    local one, why = self:_key(name, false)
    if one == nil then return nil, why end
    return self:_send_all({ one })
  end

  --- Gives what shows the size `width` by `height`, as a person does who turns the phone or opens its keyboard, and
  --- `scale` pixels of the screen for one of the page, as many as before by default.
  function resize(self, width: integer, height: integer, scale?: number): (true) | (nil, Failure)
    self._scale = scale or self._scale
    local done, why = self:send("Emulation.setDeviceMetricsOverride",
      { width = width, height = height, deviceScaleFactor = self._scale, mobile = self._phone })
    if done == nil then return nil, why end
    return true
  end

  --- A picture of what shows, or of `area` of the page, as the bytes of a PNG. [`Image.decode`] gives its pixels.
  function screenshot(self, area?: Area): (string) | (nil, Failure)
    local how: mut {string: Json.Value} = { format = "png" }
    if area ~= nil then
      how["clip"] = { x = area.x, y = area.y, width = area.width, height = area.height, scale = 1 }
      how["captureBeyondViewport"] = true
    end
    local taken, why = self:send("Page.captureScreenshot", how)
    if taken == nil then return nil, why end
    return Codec.unbase64(text_of(taken, "data"))
  end

  --- Answers what the page and its workers ask of each address that `pattern` stands for, in which "*" is any text:
  --- `answer` gives the reply, or nil to let the network give it. Of two patterns that fit, the later one counts. Where
  --- the browser asks an address of another site for leave first, that "OPTIONS" request comes here too.
  ---
  ---     assert(page:answer("https://api.example.com/*", function(request: Browser.Request): Browser.Reply?
  ---       return { headers = { ["access-control-allow-origin"] = "*" }, body = "{}" }
  ---     end))
  function answer(self, pattern: string, answer: function(request: Request): Reply?): (true) | (nil, Failure)
    table.insert(self._answers, 1, { pattern = pattern, answer = answer })
    local sessions: mut {string} = {}
    for session in pairs(self._sessions) do
      sessions[#sessions + 1] = session
    end
    for _, session in ipairs(sessions) do
      local done, why = self._link:ask(session, "Fetch.enable", self:_asked(), by(self._patience))
      if done == nil and session == self._session then return nil, why end
    end
    return true
  end

  --- What Chromium is to hold for this program to answer.
  function _asked(self): Object
    local patterns: mut {Json.Value} = {}
    for i, one in ipairs(self._answers) do
      patterns[i] = { urlPattern = (one.pattern:gsub("[\\?]", "\\%0")) }
    end
    return { patterns = Json.array(patterns) }
  end

  --- Answers a request that Chromium holds, or lets it go on.
  function _reply(self, session: string, says: Object)
    local asks = part(says, "request")
    local headers: mut {string: string} = {}
    for name, value in pairs(part(asks, "headers")) do
      headers[name] = Json.string_of(value) or ""
    end
    local body: mut {string} = {}
    for _, one in ipairs(Json.array_of(asks["postDataEntries"]) or {}) do
      local bytes, _ = Codec.unbase64(text_of(Json.object_of(one) or {}, "bytes"))
      body[#body + 1] = bytes or ""
    end
    local request: Request = {
      url = text_of(asks, "url"), method = Json.string_of(asks["method"]) or "GET", headers = headers,
      body = table.concat(body),
    }
    local id = text_of(says, "requestId")
    for _, one in ipairs(self._answers) do
      if fits(one.pattern, request.url) then
        local ran, reply = pcall(one.answer, request)
        if not ran then
          add(self.errors, "the answer to " .. request.url .. " raised: " .. tostring(reply))
          local _, _ = self._link:post(session, "Fetch.failRequest", { requestId = id, errorReason = "Failed" })
          return
        end
        if reply ~= nil then
          local done, why = self._link:ask(session, "Fetch.fulfillRequest", {
            requestId = id, responseCode = reply.status or 200, responseHeaders = listed(reply.headers or {}),
            body = Codec.base64(reply.body or ""),
          }, by(self._patience))
          -- Chromium refuses a reply that cannot be one, and also one to a request that the page has given up.
          if done == nil and self._link:ask(session, "Fetch.failRequest", { requestId = id, errorReason = "Failed" },
              by(self._patience)) ~= nil then
            add(self.errors, "the answer to " .. request.url .. ": " .. why.message)
          end
          return
        end
        break
      end
    end
    local _, _ = self._link:post(session, "Fetch.continueRequest", { requestId = id })
  end

  --- Closes the page and forgets its storage.
  function close(self): (true) | (nil, Failure)
    self._pages[self._context] = nil
    local done, why = self._link:ask("", "Target.disposeBrowserContext", { browserContextId = self._context }, by(self._patience))
    if done == nil then return nil, why end
    return true
  end

  function __close(self)
    -- The task may be one that is killed, which cannot wait.
    self._pages[self._context] = nil
    local _, _ = self._link:post("", "Target.disposeBrowserContext", { browserContextId = self._context })
  end
end

--- A Chromium that runs. It ends as the variable that holds it closes.
local class Browser
  --- A page that [`Browser.page`] opened.
  type Page = Page
  type PageOptions = PageOptions
  type ClickOptions = ClickOptions
  type Button = Button
  type Point = Point
  type Area = Area
  type Request = Request
  type Reply = Reply

  record Options
    --- The program to start: by default what COSMIC_BROWSER names, or else the first Chromium or Chrome on the PATH or
    --- in /Applications.
    program?: string
    --- More switches for it.
    args?: {string}
  end

  _link: Devtools.Link
  --- By the context of each.
  _pages: mut {string: Page}

  --- Opens an empty page, which shares nothing with another one.
  function page(self, options?: PageOptions): (Page) | (nil, Failure)
    local how: PageOptions = options or {}
    local patience = how.timeout_ns or PATIENCE
    local deadline = by(patience)
    local made, why = self._link:ask("", "Target.createBrowserContext", {}, deadline)
    if made == nil then return nil, why end
    local context = text_of(made, "browserContextId")
    local page: Page = {
      errors = {}, console = {}, _link = self._link, _pages = self._pages, _context = context, _phone = how.phone == true, _patience = patience,
      _session = "", _frame = "", _sessions = {}, _answers = {}, _documents = {}, _loaded = false, _refused = "", _scale = how.scale or 1, _held = 0, _at = { x = 0, y = 0 },
      _pressed = "none", _fingers = 0,
    }
    self._pages[context] = page
    local whole = false
    local _ <close> = Defer.new(function()
      if not whole then page:__close() end
    end)
    local opened, unopened = self:_open(page, how, deadline)
    if opened == nil then return nil, unopened end
    whole = true
    return page
  end

  --- Opens `page` in its context, and makes it what `how` says.
  function _open(self, page: Page, how: PageOptions, deadline: integer): (true) | (nil, Failure)
    local opened, closed = self._link:ask("", "Target.createTarget", { url = "about:blank", browserContextId = page._context }, deadline)
    if opened == nil then return nil, closed end
    local there, late = self._link:await("", deadline, "a page", function(): boolean?
      return if page._session ~= "" then true else nil end
    end)
    if there == nil then return nil, late end
    local ready, unready = page:_send_all({
      { name = "Emulation.setFocusEmulationEnabled", with = { enabled = true } },
      { name = "Emulation.setTouchEmulationEnabled", with = { enabled = page._phone, maxTouchPoints = if page._phone then 5 else 1 end } },
    })
    if ready == nil then return nil, unready end
    return page:resize(how.width or 1280, how.height or 720)
  end

  --- Ends Chromium, and every page with it.
  function close(self)
    self._link:close()
  end

  function __close(self)
    self:close()
  end
end

--- Follows what belongs to a page: the page itself, its workers, and the pages that it opens. Each waits until it is set
--- up, so nothing that it does is missed.
local function attached(link: Devtools.Link, page: Page?, says: Object)
  local session = text_of(says, "sessionId")
  local info = part(says, "targetInfo")
  local kind = text_of(info, "type")
  local commands: mut {Devtools.Command} = {}
  if page ~= nil then
    page._sessions[session] = true
    commands = {
      { name = "Runtime.enable", with = {} },
      { name = "Log.enable", with = {} },
      { name = "Target.setAutoAttach", with = { autoAttach = true, waitForDebuggerOnStart = true, flatten = true } },
    }
    if kind == "page" then
      commands[#commands + 1] = { name = "Page.enable", with = {} }
      commands[#commands + 1] = { name = "Page.setLifecycleEventsEnabled", with = { enabled = true } }
    end
    local asked = page:_asked()
    if #page._answers > 0 then commands[#commands + 1] = { name = "Fetch.enable", with = asked } end
  end
  commands[#commands + 1] = { name = "Runtime.runIfWaitingForDebugger", with = {} }
  for _, one in ipairs(commands) do
    if link:post(session, one.name, one.with) == nil then return end
  end
  if page ~= nil and kind == "page" and page._session == "" then
    page._session, page._frame = session, text_of(info, "targetId")
  end
end

--- Takes an event of `session`, which is one of `page`.
local function happened(link: Devtools.Link, page: Page, session: string, event: string, says: Object)
  if event == "Runtime.exceptionThrown" then
    add(page.errors, words_of(part(says, "exceptionDetails")))
  elseif event == "Runtime.consoleAPICalled" then
    local words: mut {string} = {}
    for _, value in ipairs(Json.array_of(says["args"]) or {}) do
      local one = Json.object_of(value) or {}
      local it = one["value"]
      local written, _ = Json.encode(if it == nil then Json.null else it end)
      words[#words + 1] = if it is string then it else Json.string_of(one["description"]) or
          Json.string_of(one["unserializableValue"]) or (if it == nil then "undefined" else written or "" end) end
    end
    add(page.console, table.concat(words, " "))
  elseif event == "Log.entryAdded" then
    local entry = part(says, "entry")
    add(page.console, text_of(entry, "text") .. " " .. text_of(entry, "url"))
  elseif event == "Fetch.requestPaused" then
    Poll.spawn(function() page:_reply(session, says) end)
  elseif event == "Page.javascriptDialogOpening" then
    -- Nobody is there to answer, and the page stands still until someone does.
    local _, _ = link:post(session, "Page.handleJavaScriptDialog", { accept = says["type"] == "beforeunload" })
  elseif session ~= page._session then
    return
  elseif event == "Page.frameNavigated" then
    local frame = part(says, "frame")
    if frame["parentId"] == nil then
      add(page._documents, text_of(frame, "loaderId"))
      page._loaded, page._refused = false, text_of(frame, "unreachableUrl")
    end
  elseif event == "Page.lifecycleEvent" then
    if says["name"] == "load" and says["frameId"] == page._frame and text_of(says, "loaderId") == page._documents[#page._documents] then
      page._loaded = true
    end
  end
end

--- The program of [`Browser.Options`]'s `program`.
local function program_of(given?: string): (string) | (nil, Failure)
  local named = given or Env.get("COSMIC_BROWSER")
  for _, name in ipairs(if named == nil then PROGRAMS else { named } end) do
    local found, none = Proc.find(name)
    if found ~= nil then
      -- Chromium starts in a directory of its own.
      if found:sub(1, 1) == "/" then return found end
      local here, lost = Fs.absolute(".")
      if here == nil then return nil, lost end
      return here .. "/" .. found
    end
    if named ~= nil then return nil, none end
  end
  for _, path in ipairs(APPLICATIONS) do
    local there, _ = sys.access(path, sys.X_OK)
    if there then return path end
  end
  return nil, Failure.system(sys.ENOENT, nil, "browser: no Chromium or Chrome is on the PATH; COSMIC_BROWSER can name one")
end

--- Starts Chromium without a window, in a task of [`Poll.run`]. Where there is none, the failure's errno is
--- [`sys.ENOENT`], so that a test can skip.
function Browser.start(options?: Browser.Options): (Browser) | (nil, Failure)
  if not Poll.in_task() then error("browser: Browser.start outside a task of Poll.run", 2) end
  local how: Browser.Options = options or {}
  local program, none = program_of(how.program)
  if program == nil then return nil, none end
  local pages: mut {string: Page} = {}
  local owners: mut {string: Page} = {}
  local link, why = Devtools.start(program, how.args or {})
  if link == nil then return nil, why end
  local whole = false
  local _ <close> = Defer.new(function()
    if not whole then link:close() end
  end)
  link.heard = function(session: string, event: string, says: Object)
    if event == "Target.attachedToTarget" then
      local info = part(says, "targetInfo")
      -- The browser and each page tell of a service worker. It is followed once, for the browser.
      local again = session ~= "" and info["type"] == "service_worker"
      local page = if again then nil else pages[text_of(info, "browserContextId")] end
      attached(link, page, says)
      if page ~= nil then owners[text_of(says, "sessionId")] = page end
    elseif event == "Target.detachedFromTarget" then
      local gone = text_of(says, "sessionId")
      local page = owners[gone]
      if page ~= nil then page._sessions[gone] = nil end
      owners[gone] = nil
    else
      local page = owners[session]
      if page ~= nil then happened(link, page, session, event, says) end
    end
  end
  local ready, unready = link:ask("", "Target.setAutoAttach",
    { autoAttach = true, waitForDebuggerOnStart = true, flatten = true }, by(STARTING))
  if ready == nil then return nil, unready end
  whole = true
  return { _link = link, _pages = pages }
end

return Browser
