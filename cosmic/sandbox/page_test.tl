--- What a web page's host holds of a policy, and what a start there refuses: the parts that need no page.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Page = require("cosmic.sandbox.page")
local type Rules = require("cosmic.sandbox")
local sys = require("cosmic.sys")

local function test_a_field_that_no_page_holds_is_refused()
  local refused: {string:Rules.Policy} = {
    isolate = { isolate = { "proc" } },
    loopback = { grants = { { loopback = "127.0.0.2" } } },
    credential = { grants = { { credential = "GH_TOKEN", host = "api.github.com" } } },
    jit = { grants = { { calls = "jit" } } },
    nest = { grants = { { calls = "nest" } } },
    setid = { grants = { { calls = "setid" } } },
    from = { grants = { { path = "/a", letters = "r", from = "/b" } } },
    ["unix sockets"] = { grants = { { path = "/a", letters = "u" } } },
    tailnet = { grants = { { connect = "tag:db:5432" } } },
    open_files = { limits = { open_files = 9 } },
    file_bytes = { limits = { file_bytes = 9 } },
    cpu_seconds = { limits = { cpu_seconds = 9 } },
    processes = { limits = { processes = 9 } },
    tmp_bytes = { limits = { tmp_bytes = 9 } },
    memory_bytes = { limits = { memory_bytes = 9 } },
    cpu_percent = { limits = { cpu_percent = 9 } },
    whole = { setup = { whole = true } },
    user = { setup = { user = 1000 } },
    group = { setup = { group = 1000 } },
    database = { setup = { database = { path = "/a.db" } } },
    set_env_digests = { setup = { set_env_digests = { A = ("0"):rep(64) } } },
  }
  for word, policy in pairs(refused) do
    local why = Page.unsupported(policy)
    assert(why:find(word, 1, true) ~= nil, word .. ": " .. why)
  end
end

local function test_what_a_page_holds_is_told_by_real_paths(tmp: string)
  local dir = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(dir .. "/tree/kept"))
  assert(sys.symlink("tree", dir .. "/named"))
  local policy: Rules.Policy = { limits = {}, setup = { tmp = true, set_env = { A = "b" } }, grants = {
    { path = "named", letters = "rwc" }, { at_most = "tree/kept", letters = "r" }, { calls = "fork" },
    { connect = "api.github.com:443" }, { env = "HOME" } } }
  assert(Page.unsupported(policy) == "")
  local text = assert(Page.text(assert(Page.plan(policy, dir))))
  assert(text == '{"calls":["fork"],"caps":[{"letters":"r","path":"' .. dir .. '/tree/kept"}],"connect":["api.github.com:443"],' ..
      '"paths":[{"letters":"rwc","path":"' .. dir .. '/tree"}]}', text)
  assert(assert(Page.text(assert(Page.plan({}, dir)))) == '{"calls":[],"caps":[],"connect":[],"paths":[]}')
end

local function test_the_text_is_json_whatever_a_name_holds()
  local name = '/a"b\\c\n\0\127é'
  local text = assert(Page.text({ paths = { { path = name, letters = "r" } }, caps = {}, calls = {}, connect = { name } }))
  local got = Json.decode_object(text)!
  local paths = Json.array_of(got["paths"])!
  assert(Json.string_of(Json.object_of(paths[1])!["path"]) == name and Json.array_of(got["connect"])![1] == name, text)
  local none, why = Page.text({ paths = {}, caps = {}, calls = {}, connect = { "a\255" } })
  assert(none == nil and why.message:find("not valid UTF-8", 1, true) ~= nil)
end

local function test_a_link_that_leads_out_of_a_grant_is_refused(tmp: string)
  local dir = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(dir .. "/tree"))
  assert(Fs.mkdirs(dir .. "/out"))
  assert(sys.symlink("../out", dir .. "/tree/link"))
  local _, why = Page.plan({ grants = { { path = "tree", letters = "rwc" }, { path = "tree/link", letters = "r" } } }, dir)
  assert(why!.message:find("leads out", 1, true) ~= nil, why!.message)
  local _, gone = Page.plan({ grants = { { path = "nothing", letters = "r" } } }, dir)
  assert(gone!.message:find("does not exist", 1, true) ~= nil, gone!.message)
end
