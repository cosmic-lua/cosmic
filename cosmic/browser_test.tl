local Browser = require("cosmic.browser")
local Clock = require("cosmic.clock")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")

-- A sandboxed worker cannot start Chromium. So these run where COSMIC_BROWSER names one, with COSMIC_TEST_SANDBOX=0.
Test.policy{
  loopback = { "127.0.0.1" },
  env = { "PATH", "COSMIC_BROWSER" },
  requires = { "env:COSMIC_BROWSER" },
}

--- Serves each page of `files` at its path, and gives `body` a browser and the address.
local function driving(files: {string: string}, body: function(browser: Browser, url: string))
  local said = assert(Server.serving({ handle = function(request: Server.Request): Server.Reply
    local text = files[request.path]
    if text == nil then return { status = 404 } end
    local kind = if request.path:find("%.js$") ~= nil then "text/javascript" else "text/html; charset=utf-8" end
    return { status = 200, headers = { ["Content-Type"] = kind }, body = text }
  end }, function(address: Net.Address)
    local browser <close> = assert(Browser.start())
    body(browser, "http://127.0.0.1:" .. tostring(address.port) .. "/")
  end))
  assert(#said == 0, said[1])
end

local function same(want: Json.Value, got: Json.Value)
  local differences = Json.diff(want, got)
  local first = differences[1]
  if first ~= nil then
    error("at " .. first.path .. ": wanted " .. (Json.encode(want) or "?") .. ", got " .. (Json.encode(got) or "?"), 2)
  end
  assert(first == nil)
end

local FORM <const> = [[<!doctype html><title>Form</title><style>body { margin: 0 } button { position: absolute; top: 2000px }</style>
<input id=name><p id=said></p><button>Other</button><button>Send</button>
<script>
  const heard = [];
  for (const kind of ['keydown', 'keyup', 'mousedown', 'mouseup', 'mousemove', 'dblclick', 'wheel'])
    addEventListener(kind, event => heard.push([kind, event.key ?? event.button, event.shiftKey]));
  for (const it of document.querySelectorAll('button')) it.onclick = () => { said.textContent = `${it.textContent} ${document.querySelector('#name').value}`; };
</script>]]

local function test_a_page_is_driven_with_the_mouse_and_the_keyboard()
  driving({ ["/"] = FORM }, function(browser: Browser, url: string)
    local page = assert(browser:page({ width = 800, height = 600 }))
    assert(page:go(url))
    same("Form", page:run("document.title")!)
    same({ 800, 600, 1 }, page:run("[innerWidth, innerHeight, devicePixelRatio]")!)
    assert(page:click("#name"))
    assert(page:type("Ada é?"))
    assert(page:press("Shift+ArrowLeft"))
    assert(page:press("!"))
    assert(page:press("Control+a"))
    same({ "Ada é!", 0, 6 }, page:run("() => { const it = document.querySelector('#name'); return [it.value, it.selectionStart, it.selectionEnd]; }")!)
    -- One that is out of sight is scrolled to.
    assert(page:click("button", { text = "Send" }))
    same("Send Ada é!", page:run("said.textContent")!)
    must(page:run("heard.length = 0"))
    assert(page:key_down("Shift"))
    assert(page:click({ x = 10, y = 300 }, { count = 2, button = "right" }))
    assert(page:key_up("Shift"))
    same(Json.array({ Json.array({ "keydown", "Shift", true }), Json.array({ "mousemove", 0, true }),
      Json.array({ "mousedown", 2, true }), Json.array({ "mouseup", 2, true }),
      Json.array({ "mousedown", 2, true }), Json.array({ "mouseup", 2, true }), Json.array({ "keyup", "Shift", false }) }),
      must(page:run("heard")))
    local was = page:run("scrollY")!
    assert(page:wheel(-500))
    assert(page:wait("was => scrollY < was", was))
    assert(#page.errors == 0, page.errors[1])
  end)
end

local function test_a_drag_moves_in_steps()
  driving({ ["/"] = "<!doctype html><script>const at = []; addEventListener('mousemove', event => at.push([event.clientX, event.buttons]))</script>" },
    function(browser: Browser, url: string)
      local page = assert(browser:page())
      assert(page:go(url))
      assert(page:move(100, 50))
      assert(page:hold())
      assert(page:move(300, 50, 2))
      assert(page:release())
      assert(page:move(310, 50))
      same(Json.array({ Json.array({ 100, 0 }), Json.array({ 200, 1 }), Json.array({ 300, 1 }), Json.array({ 310, 0 }) }), page:run("at")!)
    end)
end

local PHONE <const> = [[<!doctype html><meta name=viewport content="width=device-width"><style>body { margin: 0; height: 4000px }</style>
<button style="width: 200px; height: 80px" onclick="heard.push('click')">Press</button>
<script>
  const heard = [];
  for (const kind of ['touchstart', 'touchmove', 'touchend']) addEventListener(kind, event => heard.push(kind + event.touches.length));
</script>]]

local function test_a_phone_has_fingers()
  driving({ ["/"] = PHONE }, function(browser: Browser, url: string)
    local page = assert(browser:page({ width = 393, height = 852, scale = 3, phone = true }))
    assert(page:go(url))
    same({ 393, 3, true, true }, page:run("[innerWidth, devicePixelRatio, 'ontouchstart' in window, matchMedia('(pointer: coarse)').matches]")!)
    assert(page:tap("button"))
    assert(page:wait("() => heard.includes('click')"))
    same({ "touchstart1", "touchend0", "click" }, page:run("heard.splice(0)")!)
    assert(page:fingers({ { x = 100, y = 500 } }))
    assert(page:fingers({ { x = 100, y = 500 }, { x = 200, y = 500 } }))
    assert(page:fingers({}))
    same({ "touchstart1", "touchstart2", "touchend1", "touchend0" }, page:run("heard")!)
    -- A finger scrolls.
    assert(page:fingers({ { x = 100, y = 700 } }))
    for step = 1, 10 do
      assert(page:fingers({ { x = 100, y = 700 - 40 * step } }))
    end
    assert(page:fingers({}))
    assert(page:wait("() => scrollY > 200"))
    assert(page:resize(852, 393))
    assert(page:wait("() => innerWidth == 852"))
  end)
end

local function test_a_program_answers_addresses_for_a_page_and_its_workers()
  driving({ ["/"] = "<!doctype html>", ["/worker.js"] = "fetch('https://far.example/b?1').then(it => it.text()).then(it => postMessage(it))", ["/near"] = "near" },
    function(browser: Browser, url: string)
      local page = assert(browser:page())
      local asked: mut {string} = {}
      assert(page:answer("https://far.example/*", function(request: Browser.Request): Browser.Reply?
        asked[#asked + 1] = request.method .. " " .. request.url .. " " .. request.body
        return { status = 201, headers = { ["access-control-allow-origin"] = "*" }, body = "far" }
      end))
      assert(page:go(url))
      same({ 201, "far" }, page:run("async () => { const it = await fetch('https://far.example/a', {method: 'POST', body: 'x'}); return [it.status, await it.text()]; }")!)
      same("far", page:run("() => new Promise(done => { new Worker('worker.js').onmessage = event => done(event.data); })")!)
      assert(table.concat(asked, "\n") == "POST https://far.example/a x\nGET https://far.example/b?1 ", table.concat(asked, "\n"))
      -- The later of two counts, and one that gives nothing leaves the address to the network.
      assert(page:answer("*/near", function(_: Browser.Request): Browser.Reply?
        return { body = "nearer" }
      end))
      same("nearer", page:run("async () => (await fetch('near')).text()")!)
      assert(page:answer("*/near", function(_: Browser.Request): Browser.Reply? return nil end))
      same("near", page:run("async () => (await fetch('near')).text()")!)
      assert(page:answer("*/near", function(_: Browser.Request): Browser.Reply? error("no idea") end))
      assert(page:run("async () => (await fetch('near')).text()") == nil)
      assert(page.errors[1]!:find("no idea", 1, true) ~= nil)
    end)
end

local function test_what_a_page_raises_and_writes_is_kept()
  driving({ ["/"] = "<!doctype html><script>console.log('one', 2, {three: 3}); alert('hi'); setTimeout(() => { throw new Error('late'); }); new Worker('worker.js');</script>",
    ["/worker.js"] = "throw new Error('from the worker')" },
    function(browser: Browser, url: string)
      local page = assert(browser:page())
      assert(page:go(url))
      assert(page.console[1] == "one 2 Object", page.console[1])
      while #page.errors < 2 do assert(Clock.sleep(Clock.ms(5))) end
      local all = table.concat(page.errors, "\n")
      assert(all:find("Error: late", 1, true) ~= nil and all:find("Error: from the worker", 1, true) ~= nil, all)
    end)
end

local function test_each_page_is_a_person_of_its_own()
  driving({ ["/"] = "<!doctype html><body style='margin: 0; background: #f00'>" }, function(browser: Browser, url: string)
    local one, two = assert(browser:page({ width = 40, height = 30 })), assert(browser:page())
    assert(one:go(url))
    assert(two:go(url))
    must(one:run("localStorage.setItem('name', 'one')"))
    same(Json.null, two:run("localStorage.getItem('name')")!)
    assert(one:reload())
    same("one", one:run("localStorage.getItem('name')")!)
    local picture = assert(Image.decode(assert(one:screenshot())))
    assert(picture.width == 40 and picture.height == 30 and picture.rgba:sub(1, 4) == "\255\0\0\255")
    local part = assert(Image.decode(assert(one:screenshot({ x = 5, y = 5, width = 10, height = 60 }))))
    assert(part.width == 10 and part.height == 60)
    assert(two:close())
    assert(two:run("1") == nil)
  end)
end

local function test_a_failure_says_what_was_wrong()
  driving({ ["/"] = "<!doctype html><button>Under</button><div style='position: fixed; inset: 0' id=over></div><i style='display: none'></i>" },
    function(browser: Browser, url: string)
      local page = assert(browser:page({ timeout_ns = Clock.ms(300) }))
      local function fails(got: any, why: any, words: string)
        assert(got == nil)
        assert(tostring(why):find(words, 1, true) ~= nil, tostring(why))
      end
      local gone, unreachable = page:go("http://127.0.0.1:1/")
      fails(gone, unreachable, "http://127.0.0.1:1/")
      assert(page:go(url))
      local ran, raised = page:run("() => { throw new Error('no'); }")
      fails(ran, raised, "Error: no")
      local waited, late = page:wait("() => window.nothing.here")
      fails(waited, late, "Cannot read properties of undefined")
      assert(late ~= nil and late.kind == "timeout")
      local pressed, covered = page:click("button")
      fails(pressed, covered, 'it is under <div style="position: fixed; inset: 0" id="over">')
      local none, missing = page:click("button", { text = "Other" })
      fails(none, missing, "button with Other: nothing matches")
      local hidden, unseen = page:click("i")
      fails(hidden, unseen, "it does not show")
      local typed, unknown = page:press("Control+Nothing")
      fails(typed, unknown, "no key is named Nothing")
      must(page:run("'still here'"))
      local stuck, forever = page:run("new Promise(() => {})")
      fails(stuck, forever, "took too long")
    end)
end

local function test_a_wait_goes_on_over_a_new_load()
  driving({ ["/"] = "<!doctype html><script>setTimeout(() => { location = 'next'; }, 50)</script>", ["/next"] = "<!doctype html><h1>Next</h1>" },
    function(browser: Browser, url: string)
      local page = assert(browser:page())
      assert(page:go(url))
      assert(page:wait("() => document.querySelector('h1')?.textContent == 'Next'"))
      assert(page:wait("document.querySelector('h1')"))
      assert(page:go(url .. "next#part"))
    end)
end
