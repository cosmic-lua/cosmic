--- Worked examples for [`cosmic.http.multipart`], shown by `cosmic docs`
--- under the symbol each one demonstrates and run by `cosmic test` like
--- any other test -- see doc/design.md's `examples` table.

local Multipart = require("cosmic.http.multipart")
local Stream = require("cosmic.stream")

local record Example
end

--- A form with a field and a file, as a browser posts one. `boundary` is the
--- parameter of the request's Content-Type. The filename is what the
--- client said: the path is cut from it, and it may be shown, but never used to
--- name a file; nor is the field's name, which the client chose too. A part is read whole
--- only since a server bounds the body. A body that is cut short fails.
function Example.reader()
  local body = table.concat({
    "--XX",
    'Content-Disposition: form-data; name="title"',
    "",
    "A cat",
    "--XX",
    'Content-Disposition: form-data; name="photo"; filename="../../cat.png"',
    "Content-Type: image/png",
    "",
    "\137PNG",
    "--XX--",
    "",
  }, "\r\n")
  local fields: mut {string: string} = {}
  local files: mut {string: string} = {}
  local form = assert(Multipart.reader(Stream.from_string(body), { boundary = "XX" }))
  while true do
    local part, why = form:next_part()
    if part == nil then error(tostring(why)) end
    if part == false then break end
    local data = assert(Stream.read_all(part.body))
    print(part.name, part.filename, part.content_type, #data)
    if part.filename ~= nil then files[part.name] = data else fields[part.name] = data end
  end
  assert(fields["title"] == "A cat" and files["photo"] == "\137PNG")

  local half = body:sub(1, (assert(body:find("cat", 1, true))))
  local cut = assert(Multipart.reader(Stream.from_string(half), { boundary = "XX" }))
  local part, _ = cut:next_part()
  assert(part ~= nil and part ~= false)
  local data, why = Stream.read_all(part.body)
  print(data, why)
  assert(data == nil and why.message:find("^multipart: ") ~= nil)
end

return Example
