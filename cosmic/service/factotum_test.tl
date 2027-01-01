--- Keys as files ([`cosmic.service.factotum`]).

local Directory = require("cosmic.directory")
local Factotum = require("cosmic.service.factotum")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with the keys of `tmp` and the path of their files.
local function served(tmp: string, body: function(Factotum.Keys, string))
  Poll.run(function()
    local keys = assert(Factotum.open(tmp .. "/deep/keys.db"))
    local files <close> = assert(Directory.serve(tmp .. "/factotum", keys.at))
    body(keys, tmp .. "/factotum")
    files:close()
    assert(keys:close())
  end)
end

--- Returns the line of `ctl` that adds `secret` for `host`.
local function line(host: string, secret: string): string
  return ('key {"proto":"header","host":"%s","!key":"%s"}\n'):format(host, secret)
end

--- Returns the message of the failed write of `text` to `ctl`.
local function refusal(at: string, text: string): string
  local done, why = Fs.write(at .. "/ctl", text)
  assert(done == nil, "ctl took " .. text)
  return why.message
end

--- Returns the message of a request for the key of `host` that fails.
local function unmet(keys: Factotum.Keys, host: string): string
  local secret, why = keys:need(host)
  assert(secret == nil)
  return why.message
end

--- Starts a request for the key of `host`, whose result goes into `got`.
local function asks(keys: Factotum.Keys, host: string, got: mut {string}): Poll.Task
  return Poll.spawn(function()
    local secret, why = keys:need(host)
    got[#got + 1] = if secret ~= nil then secret else "failed: " .. why.message end
  end)
end

--- Returns what `file` has next, or "" at its end.
local function told(file: Fs.File): string
  local part, why = file:read(1000)
  if part == nil then error(why.message) end
  return if part == false then "" else part end
end

local WANTS <const> = '{"proto":"header","host":"a.example"}\n'

local function test_a_key_is_added_and_listed_without_its_secret(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    assert(assert(Fs.read(at .. "/ctl")) == "")
    assert(Fs.write(at .. "/ctl", line("b.example", "sk-b") .. line("A.example:443", "sk a\u{e9}") .. line("a.example:8443", "sk-port")))
    assert(assert(Fs.read(at .. "/ctl")) == [[
key {"proto":"header","host":"a.example","!key":null}
key {"proto":"header","host":"a.example:8443","!key":null}
key {"proto":"header","host":"b.example","!key":null}
]])
    assert(assert(keys:need("a.example")) == "sk a\u{e9}")
    assert(assert(keys:need("a.example:8443")) == "sk-port")
    assert(assert(Fs.read(at .. "/README")):find("needkey", 1, true) ~= nil)
  end)
  assert((assert(Fs.stat(tmp .. "/deep/keys.db")).mode & 0x1ff) == 0x180)
  -- Another run finds them.
  served(tmp, function(keys: Factotum.Keys, _: string)
    assert(assert(keys:need("B.EXAMPLE")) == "sk-b")
  end)
end

local function test_ctl_replaces_and_deletes_no_key(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-first")))
    assert(refusal(at, line("A.example", "sk-second")):find("a.example has a key already", 1, true) ~= nil)
    assert(refusal(at, 'delkey {"host":"a.example"}\n'):find("only adds keys", 1, true) ~= nil)
    assert(assert(keys:need("a.example")) == "sk-first")
    assert(keys:delete("A.example") == true)
    assert(keys:delete("a.example") == false)
    assert(assert(Fs.read(at .. "/ctl")) == "")
    -- Another key would take the place of its bytes.
    assert(assert(Fs.read(tmp .. "/deep/keys.db")):find("sk-first", 1, true) == nil)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-second")))
    assert(assert(keys:need("a.example")) == "sk-second")
  end)
end

local function test_a_wrong_line_is_refused_without_its_text(tmp: string)
  served(tmp, function(_: Factotum.Keys, at: string)
    for _, text in ipairs({
        "hush", "key", "key hush", 'key {"!key":"hush"', 'key ["hush"]', 'key {"proto":"header","host":"a.example","key":"hush"}',
        'key {"proto":"header","host":"a.example","!key":"hush","hush":1}', 'key {"proto":"hush","host":"a.example","!key":"hush"}',
        'key {"host":"a.example","!key":"hush"}', 'key {"proto":"header","!key":"hush"}', 'key {"proto":"header","host":"a.example"}',
        'key {"proto":"header","host":"a.example","!key":""}', 'key {"proto":"header","host":"a.example","!key":null}',
        'key {"proto":"header","host":"a.example","!key":"hush\\n"}', 'key {"proto":"header","host":"https://hush/","!key":"hush"}',
        'key {"proto":"header","host":"a.example:","!key":"hush"}', 'key {"proto":"header","host":"a.example:65536","!key":"hush"}',
        'key {"proto":"header","host":"","!key":"hush"}',
    }) do
      assert(refusal(at, text .. "\n"):find("hush", 1, true) == nil, text)
    end
    assert(assert(Fs.read(at .. "/ctl")) == "")
  end)
end

local function test_a_missing_key_fails_at_once_if_nobody_reads_needkey(tmp: string)
  served(tmp, function(keys: Factotum.Keys, _: string)
    assert(unmet(keys, "a.example"):find("there is no key for a.example", 1, true) ~= nil)
  end)
end

local function test_requests_wait_for_the_key_that_needkey_tells_of(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local first <close> = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local one, two = asks(keys, "a.example", got), asks(keys, "A.example:443", got)
    assert(told(first) == WANTS)
    -- One that comes later is told too.
    local second <close> = assert(Fs.open_read(at .. "/needkey"))
    assert(told(second) == WANTS)
    -- Another key does not end the wait, and two requests for one host are one line.
    assert(Fs.write(at .. "/ctl", line("b.example", "sk-b")))
    local other = asks(keys, "c.example", {})
    assert(told(first) == '{"proto":"header","host":"c.example"}\n')
    assert(#got == 0)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-a")))
    assert(one:join())
    assert(two:join())
    assert(table.concat(got, " ") == "sk-a sk-a")
    other:cancel()
    local _, _ = other:join()
    assert(next(keys.missing) == nil)
  end)
end

local function test_a_request_fails_when_the_last_reader_closes_needkey(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local first = assert(Fs.open_read(at .. "/needkey"))
    local second = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local request = asks(keys, "a.example", got)
    assert(told(second) == WANTS)
    assert(first:close())
    -- The request runs before the one that is started after it.
    local later = asks(keys, "b.example", {})
    assert(told(second) == '{"proto":"header","host":"b.example"}\n')
    assert(#got == 0 and keys.missing["a.example"] ~= nil)
    later:cancel()
    local _, _ = later:join()
    assert(second:close())
    -- The one that opens it next does not keep the request waiting.
    local third <close> = assert(Fs.open_read(at .. "/needkey"))
    assert(request:join())
    assert(#got == 1 and got[1]!:find("failed: there is no key for a.example", 1, true) == 1)
    local again = asks(keys, "a.example", got)
    assert(told(third) == WANTS)
    again:cancel()
    local _, _ = again:join()
  end)
end

local function test_needkey_is_only_read(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local done, why = Fs.write(at .. "/needkey", "x")
    assert(done == nil and why.errno == sys.EACCES, why!.message)
    assert(next(keys.readers) == nil)
  end)
end

local function test_a_close_fails_the_requests_that_wait(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local reader <close> = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local request = asks(keys, "a.example", got)
    assert(told(reader) == WANTS)
    assert(keys:close())
    assert(request:join())
    assert(got[1] == "failed: the database of the keys is closed")
    assert(unmet(keys, "a.example") == "the database of the keys is closed")
    local gone, why = keys:delete("a.example")
    assert(gone == nil and why!.message == "the database of the keys is closed")
    assert(refusal(at, line("a.example", "hush")):find("hush", 1, true) == nil)
  end)
end

local function test_a_key_of_another_process_is_found(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local reader <close> = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local request = asks(keys, "a.example", got)
    assert(told(reader) == WANTS)
    local other = assert(Factotum.open(tmp .. "/deep/keys.db"))
    assert(assert(other.at("ctl", "")).open!({ reads = false, writes = true, appends = false, empties = true })!.write!(line("a.example", "sk-other")))
    assert(other:close())
    assert(refusal(at, line("a.example", "sk-mine")):find("has a key already", 1, true) ~= nil)
    assert(request:join())
    assert(got[1] == "sk-other")
  end)
end
