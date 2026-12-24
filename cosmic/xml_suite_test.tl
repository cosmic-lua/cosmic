--- [`cosmic.xml`] against Richard Tobin's tests of XML namespaces, from the W3C's XML conformance suite. The rest of that
--- suite is not in the tree, because most of its parts do not say that they may be copied.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Xml = require("cosmic.xml")

local DIRECTORY <const> = "vendor/xml-tests/eduni/namespaces/1.0"

Test.policy{ grants = { { path = "vendor/xml-tests/eduni/namespaces/1.0", letters = "r" } } }

--- The documents that break a rule only through what their document type declares, by why they are read once it is cut.
local DECLARED <const>: {string: string} = {
  ["012.xml"] = "two namespace names are equal only for an attribute declared NMTOKEN",
  ["043.xml"] = "a colon in the name of a declared ID",
  ["044.xml"] = "a colon in the name of a declared entity",
}

--- The type that the suite's list gives each document: `valid`, `invalid` (no fault for a reader that does not validate),
--- `error` (a fault that a reader need not tell) or `not-wf`.
local function listed(): {string: string}
  local types: mut {string: string} = {}
  for _, event in ipairs(assert(Xml.events(assert(Fs.read(DIRECTORY .. "/rmt-ns10.xml"))))) do
    if event.kind == "start" and event.name == "TEST" then
      types[assert(event.attributes!["URI"])] = assert(event.attributes!["TYPE"])
    end
  end
  return types
end

local function test_each_document_gets_the_verdict_of_the_list()
  local count = 0
  for name, kind in pairs(listed()) do
    count = count + 1
    local text = assert(Fs.read(DIRECTORY .. "/" .. name))
    local bare, cuts = text:gsub("<!DOCTYPE [^%[>]*%[.-%]%s*>", "")
    if cuts > 0 then
      local _, whole = Xml.events(text, { namespaces = true })
      assert(tostring(whole):find("a document type declared inside the document", 1, true) ~= nil,
        ("%s: %s"):format(name, tostring(whole)))
    end
    local _, why = Xml.events(bare, { namespaces = true })
    local refused = kind == "not-wf" and DECLARED[name] == nil
    assert((why ~= nil) == refused, ("%s (%s): %s"):format(name, kind, tostring(why)))
  end
  assert(count == 48, "the list names " .. tostring(count) .. " documents")
end
