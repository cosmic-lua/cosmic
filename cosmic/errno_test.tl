local Errors = require("cosmic.errors")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local errno = require("cosmic.errno")
local sys = require("cosmic.sys")

--- The docs of [`cosmic.errno`], which the guidance of an uncaught error quotes.
Test.policy{ store_text = true }

local record Field
  name: string
  text: string
end

local fields: {Field} = {
  { name = "ENOENT", text = errno.ENOENT }, { name = "EACCES", text = errno.EACCES },
  { name = "EEXIST", text = errno.EEXIST }, { name = "ENOTDIR", text = errno.ENOTDIR },
  { name = "EISDIR", text = errno.EISDIR }, { name = "ENOSPC", text = errno.ENOSPC },
  { name = "EMFILE", text = errno.EMFILE },
}

--- Every message cosmic.errno keys its guidance on is the one a failure
--- carries on this OS for the errno of that name: a field whose text no
--- failure says would guide nothing.
local function test_each_field_is_the_message_of_its_errno()
  local messages: mut {string:string} = {}
  for number = 1, 4095 do
    local name = sys.errno_name(number)
    if name ~= nil and messages[name] == nil then
      messages[name] = sys.errno_message(number)
    end
  end
  for _, field in ipairs(fields) do
    local name, text = field.name, field.text
    local message = messages[name]
    assert(message ~= nil, name .. " is no errno this OS names")
    assert(message == text, name .. " says " .. message .. ", not " .. text)
  end
end

--- The fields listed here are all that [`cosmic.errno`] has: one added there is held to both tests.
local function test_every_field_is_listed()
  local count = 0
  for _, db in ipairs(Store.databases()) do
    -- A database may hold no docs: a test's own store is beside the tool's.
    local rows, _ = db:rows("SELECT count(*) FROM docs WHERE module = 'cosmic.errno' AND kind = 'field'")
    if rows ~= nil then count = math.max(count, assert(rows[1]):integer(1)) end
  end
  assert(count == #fields, "cosmic.errno has " .. tostring(count) .. " fields")
end

--- An uncaught error that ends with one of the messages is followed by
--- what its field says to check; one that only quotes a message is not.
local function test_an_uncaught_errno_message_is_guided_by_its_field()
  for _, field in ipairs(fields) do
    for _, message in ipairs({ field.text, "/x/y.toml: " .. field.text, "/home/me/project/a.txt: " .. field.text,
        "/work/git/a: " .. field.text, "t.tl:3: y: " .. field.text .. "\nstack traceback:" }) do
      local told = Errors.guidance(message) or ""
      assert(told:find("cosmic: Errno." .. field.name .. ": ", 1, true) == 1, message .. " is told: " .. told)
    end
    local quoted = Errors.guidance("y: " .. field.text .. " (os error)") or ""
    assert(not quoted:find("Errno.", 1, true), quoted)
  end
  assert(Errors.guidance("a.txt: No such file or directory") == "cosmic: Errno.ENOENT: the path does not exist -- " ..
      "check it is spelled right, and that\ncosmic:   every parent directory already exists; cosmic.fs creates no\n" ..
      "cosmic:   parent directories on its own\n")
end
