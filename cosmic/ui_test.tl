--- Tests of [`cosmic.ui`]: what an app says of its window, and what it does with what it hears.

local Json = require("cosmic.json")
local Svg = require("cosmic.svg")
local Test = require("cosmic.test")
local Ui = require("cosmic.ui")

local record Part
  kind: string
  key?: string
  text?: string
  tone?: string
  value?: string
  hint?: string
  options: {string}
  on?: boolean
  off?: boolean
  part?: number
  at?: integer
  kids: {Part}
  id?: integer
end

local record View
  view: integer
  count: integer
  title: string
  keys?: boolean
  every?: integer
  unsaved?: boolean
  root: Part
end

--- A part of a view, as it was read.
local function part_of(value?: Json.Value): Part
  local fields = Json.object_of(value)!
  local own: mut {Part} = {}
  local options: mut {string} = {}
  for _, kid in ipairs(Json.array_of(fields["kids"]) or {}) do
    own[#own + 1] = part_of(kid)
  end
  for _, option in ipairs(Json.array_of(fields["options"]) or {}) do
    options[#options + 1] = Json.string_of(option)!
  end
  return {
    kind = Json.string_of(fields["kind"])!,
    key = Json.string_of(fields["key"]),
    text = Json.string_of(fields["text"]),
    tone = Json.string_of(fields["tone"]),
    value = Json.string_of(fields["value"]),
    hint = Json.string_of(fields["hint"]),
    options = options,
    on = Json.boolean_of(fields["on"]),
    off = Json.boolean_of(fields["off"]),
    part = Json.number_of(fields["part"]),
    at = Json.integer_of(fields["at"]),
    id = Json.integer_of(fields["id"]),
    kids = own,
  }
end

--- What `window` says to `line`.
local function heard(window: Ui.Window, line: string): View
  local fields = Json.decode_object(Ui.hear(window, line)!)!
  return {
    view = Json.integer_of(fields["view"])!,
    count = Json.integer_of(fields["count"])!,
    title = Json.string_of(fields["title"])!,
    every = Json.integer_of(fields["every"]),
    unsaved = Json.boolean_of(fields["unsaved"]),
    keys = Json.boolean_of(fields["keys"]),
    root = part_of(fields["root"]),
  }
end

--- An app that draws `draw`.
local function drawing(draw: function(): Ui.Node): Ui.Window
  return Ui.window({ title = "Test", draw = draw })
end

local function test_a_button_changes_what_is_drawn_next()
  local count = 0
  local window = drawing(function(): Ui.Node
    return Ui.row({ Ui.text(tostring(count)), Ui.button("More", function() count = count + 1 end, { main = true }) })
  end)
  local first = heard(window, "{}")
  assert(first.view == 1 and first.count == 0 and first.title == "Test" and first.every == nil)
  local parts = first.root.kids
  assert(first.root.kind == "row" and #parts == 2)
  assert(parts[1]!.text == "0" and parts[1]!.id == nil)
  assert(parts[2]!.kind == "button" and parts[2]!.on == true and parts[2]!.id == 1)
  local second = heard(window, '{"view": 1, "node": 1, "event": "press", "count": 5}')
  assert(second.view == 2 and second.count == 5 and second.root.kids[1]!.text == "1")
  -- What is drawn for another reason says still what it heard last.
  assert(heard(window, '{"files": ["a"]}').count == 5)
end

local function test_a_press_is_of_the_view_that_was_seen()
  local names: mut {string} = { "one", "two" }
  local pressed = ""
  local window = drawing(function(): Ui.Node
    local all: mut {Ui.Node} = {}
    for _, name in ipairs(names) do
      all[#all + 1] = Ui.button(name, function() pressed = name end)
    end
    return Ui.column(all)
  end)
  heard(window, "{}")
  -- The list is another before the press on "two" comes.
  table.remove(names, 1)
  heard(window, "{}")
  heard(window, '{"view": 1, "node": 2, "event": "press"}')
  assert(pressed == "two", pressed)
  pressed = ""
  heard(window, '{"view": 1, "node": 9, "event": "press"}')
  assert(pressed == "")
  -- However many views are on their way, the one that the desktop has counts.
  for _ = 1, 50 do
    heard(window, '{"view": 1, "tick": true}')
  end
  heard(window, '{"view": 1, "node": 1, "event": "press"}')
  assert(pressed == "one", pressed)
  pressed = ""
  heard(window, '{"view": 2}')
  heard(window, '{"view": 1, "node": 1, "event": "press"}')
  assert(pressed == "", "a press of a view that is gone does nothing")
end

local function test_fields_tell_their_text()
  local text, on, choice, entered = "", false, "a", ""
  local window = drawing(function(): Ui.Node
    return Ui.card("", {
      Ui.field("Name", text, {
        hint = "yours",
        change = function(now: string) text = now end,
        enter = function(now: string) entered = now end,
      }),
      Ui.check("On", on, function(now: boolean) on = now end, "done"),
      Ui.choice("Which", { "a", "b" }, choice, function(now: string) choice = now end),
      Ui.field("", "", { long = true }),
    })
  end)
  local parts = heard(window, "{}").root.kids
  assert(#parts == 4, "a card with no title has none")
  assert(parts[1]!.kind == "field" and parts[1]!.text == "Name" and parts[1]!.hint == "yours" and parts[1]!.value == "")
  assert(parts[2]!.kind == "check" and parts[2]!.on == false and parts[2]!.tone == "done")
  assert(parts[3]!.options[2] == "b" and parts[3]!.value == "a")
  assert(parts[4]!.kind == "long")
  heard(window, '{"view": 1, "node": 1, "event": "change", "value": "Ada"}')
  heard(window, '{"view": 1, "node": 1, "event": "enter", "value": "Ada!"}')
  heard(window, '{"view": 1, "node": 2, "event": "change", "value": "yes"}')
  -- One with nothing to do does nothing.
  heard(window, '{"view": 1, "node": 4, "event": "enter", "value": "x"}')
  parts = heard(window, '{"view": 1, "node": 3, "event": "change", "value": "b"}').root.kids
  assert(parts[1]!.value == "Ada" and entered == "Ada!" and parts[2]!.on == true and parts[3]!.value == "b")
  heard(window, '{"view": 1, "node": 2, "event": "change", "value": ""}')
  assert(on == false)
end

local function test_files_and_time_come_before_the_view()
  local seen: mut {string} = {}
  local app: Ui.App = {
    title = "Test",
    draw = function(): Ui.Node return Ui.text(table.concat(seen, " ")) end,
    changed = function(path: string) seen[#seen + 1] = path end,
    tick = function() seen[#seen + 1] = "tick" end,
  }
  local window = Ui.window(app)
  local view = heard(window, '{"files": ["a.md", "b.md"]}')
  assert(view.root.text == "a.md b.md" and view.every == 60)
  assert(heard(window, '{"tick": true}').root.text == "a.md b.md tick")
  local often: Ui.App = { title = "Test", draw = app.draw, tick = app.tick, every = 0 }
  assert(heard(Ui.window(often), "{}").every == 1)
end

local function test_a_field_that_typing_goes_to_says_so()
  local function draw(): Ui.Node
    return Ui.column{ Ui.field("Find", "", { focus = true }), Ui.field("Note", "", { long = true }) }
  end
  local window = Ui.window({ title = "Test", draw = draw })
  local view = Json.decode_object(Ui.hear(window, "{}")!)!
  local kids = Json.array_of(Json.object_of(view["root"])!["kids"])!
  assert(Json.object_of(kids[1])!["focus"] == true and Json.object_of(kids[2])!["focus"] == nil)
end

local function test_a_message_is_sent_as_it_was_written()
  local sent = ""
  local window = Ui.window({ title = "Test", draw = function(): Ui.Node
    return Ui.message(function(text: string) sent = text end)
  end })
  local _ = Ui.hear(window, "{}")!
  local _ = Ui.hear(window, '{"view": 1, "node": 1, "event": "send", "value": "two\\nlines", "count": 1}')!
  assert(sent == "two\nlines")
end

local function test_a_key_comes_before_the_view()
  local seen = ""
  local function draw(): Ui.Node return Ui.text(seen) end
  local window = Ui.window({ title = "Test", draw = draw, key = function(key: string)
    seen = seen .. key .. ";"
  end })
  assert(heard(window, "{}").keys == true)
  assert(heard(window, '{"view": 1, "key": "ArrowLeft"}').root.text == "ArrowLeft;")
  assert(heard(window, '{"view": 2, "key": " "}').root.text == "ArrowLeft; ;")
  -- One that takes none is told of none.
  local other = drawing(draw)
  assert(heard(other, "{}").keys == nil and heard(other, '{"key": "a"}').root.text == "ArrowLeft; ;")
end

local function test_where_there_is_no_desktop_a_call_to_it_fails()
  local got, why = Ui.desk("log")
  assert(got == nil and why.message:find("the desktop", 1, true) ~= nil, tostring(why))
end

local function test_the_other_parts()
  local window = drawing(function(): Ui.Node
    return Ui.column({
      Ui.keyed("k", Ui.meter("Half", 0.5)),
      Ui.meter("Too much", 7),
      Ui.meter("None", 0 / 0),
      Ui.table({ "Name" }, { { Ui.text("a") }, { Ui.text("b", "code") } }),
      Ui.picture(Svg.svg(2, 2, nil, Svg.rect(0, 0, 2, 2)), "a square"),
      Ui.card("Title", { Ui.text("in it") }),
      Ui.feed({ Ui.keyed("1", Ui.markdown("a")) }),
    })
  end)
  local parts = heard(window, "{}").root.kids
  assert(parts[1]!.key == "k" and parts[1]!.part == 0.5 and parts[2]!.part == 1 and parts[3]!.part == 0)
  local lines = parts[4]!.kids
  assert(#lines == 3 and lines[1]!.kids[1]!.kind == "head" and lines[1]!.kids[1]!.text == "Name")
  assert(lines[3]!.kids[1]!.kids[1]!.tone == "code")
  assert(parts[5]!.text == "a square" and parts[5]!.value!:find("^<svg") ~= nil)
  assert(parts[6]!.kids[1]!.text == "Title" and #parts[6]!.kids == 2)
  assert(parts[7]!.kind == "feed" and parts[7]!.kids[1]!.key == "1")
end

local function test_files_are_shown_and_a_link_is_the_apps()
  local went = ""
  local window = drawing(function(): Ui.Node
    return Ui.column({
      Ui.image("a.png", "a"),
      Ui.code("local x", "b.tl"),
      Ui.markdown("[a](b)", function(to: string) went = to end),
      Ui.markdown("a"),
    })
  end)
  local parts = heard(window, "{}").root.kids
  assert(parts[1]!.value == "a.png" and parts[2]!.text == "b.tl" and parts[2]!.value == "local x")
  assert(parts[3]!.id == 1 and parts[4]!.id == nil)
  heard(window, '{"view": 1, "node": 1, "event": "press", "value": "b", "count": 1}')
  assert(went == "b")
end

local function test_an_editor_is_not_given_what_it_just_told()
  local text, saves = "a", 0
  local window = Ui.window({
    title = "Text",
    unsaved = function(): boolean return text ~= "a" end,
    draw = function(): Ui.Node
      return Ui.editor("a.tl", text, { change = function(now: string) text = now end, save = function()
        saves = saves + 1
      end, numbers = true, caret = 1 })
    end,
  })
  local first = heard(window, "{}")
  assert(first.unsaved == false and first.root.value == "a" and first.root.at == 1 and first.root.on == true)
  local typed = heard(window, '{"view": 1, "node": 1, "event": "typed", "value": "ab", "count": 1}')
  assert(typed.unsaved == true and typed.root.value == nil and text == "ab")
  assert(heard(window, '{"view": 2, "node": 1, "event": "save", "value": "", "count": 2}').root.value == "ab" and saves == 1)
  assert(heard(window, '{"view": 3, "node": 1, "event": "run", "value": "", "count": 3}').root.value == "ab", "one that it does not hear")
  text = ""
  assert(heard(window, '{"view": 4, "node": 1, "event": "press", "value": ""}').root.value == "", "a button may empty it")
  text = "c"
  assert(heard(window, '{"view": 5, "tick": true}').root.value == "c")
end

local function test_bytes_that_are_no_text_are_shown_all_the_same()
  local window = drawing(function(): Ui.Node return Ui.text("a\xffb") end)
  assert(heard(window, "{}").root.text == "a\u{FFFD}b")
end

--- An app says what it follows, and has each line of it before the next view.
local function test_a_file_that_goes_on_comes_by_lines()
  local got: mut {string} = {}
  local window = Ui.window({
    title = "Talk",
    follows = "/dev/windows/k7f2/session",
    line = function(text: string) table.insert(got, text) end,
    draw = function(): Ui.Node return Ui.text(table.concat(got, "|")) end,
  })
  assert(Ui.hear(window, "{}")!:find('"follows":"/dev/windows/k7f2/session"', 1, true) ~= nil)
  assert(heard(window, '{"lines": ["a", "{\\"b\\": 1}"]}').root.text == 'a|{"b": 1}')
  assert(heard(window, '{"lines": ["c"]}').root.text == 'a|{"b": 1}|c')
end

--- A field for a number says so to the desktop.
local function test_a_field_says_what_it_takes()
  local window = drawing(function(): Ui.Node
    return Ui.field("Guests", "2", { takes = "number" })
  end)
  assert(Ui.hear(window, "{}")!:find('"takes":"number"', 1, true) ~= nil)
end

--- What an app opens goes with the next view, once.
local function test_what_is_opened_goes_with_the_next_view()
  local window = Ui.window({
    title = "Open",
    draw = function(): Ui.Node
      return Ui.button("Go", function()
        Ui.open("guide")
        Ui.edit("notes.md")
        Ui.show("k7f2", { find = "plan" })
      end)
    end,
  })
  assert(Json.decode_object(Ui.hear(window, "{}")!)!["open"] == nil)
  local said = Ui.hear(window, '{"view": 1, "node": 1, "event": "press", "value": "", "count": 1}')!
  assert(Json.canonical(Json.encode_any(Json.decode_object(said)!["open"])!)! ==
      '[{"what":"guide"},{"edit":true,"what":"notes.md"},{"find":"plan","window":"k7f2"}]', said)
  assert(Json.decode_object(Ui.hear(window, "{}")!)!["open"] == nil)
end

local function test_a_surface_is_drawn_when_it_is_asked_for()
  local seen: mut {Ui.Pointer} = {}
  local window = Ui.window({
    title = "Test",
    draw = function(): Ui.Node
      return Ui.surface("Chart", 200, function(pen: Ui.Pen, seconds: number)
        pen:clear("paper")
        pen:rect(1, 2, 3, 4, "ink")
        pen:circle(5, 6, 7, "#ff8800")
        pen:line({ 0, 0, seconds, pen.width }, "link")
        pen:shape({ 0, 0, 1, 0, 1, 1 }, "star")
        pen:text(1, 2, "\xff!", "text")
        pen:rect(0 / 0, 0, 1, 1, "ink")
        pen:line({ 0, math.huge }, "ink")
        pen:line({ 0, 0, 1, 1 }, "ink", 0 / 0)
        pen:rect(0, 0, 1, 1, "\xff")
        pen:shade("fn color", { 1 }, "abcd")
        pen:pixels(0, 0, 1, 1, "\0\0\0\xff")
      end, { moves = true, pointer = function(at: Ui.Pointer) seen[#seen + 1] = at end })
    end,
  })
  local asked = '{"surface": "Chart", "question": 7, "gpu": true, "seconds": 1.5, "width": 300, "height": 200}'
  assert(Ui.hear(window, asked) == '{"marks":[],"moves":false,"question":7,"unknown":true}', "a surface of no view")
  local view = Ui.hear(window, "{}")!
  assert(view:find('"height":200', 1, true) ~= nil and view:find("clear", 1, true) == nil, view)
  local answer = Json.decode_object(Ui.hear(window, asked)!)!
  assert(Json.integer_of(answer["question"]) == 7 and Json.boolean_of(answer["moves"]) == true and answer["view"] == nil)
  local marks = Json.encode(answer["marks"]!)!
  assert(marks == '[["clear","paper"],["rect",1,2,3,4,"ink"],["circle",5,6,7,"#ff8800"],["line",[0,0,1.5,300],"link",1],' ..
      '["shape",[0,0,1,0,1,1],"star"],["text",1,2,"\u{FFFD}!","text",14,"left"],["rect",0,0,1,1,"\u{FFFD}"],["shade","fn color",[1],"YWJjZA=="],["pixels",0,0,1,1,"AAAA/w=="]]', marks)
  -- The bytes go once, and again only to a surface that has none.
  assert(Ui.hear(window, '{"surface": "Chart", "gpu": true, "held": true}')!:find('["shade","fn color",[1],"="]', 1, true) ~= nil)
  assert(Ui.hear(window, '{"surface": "Chart", "gpu": true, "held": false}')!:find('[1],"YWJjZA=="]', 1, true) ~= nil)
  assert(Ui.hear(window, '{"surface": "Chart", "held": true}')!:find("shade", 1, true) == nil, "no card")
  assert(window.view == 1)
  heard(window, '{"view": 1, "node": 1, "event": "pointer", "value": "1.5 20 1 -3", "count": 1}')
  local at = seen[1]!
  assert(at.x == 1.5 and at.y == 20 and at.down and at.wheel == -3)
end

local function test_the_bytes_of_a_shader_that_was_left_out_go_with_the_next()
  local value, name = 1.0, "A"
  local window = drawing(function(): Ui.Node
    return Ui.surface(name, 1, function(pen: Ui.Pen, _: number)
      pen:shade("s", { value }, if value == 1 then "old." else "new." end)
    end)
  end)
  local function shown(): string
    return Ui.hear(window, '{"surface": "' .. name .. '", "gpu": true, "held": true}')!
  end
  heard(window, "{}")
  assert(shown():find("b2xkLg==", 1, true) ~= nil)
  value = 0 / 0
  assert(shown():find("shade", 1, true) == nil)
  value = 2
  assert(shown():find("bmV3Lg==", 1, true) ~= nil)
  -- What a surface had is not kept once it is gone.
  name = "B"
  heard(window, "{}")
  shown()
  assert(window.held["A"] == nil and window.held["B"] == "new.")
end

local function test_a_slider_stands_between_its_ends()
  local stood = 0.0
  local window = drawing(function(): Ui.Node
    return Ui.row({ Ui.slider("a", 0 / 0, function(value: number) stood = value end), Ui.slider("b", 7, function(_: number)
    end) })
  end)
  local parts = heard(window, "{}").root.kids
  assert(parts[1]!.part == 0 and parts[2]!.part == 1)
  heard(window, '{"view": 1, "node": 1, "event": "change", "value": "0.25"}')
  assert(stood == 0.25)
end

local function test_a_window_has_settings()
  local size = 14
  local window = Ui.window({
    title = "Test",
    draw = function(): Ui.Node return Ui.text(tostring(size)) end,
    settings = function(): {Ui.Setting}
      return { { name = "size", value = tostring(size), least = 10, most = 30, change = function(value: string)
        size = math.tointeger(tonumber(value)) or 0
      end } }
    end,
  })
  local first = Ui.hear(window, "{}")!
  assert(first:find('"settings":[{"least":10,"most":30,"name":"size","value":"14"}]', 1, true) ~= nil, first)
  assert(heard(window, '{"setting": "size", "value": "16"}').root.text == "16")
  assert(heard(window, '{"setting": "other", "value": "18"}').root.text == "16")
end

local function test_two_surfaces_have_two_names()
  local function none(_: Ui.Pen, _: number) end
  local window = drawing(function(): Ui.Node
    return Ui.row({ Ui.surface("A", 1, none), Ui.surface("A", 1, none) })
  end)
  Test.raises(function() local _, _ = Ui.hear(window, "{}") end, "two surfaces")
end

local function test_a_line_that_is_none_is_refused()
  local window = drawing(function(): Ui.Node return Ui.text("") end)
  for _, line in ipairs({ "", "[]", "{", '{"view": "1"}', '{"files": [1]}' }) do
    local view, why = Ui.hear(window, line)
    assert(view == nil and why.message ~= "", line)
  end
  assert(window.view == 0)
end

local function test_a_program_with_no_window_says_where_it_has_one()
  Test.raises(function()
    Ui.run({ title = "Test", draw = function(): Ui.Node return Ui.text("") end })
  end, "open NAME")
end
