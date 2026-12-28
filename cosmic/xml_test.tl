local Stream = require("cosmic.stream")
local Xml = require("cosmic.xml")
local Bench = require("cosmic.bench")

--- Events as text, to compare: one per `|`, each its kind, then its name
--- and its attributes (sorted, `name=value`) or its text, quoted.
local function show(events: {Xml.Event}): string
  local out: mut {string} = {}
  for _, e in ipairs(events) do
    local parts: mut {string} = { e.kind }
    local element = e.name
    if element ~= nil then parts[#parts + 1] = element end
    local attributes = e.attributes
    if attributes ~= nil then
      local names: mut {string} = {}
      for name in pairs(attributes) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        parts[#parts + 1] = name .. "=" .. assert(attributes[name])
      end
    end
    local text = e.text
    if text ~= nil then parts[#parts + 1] = string.format("%q", text) end
    out[#out + 1] = table.concat(parts, " ")
  end
  return table.concat(out, "|")
end

local function read(text: string, opts?: Xml.Options): string
  local events, why = Xml.events(text, opts)
  assert(events ~= nil, why)
  return show(events)
end

local function refused(text: string, opts?: Xml.Options): string
  local events, why = Xml.events(text, opts)
  assert(events == nil, "read as " .. show(events or {}))
  return tostring(why)
end

local function test_events_in_document_order()
  local got = read('<?xml version="1.0"?><a href="x" id="1">hi<!-- note --><b/><?go now?></a>')
  assert(got == 'start a href=x id=1|text "hi"|comment " note "|start b|end b|instruction go "now"|end a', got)
end

local function test_text_reads_references_and_cdata()
  local got = read("<a>&lt;&#x41;&#66;&amp;&apos;&quot;&gt;<![CDATA[<x>&lt;]]]]>\u{1F600}</a>")
  assert(got == [[start a|text "<AB&'\">]] .. "<x>&lt;]]\u{1F600}" .. '"|end a', got)
end

--- XML folds a CR LF pair and a lone CR to a line feed in all it reads, and reads a tab or a line end in an attribute
--- as a space. A reference to one of them stands for the character itself.
local function test_line_ends_and_attribute_values_are_normalized()
  local got = read("<a k='1\r\n2\t3\r4&#10;'>x\r\ny\rz&#13;<!--\r\n--><?p q\rr?><![CDATA[\r]]></a>")
  local want = "start a k=1 2 3 4\n|" .. ("text %q|comment %q|instruction p %q|text %q|end a"):format("x\ny\nz\r", "\n", "q\nr",
    "\n")
  assert(got == want, got)
end

--- However the chunks split it, a document reads as the same events, and a
--- run of character data stays one event.
local function test_chunks_split_anywhere()
  local text = '<r k="v">one &amp; two<c>three</c>\n four</r>'
  local whole = read(text)
  for size = 1, #text do
    local p <close> = assert(Xml.parser())
    local all: mut {Xml.Event} = {}
    for at = 1, #text, size do
      for _, e in ipairs((assert(p:feed(text:sub(at, at + size - 1))))) do
        all[#all + 1] = e
      end
    end
    for _, e in ipairs((assert(p:finish()))) do
      all[#all + 1] = e
    end
    assert(show(all) == whole, "split by " .. tostring(size) .. ": " .. show(all))
  end
end

local function test_namespaces_answer_clark_notation()
  local text = '<x:a xmlns:x="urn:x" x:k="1" plain="2"><b xmlns="urn:d"/></x:a>'
  local got = read(text, { namespaces = true })
  assert(got == 'start {urn:x}a plain=2 {urn:x}k=1|start {urn:d}b|end {urn:d}b|end {urn:x}a', got)
  assert(read(text) == 'start x:a plain=2 x:k=1 xmlns:x=urn:x|start b xmlns=urn:d|end b|end x:a')
  local why = refused("<y:a/>", { namespaces = true })
  assert(why == "xml: unbound prefix at line 1, column 1", why)
end

local function test_refusals_name_where()
  local why = refused("<a>\n  <b></a>")
  assert(why == "xml: mismatched tag at line 2, column 8", why)
  why = refused("<a>")
  assert(why:match("^xml: .* at line 1, column 4$") ~= nil, why)
  why = refused('<a x="1" x="2"/>')
  assert(why == "xml: duplicate attribute at line 1, column 10", why)
end

--- A document type that names a declaration elsewhere, as every property list does, is passed over: nothing is read
--- from there. One that declares anything inside the document is refused where it does, before an entity can be made.
local function test_a_document_type_is_passed_over_or_refused()
  for _, doctype in ipairs({ "<!DOCTYPE a>", "<!DOCTYPE a >", "<!DOCTYPE a SYSTEM 'file:///etc/passwd'>",
      '<!DOCTYPE a PUBLIC "-//A//DTD A 1.0//EN" "http://example.com/>a.dtd" >' }) do
    assert(read('<?xml version="1.0"?>\n' .. doctype .. "\n<a>x</a>") == 'start a|text "x"|end a', doctype)
  end
  local declared = "xml: a document type declared inside the document, which is not read at line 1, column "
  for _, case in ipairs({
      { text = '<!DOCTYPE a [<!ENTITY e "x">]><a>&e;</a>', column = 13 },
      { text = '<!DOCTYPE a[]><a/>', column = 12 },
      { text = '<!DOCTYPE a SYSTEM "a.dtd" [<!ATTLIST a k CDATA "v">]><a/>', column = 28 },
  }) do
    local why = refused(case.text)
    assert(why == declared .. tostring(case.column), why)
  end
  for _, bad in ipairs({ "<!DOCTYPE><a/>", "<!DOCTYPE a b><a/>", '<!DOCTYPE a SYSTEM><a/>', '<!DOCTYPE a PUBLIC "p"><a/>',
      '<!DOCTYPE a SYSTEM "x"y><a/>', '<!DOCTYPE a PUBLIC "{" "x"><a/>', "<!DOCTYPE a><!DOCTYPE a><a/>", "<a/><!DOCTYPE a>",
      "<!doctype a><a/>" }) do
    local why = refused(bad)
    assert(why:match("^xml: not well%-formed %(invalid token%) at line 1, column %d+$") ~= nil, bad .. ": " .. why)
  end
end

--- Only XML's own five entities are known. Another is refused, also where a declaration elsewhere could have named it.
local function test_an_undefined_entity_is_refused()
  assert(refused("<a>&nbsp;</a>") == "xml: undefined entity at line 1, column 4")
  assert(refused("<a k='&nbsp;'/>") == "xml: undefined entity at line 1, column 7")
  assert(refused('<!DOCTYPE a SYSTEM "a.dtd"><a>&nbsp;</a>') == "xml: undefined entity at line 1, column 31")
  for _, text in ipairs({ "<a>&#0;</a>", "<a>&#x1F;</a>", "<a>&#xD800;</a>", "<a>&#xFFFE;</a>", "<a>&#x110000;</a>",
      "<a>&#99999999999999999999999;</a>" }) do
    local why = refused(text)
    assert(why == "xml: reference to a character XML cannot carry at line 1, column 4", why)
  end
  for _, text in ipairs({ "<a>&;</a>", "<a>& b</a>", "<a>&#;</a>", "<a>&#x;</a>", "<a>&#xg;</a>", "<a>&#X41;</a>", "<a>&lt</a>" }) do
    local why = refused(text)
    assert(why:match("not well%-formed") ~= nil, text .. ": " .. why)
  end
end

--- What each part of a document may not hold.
local function test_what_is_not_well_formed_is_refused()
  for _, text in ipairs({ "<a>]]></a>", "<a><!-- -- --></a>", "<a><!----->", "<a><!- x --></a>", "<a><?XmL x?></a>", "<a><?p?q?>", "<a>\1</a>", "<a>\u{FFFE}</a>", "<a>\xff</a>", "<a>\xc0\x80</a>", "<a>\xed\xa0\x80</a>",
      "<a k='<'/>", "<a k=v/>", "<a k/>", "<a k='1'j='2'/>", "<a / >", "< a/>", "<1/>", "<a></ a>", "x<a/>", "<![CDATA[x]]><a/>",
      "<a><![CDATA [x]]></a>", "&lt;<a/>", "</a>" }) do
    local why = refused(text)
    assert(why:match("not well%-formed") ~= nil, string.format("%q: %s", text, why))
  end
  for _, text in ipairs({ "<a/>x", "<a/><b/>", "<a/><![CDATA[x]]>", "<a/></a>" }) do
    local why = refused(text)
    assert(why:match("junk after document element") ~= nil, text .. ": " .. why)
  end
  for _, text in ipairs({ "", " \n", "<a>", "<a>x", "<!-- x -->" }) do
    local why = refused(text)
    assert(why:match("no element found") ~= nil, text .. ": " .. why)
  end
  for _, text in ipairs({ "<", "<a", "<a k='", "<a/><!-- ", "<a>&am", "<a/><?p", "<!DOCTYPE a" }) do
    local why = refused(text)
    assert(why:match("unclosed token") ~= nil, text .. ": " .. why)
  end
  for _, text in ipairs({ "<a><![CDATA[", "<a><![CDATA[x]]", "<a><![CDATA[x\r" }) do
    local why = refused(text)
    assert(why:match("unclosed CDATA section") ~= nil, text .. ": " .. why)
  end
  assert(read("<a><![CDATA[]]><![CDATA[]]]><![CDATA[]] >x]]]]></a>") == 'start a|text "]]] >x]]"|end a')
  assert(read("\n<!-- a --><?p?><a/>\n<!-- b -->\n") ==
      'comment " a "|instruction p ""|start a|end a|comment " b "')
end

local function test_the_xml_declaration_is_held_to_its_form()
  for _, inside in ipairs({ 'version="1.0"', "version = '1.1' ", 'version="1.0" encoding="utf-8"',
      'version="1.0" standalone="yes"', 'version="1.0" encoding="UTF-8" standalone="no" ' }) do
    assert(read("<?xml " .. inside .. "?><a/>") == "start a|end a", inside)
  end
  for _, inside in ipairs({ "", 'encoding="UTF-8"', 'version="2.0"', 'version="1."', 'version="1.0" standalone="maybe"',
      'version="1.0" standalone="yes" encoding="UTF-8"', 'version="1.0" version="1.0"', 'version="1.0" a="b"',
      'version="1&#46;0"', 'version="1.0" encoding="utf&#45;8"' }) do
    local why = refused("<?xml " .. inside .. "?><a/>")
    assert(why:match("^xml: XML declaration not well%-formed at line 1") ~= nil, inside .. ": " .. why)
  end
  assert(refused('\n<?xml version="1.0"?><a/>') == "xml: XML declaration not at the start of the document at line 2, column 1")
  assert(refused("<a><?xml x?></a>") == "xml: XML declaration not at the start of the document at line 1, column 4")
end

--- The encoding is the declaration's, or UTF-16 where the first bytes say so. One neither can be, or that is not one of
--- the four, is refused.
local function test_encodings()
  local function declared(encoding: string): string
    return '<?xml version="1.0" encoding="' .. encoding .. '"?>'
  end
  assert(read(declared("ISO-8859-1") .. "<a k='\xe9'>\xff</a>") == 'start a k=\u{E9}|text "\u{FF}"|end a')
  assert(read(declared("US-ASCII") .. "<a>x</a>") == 'start a|text "x"|end a')
  assert(read("\xef\xbb\xbf" .. declared("UTF-8") .. "<a>\u{E9}</a>") == 'start a|text "\u{E9}"|end a')
  local why = refused(declared("US-ASCII") .. "<a>\xe9</a>")
  assert(why == "xml: not well-formed (invalid token) at line 1, column 45", why)
  why = refused("\xef\xbb\xbf" .. declared("ISO-8859-1") .. "<a/>")
  assert(why == "xml: encoding specified in XML declaration is incorrect at line 1, column 31", why)
  why = refused(declared("windows-1252") .. "<a/>")
  assert(why == "xml: unknown encoding at line 1, column 31", why)
  why = refused(declared("UTF-16") .. "<a/>")
  assert(why == "xml: encoding specified in XML declaration is incorrect at line 1, column 31", why)
  local function wide(s: string, big: boolean): string
    return (s:gsub(".", function(c: string): string
      return if big then "\0" .. c else c .. "\0" end
    end))
  end
  for _, big in ipairs({ true, false }) do
    local text = wide(declared("UTF-16") .. "<a>x</a>", big)
    local mark = if big then "\xfe\xff" else "\xff\xfe" end
    assert(read(mark .. text) == 'start a|text "x"|end a')
    assert(read(text) == 'start a|text "x"|end a')
    assert(refused(mark .. text .. "\n"):match("partial character") ~= nil)
  end
end

--- What the names of namespaces allow, beside a prefix that must be bound.
local function test_namespaces_refuse_what_they_do_not_allow()
  local function why(text: string): string
    -- The same is refused where the names are read without their namespace.
    local local_names = refused(text, { local_names = true })
    local clark = refused(text, { namespaces = true })
    assert(clark == local_names, clark .. "\n" .. local_names)
    return clark
  end
  assert(why("<a xmlns:x='u' xmlns:y='u' x:k='' y:k=''/>") == "xml: duplicate attribute at line 1, column 35")
  assert(why("<a xmlns='u' xmlns='v'/>") == "xml: duplicate attribute at line 1, column 14")
  assert(why("<a xmlns:x=''/>") == "xml: a prefix bound to no namespace at line 1, column 4")
  assert(why("<a xmlns='}'/>") == "xml: a namespace name holds `}` at line 1, column 4")
  assert(why("<a xmlns:x='u'><b xmlns:x='v'/><x:c/></a><y:a/>"):match("junk") ~= nil)
  for _, text in ipairs({ "<a xmlns:xmlns='u'/>", "<a xmlns:xml='u'/>", "<a xmlns:x='http://www.w3.org/XML/1998/namespace'/>",
      "<a xmlns='http://www.w3.org/2000/xmlns/'/>" }) do
    assert(why(text) == "xml: a prefix or namespace that is reserved at line 1, column 4", text)
  end
  for _, text in ipairs({ "<:a/>", "<a:/>", "<x:y:z xmlns:x='u'/>", "<a xmlns:='u'/>", "<a><?x:p?></a>", "<!DOCTYPE a:b:c><a/>", "<!DOCTYPE :a><a/>" }) do
    assert(why(text):match("not well%-formed") ~= nil, text)
  end
  assert(read("<!DOCTYPE x:a><a/>", { namespaces = true }) == "start a|end a")
  -- A binding ends with its element, and an empty default namespace is none.
  local got = read("<a xmlns='u'><b xmlns='v' xml:lang='en'/><c xmlns=''><d/></c><e/></a>", { namespaces = true })
  local lang = "{http://www.w3.org/XML/1998/namespace}lang=en"
  assert(got == "start {u}a|start {v}b " .. lang .. "|end {v}b|start c|start d|end d|end c|start {u}e|end {u}e|end {u}a", got)
end

--- Texts whose events would grow with the square of their size: a long namespace name is in the name of every element
--- or attribute under it. Refused the same whether the text comes whole or in chunks.
local function test_what_a_small_text_repeats_is_bounded()
  local long = ("v"):rep(20000)
  local spaced = '<r xmlns="' .. long .. '">' .. ("<b/>"):rep(5000) .. "</r>"
  for i, text in ipairs({ spaced, '<r xmlns:p="' .. long .. '">' .. ('<b p:a=""/>'):rep(5000) .. "</r>" }) do
    local p <close> = assert(Xml.parser({ namespaces = true }))
    local fed = ""
    for at = 1, #text, 1000 do
      local events, why = p:feed(text:sub(at, at + 999))
      if events == nil then
        fed = why
        break
      end
    end
    for _, why in ipairs({ refused(text, { namespaces = true }), fed }) do
      assert(why:find("repeat comes to too much for the text read", 1, true) ~= nil, tostring(i) .. ": " .. why)
    end
  end
  -- Where no name holds it, the long name is read once.
  assert(#assert(Xml.events(spaced)) == 10002)
  assert(#assert(Xml.events(spaced, { local_names = true })) == 10002)
end

--- The limit is on what repeats, not on size: neither one tag that holds more than its 8 MiB, nor names of an
--- ordinary length that come to more over the whole text.
local function test_large_texts_that_repeat_little_are_read()
  local tag = '<r a="' .. ("v"):rep(9 << 20) .. '"/>'
  assert(#assert(Xml.events(tag)) == 2)
  local feed = '<feed xmlns="http://www.w3.org/2005/Atom">' .. ("<id>1</id>"):rep(150000) .. "</feed>"
  local count = 0
  local p <close> = assert(Xml.parser({ namespaces = true }))
  for at = 1, #feed, 1 << 16 do
    count = count + #assert(p:feed(feed:sub(at, at + (1 << 16) - 1)))
  end
  assert(count + #assert(p:finish()) == 450002)
  assert(#assert(Xml.events("<r>" .. ("a<b/>"):rep(50000) .. "</r>")) == 150002)
end

--- UTF-16 is read into UTF-8: a surrogate pair comes out as one character,
--- also where a chunk ends inside it, and a high surrogate with no low one
--- after it is refused, not passed on.
local function test_utf16_surrogates_are_read_whole_or_refused()
  local function le(s: string): string
    return (s:gsub(".", function(c: string): string return c .. "\0" end))
  end
  local bom = "\xff\xfe"
  local body = string.rep("b", 1023)
  local text = bom .. le("<a>" .. body) .. "\x3d\xd8\x00\xde" .. le("</a>")
  local want = 'start a|text "' .. body .. '\u{1F600}"|end a'
  assert(read(text) == want)
  for size = 1, 5 do
    local p <close> = assert(Xml.parser())
    local all: mut {Xml.Event} = {}
    for at = 1, #text, size do
      for _, e in ipairs((assert(p:feed(text:sub(at, at + size - 1))))) do
        all[#all + 1] = e
      end
    end
    for _, e in ipairs((assert(p:finish()))) do
      all[#all + 1] = e
    end
    assert(show(all) == want, tostring(size) .. ": " .. show(all))
  end
  local why = refused(bom .. le("<a>x") .. "\x3d\xd8" .. le("</a>"))
  assert(why:match("invalid token") ~= nil, why)
end

--- Names follow the XML 1.0 fifth edition: a character past U+FFFF may
--- start one, and U+00AA, U+00B5 and U+00BA may not stand in one.
local function test_names_follow_the_fifth_edition()
  local got = read("<\u{10000}a/>")
  assert(got == "start \u{10000}a|end \u{10000}a", got)
  for _, name in ipairs({ "\u{AA}", "a\u{B5}", "a\u{BA}" }) do
    local why = refused("<" .. name .. "/>")
    assert(why:match("invalid token") ~= nil, why)
  end
end

local function test_a_finished_parser_raises()
  local p = assert(Xml.parser())
  assert(p:feed("<a/>"))
  assert(p:finish())
  local ok, why = pcall(p.feed, p, "<b/>")
  assert(not ok and tostring(why):match("the parser is finished") ~= nil, tostring(why))
  local failed = assert(Xml.parser())
  assert(failed:feed("<a></b>") == nil)
  local finished, after_failure = pcall(failed.finish, failed)
  assert(not finished and tostring(after_failure):match("the parser is finished") ~= nil, tostring(after_failure))
  local closed = assert(Xml.parser())
  do
    local _ <close> = closed
  end
  local fed, after_close = pcall(closed.feed, closed, "<a/>")
  assert(not fed and tostring(after_close):match("the parser is finished") ~= nil, tostring(after_close))
end

--- A name and a value far longer than a parser first has room for are read
--- whole.
local function test_long_names_and_values_read_whole()
  local name = "n" .. string.rep("x", 70000)
  local value = string.rep("v", 100000)
  local events = assert(Xml.events("<" .. name .. ' k="' .. value .. '"/>'))
  local start = assert(events[1])
  assert(start.name == name and assert(start.attributes)["k"] == value)
end

--- A finalizer runs only at a call Lua code makes, never at a C function's own
--- `lua_pcall` (patch/lua/31-finalizers-at-c-calls-run-call.txt), so none runs while a call
--- appends an event, however much the call allocates: the ones it leaves
--- pending run after it, with the parser free. Teal declares a finalizer as
--- a class's `__gc`, but this one is Lua's, from a chunk, to reach the
--- parser's own `__close`: it keeps one armed, and each time it runs it feeds
--- the parser and, the first time, closes it.
local function test_no_finalizer_runs_inside_a_parser_call()
  local p = assert(Xml.parser())
  local chunk = assert(load([[
    local p, seen = ...
    local closed = false
    local function arm()
      setmetatable({}, { __gc = function()
        if #seen >= 3 then return end
        local ok, why = pcall(p.feed, p, "<x/>")
        seen[#seen + 1] = ok and "fed" or tostring(why)
        if not closed then
          closed = true
          getmetatable(p).__close(p)
        end
        arm()
      end })
    end
    arm()
  ]], "finalizer", "t"))
  local seen: mut {string} = {}
  -- The input is built before the finalizer is armed: building it after
  -- could run a collection, and the finalizer, before the call.
  local input = "<r>" .. string.rep("<i>t</i>", 20000)
  chunk(p, seen)
  local events = assert(p:feed(input))
  assert(#seen == 0, "a finalizer ran during the call")
  assert(#events > 0)
  collectgarbage()
  collectgarbage()
  -- The first ran with the parser free, fed it and closed it; a later one finds it finished.
  local first = assert(seen[1], "no finalizer ran after the call")
  assert(first == "fed", first)
  for i = 2, #seen do
    local why = assert(seen[i])
    assert(why:match("the parser is finished") ~= nil, why)
  end
  local fed, why = pcall(p.feed, p, "</r>")
  assert(not fed and tostring(why):match("the parser is finished") ~= nil, tostring(why))
end

--- A column counts characters, not bytes: `é` is two bytes, one column.
local function test_a_column_counts_characters()
  local why = refused("<a>\u{E9}\u{E9}</b>")
  assert(why == "xml: mismatched tag at line 1, column 8", why)
end

--- A run of text past `max_text` is refused where it passes it, however
--- the chunks split it; one at the limit reads.
local function test_a_run_of_text_past_max_text_is_refused()
  local why = refused("<a>" .. string.rep("x", 11) .. "</a>", { max_text = 10 })
  assert(why == "xml: a run of text is longer than 10 bytes at line 1, column 4", why)
  assert(read("<a>" .. string.rep("x", 10) .. "</a>", { max_text = 10 }) == 'start a|text "xxxxxxxxxx"|end a')
  -- It is measured as the document writes it, over references and sections.
  assert(read("<a>x&amp;<![CDATA[yyyy]]><!-- x -->&#33;xxxx</a>", { max_text = 10 }) ==
      'start a|text "x&yyyy"|comment " x "|text "!xxxx"|end a')
  why = refused("<a>x&amp;<![CDATA[yyyyy]]></a>", { max_text = 10 })
  assert(why == "xml: a run of text is longer than 10 bytes at line 1, column 4", why)
  local ok, raised = pcall(function() local _, _ = Xml.parser({ max_text = 0 }) end)
  assert(not ok and tostring(raised):match("max_text must be at least 1") ~= nil, tostring(raised))
end

--- A section and a reference that never end are refused too, and not held as they grow.
local function test_an_open_section_or_reference_is_held_to_max_text()
  for _, open in ipairs({ "<![CDATA[", "&", "<b/>&#", "<![CDATA[]]>" }) do
    for _, eager in ipairs({ false, true }) do
      local p <close> = assert(Xml.parser({ max_text = 100, eager = eager }))
      assert(p:feed("<a>" .. open))
      local fed, why = 0, ""
      while why == "" and fed < 1000 do
        local events, refusal = p:feed("1111111")
        if events == nil then why = refusal end
        fed = fed + 7
      end
      assert(why:match("a run of text is longer than 100 bytes") ~= nil, open .. why)
      -- What an open token holds is read again when it has doubled.
      assert(fed <= 250, open .. tostring(fed))
    end
  end
end

--- A reference outside the root element is refused where it begins, and not when it ends.
local function test_an_open_reference_outside_the_root_is_refused()
  for text, want in pairs({ ["&"] = "not well-formed (invalid token) at line 1, column 1",
      ["<a/>&"] = "junk after document element at line 1, column 5" }) do
    local p <close> = assert(Xml.parser())
    local events, why = p:feed(text)
    assert(events == nil and why:match("^xml: ") ~= nil, text)
    assert(refused(text) == "xml: " .. want, refused(text))
  end
end

--- Fed a byte at a time past a long attribute, an eager parser's `feed`
--- returns each element in the chunk that completes it; a deferring
--- parser may hold it back.
local function test_an_eager_parser_answers_each_chunk_what_it_completes()
  local text = '<r><i k="' .. string.rep("v", 10000) .. '"/><b/>'
  local p <close> = assert(Xml.parser({ eager = true }))
  local seen: mut {string} = {}
  for at = 1, #text do
    local events = assert(p:feed(text:sub(at, at)))
    for _, e in ipairs(events) do
      local line = tostring(at) .. " " .. e.kind .. " " .. (e.name or "")
      seen[#seen + 1] = line
    end
  end
  local closes = #text - #"<b/>"
  local want = { "3 start r", tostring(closes) .. " start i", tostring(closes) .. " end i",
    tostring(#text) .. " start b", tostring(#text) .. " end b" }
  assert(table.concat(seen, "|") == table.concat(want, "|"), table.concat(seen, "|"))
end

--- What the writer writes, a parser reads back to the same events.
local function test_write_reads_back_to_the_same_events()
  local text = '<?go now?><r b="2" a="tab&#9;here&amp;&quot;">x &lt; y\r\n<e/><!-- c --><![CDATA[]]]]><![CDATA[>]]></r>'
  local events = assert(Xml.events(text))
  local written = assert(Xml.write(events))
  assert(written == '<?go now?><r a="tab&#9;here&amp;&quot;" b="2">x &lt; y\n<e/><!-- c -->]]&gt;</r>', written)
  assert(show((assert(Xml.events(written)))) == show(events))
end

local function test_write_refuses_what_is_no_document()
  local function why(events: {Xml.Event}): string
    local written, trouble = Xml.write(events)
    assert(written == nil, written)
    return tostring(trouble)
  end
  assert(why({ { kind = "start", name = "a" } }) == "xml: <a> is not closed")
  assert(why({}) == "xml: no root element")
  assert(why({ { kind = "start", name = "a" }, { kind = "end", name = "b" } }) == "xml: event 2: </b> closes <a>")
  assert(why({ { kind = "text", text = "x" } }) == "xml: event 1: text outside the root element")
  assert(why({ { kind = "start", name = "a" }, { kind = "end", name = "a" }, { kind = "start", name = "b" } }) ==
      "xml: event 3: a second root element")
  assert(why({ { kind = "comment", text = "a--b" } }) == "xml: event 1: a comment cannot hold this text")
  assert(why({ { kind = "instruction", name = "XmL", text = "" } }):match("not an instruction's target") ~= nil)
  assert(why({ { kind = "start", name = "a" }, { kind = "text", text = "\1" } }) ==
      "xml: event 2: text contains characters XML does not allow")
  assert(why({ { kind = "start", name = "a", attributes = { k = "\xff" } } }) ==
      "xml: event 1: the value of k contains characters XML does not allow")
end

--- Every ASCII byte, at each place around the 32 bytes the core reads at a
--- step, is written as a reference where XML needs one, kept where it does
--- not, and refused where XML cannot carry it, as U+FFFE and U+FFFF are.
local function test_write_escapes_and_refuses_wherever_a_character_stands()
  local function written(value: string): string?
    local out, why = Xml.write({ { kind = "start", name = "a", attributes = { k = value } },
      { kind = "text", text = value }, { kind = "end", name = "a" } })
    assert(out ~= nil or tostring(why) == "xml: event 1: the value of k contains characters XML does not allow", tostring(why))
    return out
  end
  local in_text: {string: string} = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ["\r"] = "&#13;" }
  local in_value: {string: string} = { ['"'] = "&quot;", ["\t"] = "&#9;", ["\n"] = "&#10;" }
  local cases: mut {string} = { "\u{FFFD}", "\u{FFFE}", "\u{FFFF}", "\u{FEFF}", "\u{1FFFF}", "\xEF\xBF", "\xED\xA0\x80", "\xFF" }
  for b = 0, 127 do
    cases[#cases + 1] = string.char(b)
  end
  for _, c in ipairs(cases) do
    local carried = c == "\u{FFFD}" or c == "\u{FEFF}" or c == "\u{1FFFF}" or
      (#c == 1 and (c:find("[\t\n\r]") ~= nil or (c >= " " and c < "\x80")))
    for _, before in ipairs({ 0, 1, 29, 30, 31, 32, 33, 64 }) do
      for _, after in ipairs({ 0, 1, 31, 40 }) do
        local head, tail = ("h"):rep(before), ("t"):rep(after)
        local out = written(head .. c .. tail)
        local expected: string? = nil
        if carried then
          local text = in_text[c] or c
          expected = '<a k="' .. head .. (in_value[c] or text) .. tail .. '">' .. head .. text .. tail .. "</a>"
        end
        assert(out == expected, ("%q after %d"):format(c, before))
      end
    end
  end
  -- A second character past one that only begins as U+FFFE does.
  assert(written("\u{FFFD}\u{FFFD}\u{FFFE}") == nil)
end

--- Local names drop the namespace from element and attribute names, and
--- still refuse an undeclared prefix.
local function test_local_names_drop_the_namespace()
  local text = '<x:a xmlns:x="urn:x" xmlns:r="urn:r" r:id="7"><b xmlns="urn:d"/></x:a>'
  assert(read(text, { local_names = true }) == "start a id=7|start b|end b|end a")
  local why = refused("<y:a/>", { local_names = true })
  assert(why == "xml: unbound prefix at line 1, column 1", why)
end

--- A tree keeps text and children in document order; `text` joins all
--- of it, `children` and `child` pick elements by name.
local function test_a_tree_keeps_content_in_order()
  local root = assert(Xml.tree('<r k="v">a<b>x<i>y</i></b>c<b/><!-- no --></r>'))
  assert(root.name == "r" and root.attributes["k"] == "v")
  assert(#root.content == 4, tostring(#root.content))
  assert(root.content[1] == "a" and root.content[3] == "c")
  assert(Xml.text(root) == "axyc", Xml.text(root))
  assert(#Xml.children(root, "b") == 2 and #Xml.children(root) == 2)
  local b = assert(Xml.child(root, "b"))
  assert(Xml.text(b) == "xy")
  assert(Xml.child(root, "missing") == nil)
  local _, why = Xml.tree("<r>")
  assert(tostring(why):match("^xml: ") ~= nil, why)
end

--- `text` walks a tree as deep as a parse builds without running out of
--- the Lua stack.
local function test_text_reads_a_deeply_nested_tree()
  local levels = 200000
  local root = assert(Xml.tree(string.rep("<a>", levels) .. "deep" .. string.rep("</a>", levels)))
  assert(Xml.text(root) == "deep")
end

--- Subtrees at a path come whole, one as each closes, however the
--- chunks split the document; `*` stands for any name, and an element
--- at the path inside another is part of it, not returned apart.
local function test_subtrees_come_whole_at_their_path()
  local text = '<doc><rows><row n="1"><c>a</c></row><row n="2"><c>b</c><c>c</c></row></rows><other><row/></other></doc>'
  for size = 1, #text do
    local p <close> = assert(Xml.parser())
    local rows = Xml.subtrees("doc/rows/row")
    local got: mut {string} = {}
    local function take(events: {Xml.Event})
      for _, row in ipairs(rows:take(events)) do
        local line = assert(row.attributes["n"]) .. ":" .. Xml.text(row)
        got[#got + 1] = line
      end
    end
    for at = 1, #text, size do
      take((assert(p:feed(text:sub(at, at + size - 1)))))
    end
    take((assert(p:finish())))
    assert(table.concat(got, " ") == "1:a 2:bc", table.concat(got, " "))
  end
  local any = Xml.subtrees("doc/*/row"):take((assert(Xml.events(text))))
  assert(#any == 3, tostring(#any))
end

--- Two attributes that share a local name: the later in the document
--- stands.
local function test_local_names_keep_the_later_of_two_attributes()
  local got = read('<a xmlns:x="urn:x" xmlns:y="urn:y" x:id="1" y:id="2"/>', { local_names = true })
  assert(got == "start a id=2|end a", got)
end

--- Names in Clark's notation are written under prefixes the writer binds,
--- each declared on the first element that needs it and used inside it;
--- XML's own namespace is `xml`. A parser asked for namespaces reads the
--- document back to the same events.
local function test_write_binds_prefixes_for_namespaced_names()
  local events = assert(Xml.events('<a xmlns="urn:d" xmlns:x="urn:x" x:k="1" xml:lang="en"><b/><x:c/></a>',
    { namespaces = true }))
  local written = assert(Xml.write(events))
  assert(written == '<ns1:a ns2:k="1" xml:lang="en" xmlns:ns1="urn:d" xmlns:ns2="urn:x"><ns1:b/><ns2:c/></ns1:a>',
    written)
  assert(show((assert(Xml.events(written, { namespaces = true })))) == show(events))
end

--- A prefix the events declare for themselves is never chosen, and a name
--- in no namespace, in `xmlns`'s own, or with a prefixed local part is
--- refused.
local function test_write_keeps_clear_of_declared_prefixes()
  local written = assert(Xml.write({
    { kind = "start", name = "{urn:a}r", attributes = { ["xmlns:ns1"] = "urn:other" } },
    { kind = "end", name = "{urn:a}r" },
  }))
  assert(written == '<ns2:r xmlns:ns1="urn:other" xmlns:ns2="urn:a"/>', written)
  local function why(name: string): string
    local none, trouble = Xml.write({ { kind = "start", name = name }, { kind = "end", name = name } })
    assert(none == nil, none)
    return tostring(trouble)
  end
  assert(why("{}a") == 'xml: event 1: not a valid namespace URI: ""', why("{}a"))
  assert(why("{http://www.w3.org/2000/xmlns/}a"):match("not a valid namespace URI") ~= nil)
  assert(why("{urn:a}p:b") == 'xml: event 1: not an XML name: "{urn:a}p:b"', why("{urn:a}p:b"))
end

--- A prefix bound on an element is in scope only inside it: a sibling binds
--- its own. An attribute in its element's namespace takes the same prefix,
--- declared once, and a prefix a plain name uses is never bound.
local function test_write_scopes_each_binding_to_its_element()
  local written = assert(Xml.write({
    { kind = "start", name = "r" },
    { kind = "start", name = "{urn:a}x", attributes = { ["{urn:a}k"] = "1" } },
    { kind = "end", name = "{urn:a}x" },
    { kind = "start", name = "{urn:a}y" },
    { kind = "end", name = "{urn:a}y" },
    { kind = "start", name = "ns1:z", attributes = { ["xmlns:ns1"] = "urn:z" } },
    { kind = "end", name = "ns1:z" },
    { kind = "end", name = "r" },
  }))
  assert(written == '<r><ns2:x ns2:k="1" xmlns:ns2="urn:a"/><ns3:y xmlns:ns3="urn:a"/><ns1:z xmlns:ns1="urn:z"/></r>',
    written)
  local plain = assert(Xml.write({
    { kind = "start", name = "ns1:r" },
    { kind = "start", name = "{urn:a}x" },
    { kind = "end", name = "{urn:a}x" },
    { kind = "end", name = "ns1:r" },
  }))
  assert(plain == '<ns1:r><ns2:x xmlns:ns2="urn:a"/></ns1:r>', plain)
end

--- Written a batch at a time, split anywhere, a document comes out as
--- `write` writes it whole: a start tag left at a batch's end waits for
--- the next to say whether it closes at once.
local function test_a_writer_writes_batches_as_write_writes_the_whole()
  local events = assert(Xml.events('<r xmlns:x="urn:x"><a k="1"/><x:b>t</x:b><!-- c --><e/></r>',
    { namespaces = true }))
  local whole = assert(Xml.write(events))
  for cut = 0, #events do
    local out = Stream.collect()
    local w = Xml.writer(out)
    local first: mut {Xml.Event} = {}
    local rest: mut {Xml.Event} = {}
    for i, e in ipairs(events) do
      if i <= cut then first[#first + 1] = e else rest[#rest + 1] = e end
    end
    assert(w:write(first))
    assert(w:write(rest))
    assert(w:close())
    assert(out:result() == whole, "cut at " .. tostring(cut) .. ": " .. out:result())
  end
end

--- A writer refused once stays refused; one closed on an unfinished
--- document aborts its target; and a later batch may not name a prefix
--- the writer bound already.
local function test_a_writer_refuses_and_stays_refused()
  local w = Xml.writer(Stream.collect())
  local ok, why = w:write({ { kind = "text", text = "x" } })
  assert(not ok and tostring(why) == "xml: event 1: text outside the root element", tostring(why))
  local again, still = w:write({ { kind = "start", name = "r" } })
  assert(not again and still == why, still)
  local unfinished = Stream.collect()
  local open = Xml.writer(unfinished)
  assert(open:write({ { kind = "start", name = "r" }, { kind = "text", text = "t" } }))
  assert(unfinished:result() == "<r>t", unfinished:result())
  local closed, unclosed = open:close()
  assert(not closed and tostring(unclosed) == "xml: <r> is not closed", tostring(unclosed))
  assert(unfinished:result() == "", "the target was not aborted: " .. unfinished:result())
  local named = Xml.writer(Stream.collect())
  assert(named:write({ { kind = "start", name = "r" }, { kind = "start", name = "{urn:a}x" } }))
  local bound, clash = named:write({ { kind = "start", name = "ns1:y" } })
  assert(not bound and tostring(clash) == "xml: event 3: the prefix ns1 is bound by the writer already", tostring(clash))
  -- Once the binding's element is closed, a later batch may name the prefix, as a
  -- whole document's events may.
  local later_out = Stream.collect()
  local later = Xml.writer(later_out)
  assert(later:write({ { kind = "start", name = "r" }, { kind = "start", name = "{urn:a}x" },
    { kind = "end", name = "{urn:a}x" } }))
  assert(later:write({ { kind = "start", name = "ns1:y", attributes = { ["xmlns:ns1"] = "urn:y" } },
    { kind = "end", name = "ns1:y" }, { kind = "end", name = "r" } }))
  assert(later:close())
  assert(later_out:result() == '<r><ns1:x xmlns:ns1="urn:a"/><ns1:y xmlns:ns1="urn:y"/></r>', later_out:result())
end

--- A writer closed once stays closed and keeps what it wrote: a second
--- `close` returns true, and `abort` after it leaves the document as it is.
local function test_a_closed_writer_keeps_its_document()
  local out = Stream.collect()
  local w = Xml.writer(out)
  assert(w:write({}))
  assert(w:write({ { kind = "start", name = "r" }, { kind = "end", name = "r" } }))
  assert(w:close())
  assert(w:close())
  assert(w:abort())
  assert(out:result() == "<r/>", out:result())
end

--- Benches. 1000 records, parsed to a tree, to events, and written back.
local function sample_items(): string
  local rows: mut {string} = {}
  for i = 1, 1000 do
    rows[i] = ('<item id="%d" kind="a"><name>user%d</name><note>fish &amp; chips</note></item>'):format(i, i)
  end
  return '<?xml version="1.0"?><items>' .. table.concat(rows, "") .. "</items>"
end

local function bench_tree_1000_items(b: Bench.B)
  local text = sample_items()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Xml.tree(text)!
  end
end

local function bench_events_1000_items(b: Bench.B)
  local text = sample_items()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Xml.events(text)!
  end
end

local function bench_write_1000_items(b: Bench.B)
  local text = sample_items()
  local events = Xml.events(text)!
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Xml.write(events)!
  end
end
