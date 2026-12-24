--- Worked examples for [`cosmic.yaml`], shown by `cosmic docs` and run by
--- `cosmic test`.

local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Yaml = require("cosmic.yaml")

local record Example end

--- A configuration file, checked against a record of the program's own.
function Example.decode()
  local record Config
    name: string
    ports: {integer}
    note?: string
  end
  local value = assert(Yaml.decode_object("name: tidy\nports:\n  - 80\n  - 443  # TLS\nnote:\n"))
  local config = assert(Shape.record_of("Config"):into(value))
  print(config.name, #config.ports, config.note) -- tidy	2	nil
  assert(config.name == "tidy" and config.ports[2] == 443 and config.note == nil)
end

--- A word that readers of YAML disagree about is refused, and the message says what to write.
function Example.decode_disputed()
  local value, why = Yaml.decode("country: no\n")
  print(why) -- yaml: line 1, column 10: no is a boolean to some readers ...
  assert(value == nil and tostring(why):find('write false, or "no" for the text', 1, true) ~= nil)
end

--- The front matter of a Markdown file, and the text under it.
function Example.front_matter()
  local page = assert(Yaml.front_matter("---\ntitle: Hello\ntags: [a, b]\n---\nThe text.\n"))
  local matter = assert(page.matter)
  print(matter["title"], page.body) -- Hello	The text.
  assert(matter["title"] == "Hello" and Json.get(matter, { "tags", 2 }) == "b")
end

return Example
