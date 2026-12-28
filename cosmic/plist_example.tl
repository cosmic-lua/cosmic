--- Worked examples for [`cosmic.plist`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See the `examples` table in doc/design.md.

local Codec = require("cosmic.codec")
local Plist = require("cosmic.plist")

local record Example end

--- Decodes an application's XML `Info.plist` and finds a key's value with [`Plist.get`]. The value's `kind` says
--- which field holds it.
function Example.decode()
  local text = [[<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>Notes</string>
	<key>LSMinimumSystemVersion</key>
	<real>14.5</real>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
]]
  local info = assert(Plist.decode(text))
  local name = assert(Plist.get(info, "CFBundleName"))
  print(name.kind, name.text)
  assert(name.kind == "string" and name.text == "Notes")
  assert(assert(Plist.get(info, "NSHighResolutionCapable")).boolean == true)
  assert(Plist.get(info, "CFBundleVersion") == nil)
end

--- The same call reads the binary form. This example decodes an array of an integer and a string, as
--- `plutil -convert binary1` or Python's `plistlib` writes it. The bytes hold two objects, the offset of each, and a
--- trailer.
function Example.decode_binary()
  local bytes = assert(Codec.unhex("62706c6973743030a201021007526869080b0d" ..
      "0000000000000101000000000000000300000000000000000000000000000010"))
  local value = assert(Plist.decode(bytes))
  local items = assert(value.items)
  local number, text = assert(items[1]), assert(items[2])
  print(number.integer, text.text)
  assert(number.kind == "integer" and number.integer == 7 and text.text == "hi")
end

--- Invalid bytes return a failure and never raise. This example decodes a binary plist whose array refers to itself,
--- and XML with an invalid integer. The failure names the object or the keys leading to the element.
function Example.decode_refuses()
  local cycle = "bplist00" .. "\xA1\x00" .. "\x08" .. ("\0"):rep(6) .. "\x01\x01" ..
    string.pack(">I8I8I8", 1, 0, 10)
  local value, why = Plist.decode(cycle)
  assert(value == nil)
  print(why) -- plist: object 0 holds itself
  local none, xml_why = Plist.decode("<plist><dict><key>port</key><integer>http</integer></dict></plist>")
  assert(none == nil)
  print(xml_why) -- plist: not an integer from -2^63 to 2^64 - 1 (at port)
end

--- Build each value with the function for its kind, and a dict from entries in the order to keep. Encode writes the
--- binary form by default, or XML when requested. Decoding it returns the same value.
function Example.encode()
  local settings = Plist.dict({
    { key = "name", value = Plist.string("backup") },
    { key = "enabled", value = Plist.boolean(true) },
    { key = "hosts", value = Plist.array({ Plist.string("a.example"), Plist.string("b.example") }) },
    { key = "retries", value = Plist.integer(3) },
    { key = "timeout", value = Plist.real(2.5) },
  })
  local binary = assert(Plist.encode(settings))
  assert(binary:sub(1, 8) == "bplist00")
  local xml = assert(Plist.encode(settings, { form = "xml" }))
  print(xml)
  local back = assert(Plist.decode(xml))
  local entries = assert(back.entries)
  assert(#entries == 5 and assert(entries[1]).key == "name" and assert(entries[5]).value.real == 2.5)
  assert(assert(Plist.encode(back)) == binary)
end

--- With `sort_keys`, encode writes dict entries in key order regardless of their original order, so two programs
--- building the same dict produce the same bytes.
function Example.encode_sorted()
  local one = Plist.dict({ { key = "b", value = Plist.integer(2) }, { key = "a", value = Plist.integer(1) } })
  local other = Plist.dict({ { key = "a", value = Plist.integer(1) }, { key = "b", value = Plist.integer(2) } })
  assert(assert(Plist.encode(one)) ~= assert(Plist.encode(other)))
  assert(assert(Plist.encode(one, { sort_keys = true })) == assert(Plist.encode(other, { sort_keys = true })))
end

--- Text and bytes are distinct types, as are integers and reals. Each encodes and decodes with its own type. An
--- integer past signed 64 bits keeps its bit pattern and is marked `unsigned`.
function Example.kinds()
  local value = Plist.array({ Plist.string("caf\u{E9}"), Plist.data("\xCA\xFE"), Plist.integer(1), Plist.real(1),
    Plist.unsigned(-1) })
  local xml = assert(Plist.encode(value, { form = "xml" }))
  assert(xml:find("<string>caf\u{E9}</string>", 1, true) ~= nil and xml:find("yv4=", 1, true) ~= nil)
  assert(xml:find("<integer>1</integer>", 1, true) ~= nil and xml:find("<real>1.0</real>", 1, true) ~= nil)
  assert(xml:find("<integer>18446744073709551615</integer>", 1, true) ~= nil)
  local items = assert(assert(Plist.decode(xml)).items)
  local kinds: mut {string} = {}
  for _, item in ipairs(items) do
    kinds[#kinds + 1] = item.kind
  end
  print(table.concat(kinds, " ")) -- string data integer real integer
  assert(table.concat(kinds, " ") == "string data integer real integer")
  assert(assert(items[5]).unsigned == true and assert(items[5]).integer == -1)
end

--- Construct a date from seconds since 1970, as `os.time` counts them. The value stores seconds since 2001, as a
--- property list does, and [`Plist.reference_date`] is the difference. The binary form keeps fractional seconds,
--- while the XML form drops them.
function Example.date()
  local moon = Plist.date(-14182940 + 0.25)
  local binary = assert(Plist.encode(moon))
  local back = assert(assert(Plist.decode(binary)).date)
  print(back + Plist.reference_date) -- -14182939.75
  assert(back == moon.date and back + Plist.reference_date == -14182939.75)
  local xml = assert(Plist.encode(moon, { form = "xml" }))
  assert(xml:find("<date>1969-07-20T20:17:40Z</date>", 1, true) ~= nil)
  assert(assert(assert(Plist.decode(xml)).date) + Plist.reference_date == -14182940.0)
end

--- Encode values decoded from untrusted bytes with a size limit. In XML form, a string stored once in binary form is
--- written at each place it appears, so a small input can produce a large output.
function Example.encode_bounded()
  local text = Plist.string(("x"):rep(1000))
  local value = Plist.array({ text, text, text, text })
  local binary = assert(Plist.encode(value))
  assert(#binary < 1100)
  local xml, why = Plist.encode(assert(Plist.decode(binary)), { form = "xml", max_bytes = 2 * #binary })
  assert(xml == nil)
  print(why)
end

--- A keyed archive (NSKeyedArchiver) is a property list whose `$objects` refer to one another by UID. In this archive
--- of one string, the root is UID 1, the string's 0-based index in `$objects`. A UID has no XML element, so it passes
--- through XML as the dict Apple's tools write for it.
function Example.uid()
  local archive = Plist.dict({
    { key = "$archiver", value = Plist.string("NSKeyedArchiver") },
    { key = "$top", value = Plist.dict({ { key = "root", value = Plist.uid(1) } }) },
    { key = "$objects", value = Plist.array({ Plist.string("$null"), Plist.string("hello") }) },
  })
  local binary = assert(Plist.encode(archive))
  local back = assert(Plist.decode(binary))
  local root = assert(Plist.get(assert(Plist.get(back, "$top")), "root"))
  assert(root.kind == "uid")
  local objects = assert(assert(Plist.get(back, "$objects")).items)
  local object = assert(objects[assert(root.uid) + 1])
  print(object.text) -- hello
  assert(object.text == "hello")
  local xml = assert(Plist.encode(archive, { form = "xml" }))
  assert(xml:find("<key>CF$UID</key>\n\t\t\t<integer>1</integer>", 1, true) ~= nil)
  local from_xml = assert(Plist.get(assert(Plist.get(assert(Plist.decode(xml)), "$top")), "root"))
  assert(from_xml.kind == "uid" and from_xml.uid == 1)
end

--- Arrays and dicts nest up to 64 levels deep for both decoding and encoding unless [`max_depth`] sets another limit.
--- This example tests three nested arrays under limits of two and three.
function Example.max_depth()
  local xml = "<plist><array><array><array/></array></array></plist>"
  local value, why = Plist.decode(xml, { max_depth = 2 })
  assert(value == nil)
  print(why) -- plist: nested deeper than 2 (at 1/1)
  local nested = assert(Plist.decode(xml, { max_depth = 3 }))
  local bytes, encode_why = Plist.encode(nested, { max_depth = 2 })
  assert(bytes == nil and tostring(encode_why) == "plist: nested deeper than 2")
end

--- [`Plist.form`] identifies a file's form from its first bytes, so you can write it back in the same form.
function Example.form()
  local function rewritten(bytes: string): string
    local form = assert(Plist.form(bytes))
    local value = assert(Plist.decode(bytes))
    local out = assert(Plist.encode(value, { form = form }))
    return out
  end
  local binary = assert(Plist.encode(Plist.string("x")))
  local xml = assert(Plist.encode(Plist.string("x"), { form = "xml" }))
  assert(Plist.form(binary) == "binary" and Plist.form(xml) == "xml" and Plist.form("{ a = 1; }") == nil)
  assert(rewritten(binary) == binary and rewritten(xml) == xml)
end

return Example
