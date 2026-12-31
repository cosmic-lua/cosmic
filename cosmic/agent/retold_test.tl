--- The result of a tool, as [`cosmic.agent.retold`] tells it to a program.
local Json = require("cosmic.json")
local Retold = require("cosmic.agent.retold")
local Test = require("cosmic.test")

Test.policy{}

local function test_an_image_in_a_result()
  local image: Json.Value = { type = "image", source = { type = "base64", media_type = "image/png", data = "AAAA" } }
  local result = Retold.result_of({ type = "tool_result", content = Json.array({ { type = "text", text = "seen" }, image }) })
  local text = assert(Json.encode(result))
  assert(text == '{"content":[{"text":"seen","type":"text"},{"data":"AAAA","mimeType":"image/png","type":"image"}],"isError":false}', text)
end
