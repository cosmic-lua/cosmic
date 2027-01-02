--- Fuzz properties for [`internal.cosmic.relay_wire`], whose readers take the bytes
--- an untrusted program sends the relay: none raises on any bytes, none
--- reports more bytes consumed than it was given, a read in pieces
--- (every prefix of an input) agrees with the read of the whole, and a
--- request built from what a read found reads back as the same
--- result. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs
--- (cosmic/fuzz.tl).

local Fixture = require("internal.build.relay_wire_fixture")
local Fuzz = require("cosmic.fuzz")
local Wire = require("internal.cosmic.relay_wire")

--- A reader's result, reduced to what the properties compare.
local record Answer
  --- `more`, `done` or `refused` (a hello's `name` and `no_sni` are done,
  --- and its `not_tls` and `malformed` refused).
  status: string
  consumed: integer
  --- Every field the result carries, so that two results compare whole.
  key: string
end

--- A format of bytes: a reader of it, made afresh, as a function that
--- feeds the next bytes and returns its result; and a generator of them.
local record Format
  name: string
  fresh: function(): function(string): Answer
  gen: function(Fuzz.Source): string
end

local function shown(fields: {any}): string
  local out: mut {string} = {}
  for i = 1, #fields do
    out[i] = tostring(fields[i])
  end
  return table.concat(out, "|")
end

local function connect_fresh(): function(string): Answer
  local reader = Wire.connect_reader()
  return function(chunk: string): Answer
    local r = reader:feed(chunk)
    return { status = r.status, consumed = r.consumed,
      key = shown({ r.status, r.consumed, r.reason, r.http_status, r.host, r.kind, r.port, r.authorization }) .. -- checked: any_use*8
        "|" .. (r.forward or "") }
  end
end

local function greeting_fresh(password: boolean): function(): function(string): Answer
  return function(): function(string): Answer
    local reader = Wire.socks_greeting_reader(if password then "the token" else nil end)
    return function(chunk: string): Answer
      local r = reader:feed(chunk)
      return { status = r.status, consumed = r.consumed, key = shown({ r.status, r.consumed, r.reason, r.method }) } -- checked: any_use*4
    end
  end
end

local function auth_fresh(): function(string): Answer
  local reader = Wire.socks_auth_reader()
  return function(chunk: string): Answer
    local r = reader:feed(chunk)
    return { status = r.status, consumed = r.consumed,
      key = shown({ r.status, r.consumed, r.reason, r.username, r.password }) } -- checked: any_use*5
  end
end

local function request_fresh(): function(string): Answer
  local reader = Wire.socks_request_reader()
  return function(chunk: string): Answer
    local r = reader:feed(chunk)
    return { status = r.status, consumed = r.consumed,
      key = shown({ r.status, r.consumed, r.reason, r.reply, r.host, r.kind, r.port }) } -- checked: any_use*7
  end
end

local function hello_fresh(): function(string): Answer
  local reader = Wire.hello_reader()
  return function(chunk: string): Answer
    local r = reader:feed(chunk)
    local status = if r.status == "more" then "more" elseif (r.status == "name" or r.status == "no_sni" or r.status == "encrypted_sni") then
      "done" else "refused" end
    return { status = status, consumed = r.consumed, key = shown({ r.status, r.consumed, r.reason, r.name }) } -- checked: any_use*4
  end
end

--- The result of `format` for `input` fed whole.
local function whole(format: Format, input: string): Answer
  return format.fresh()(input)
end

--- Characters a name's labels are drawn from: valid ones, and those the
--- rules refuse (an underscore, a space, a high byte, a NUL).
local LABEL_CHARS <const> = { "a", "b", "z", "A", "Z", "0", "7", "-", "a", "b", "c", "x", "_", " ", "\xc3", "\0" }

--- Whole labels that need care.
local LABELS <const> = { "com", "example", "localhost", "xn--a", "1", "0x7f", "127", "a-", "-a", "", ("a"):rep(63),
  ("a"):rep(64) }

--- Characters of a label the rules accept, and the ends one may start
--- and finish with.
local SOUND_INNER <const> = { "a", "b", "z", "A", "0", "7", "-", "x" }
local SOUND_ENDS <const> = { "a", "b", "z", "Q", "0", "7" }

local function gen_label(src: Fuzz.Source, sound: boolean): string
  if sound then
    local out: mut {string} = { Fuzz.pick(src, SOUND_ENDS) }
    while Fuzz.more(src, #out, 8) do
      out[#out + 1] = Fuzz.pick(src, SOUND_INNER)
    end
    out[#out + 1] = Fuzz.pick(src, SOUND_ENDS)
    return table.concat(out)
  end
  if src:int(0, 3) == 0 then
    return Fuzz.pick(src, LABELS)
  end
  local out: mut {string} = {}
  while Fuzz.more(src, #out, 10) do
    out[#out + 1] = Fuzz.pick(src, LABEL_CHARS)
  end
  return table.concat(out)
end

--- A host name: one the rules accept when `sound`, else any of the above.
local function gen_name(src: Fuzz.Source, sound: boolean): string
  local labels: mut {string} = {}
  while Fuzz.more(src, #labels, 4) do
    labels[#labels + 1] = gen_label(src, sound)
  end
  labels[#labels + 1] = if not sound and src:int(0, 5) == 0 then gen_label(src, false) else
    Fuzz.pick(src, { "com", "example", "org", "Net" }) end
  return table.concat(labels, ".") .. (if src:int(0, 6) == 0 then "." else "" end)
end

local OCTETS <const> = { "0", "1", "127", "255", "256", "010", "08", "9", "300", "", "1a" }

local function gen_ipv4(src: Fuzz.Source, sound: boolean): string
  local parts: mut {string} = {}
  for _ = 1, 4 do
    local part = if not sound and src:int(0, 3) == 0 then Fuzz.pick(src, OCTETS) else tostring(src:int(0, 255)) end
    parts[#parts + 1] = part
  end
  while not sound and Fuzz.more(src, #parts - 4, 2) do
    parts[#parts + 1] = tostring(src:int(0, 255))
  end
  if not sound and src:int(0, 9) == 0 then
    table.remove(parts)
  end
  return table.concat(parts, ".")
end

local GROUPS <const> = { "0", "0", "0", "1", "ff", "FFFF", "abcd", "0000", "12345", "g", "" }

--- An IPv6 address without brackets, in the forms the notation allows
--- (full, `::` for a run, a dotted tail) and some it does not.
local function gen_ipv6(src: Fuzz.Source, sound: boolean): string
  local groups: mut {string} = {}
  for _ = 1, 8 do
    local group = if not sound and src:int(0, 4) == 0 then Fuzz.pick(src, GROUPS) else
      ("%x"):format(if src:int(0, 3) == 0 then src:int(0, 65535) else 0 end) end
    groups[#groups + 1] = group
  end
  while not sound and Fuzz.more(src, #groups - 8, 2) do
    groups[#groups + 1] = "1"
  end
  if not sound and src:int(0, 9) == 0 then
    table.remove(groups)
  end
  local form = src:int(0, 3)
  if form == 0 and not sound then
    return table.concat(groups, ":")
  end
  local at = src:int(1, #groups)
  local stop = src:int(at, #groups)
  local left = table.concat(groups, ":", 1, at - 1)
  local right = table.concat(groups, ":", stop + 1)
  if form == 1 and stop == #groups and at <= 6 then
    right = gen_ipv4(src, true)
  elseif form == 1 and right ~= "" then
    right = right:gsub("[^:]*$", "") .. gen_ipv4(src, sound)
  end
  return left .. "::" .. right
end

--- A `host:port` authority of every kind, valid or not.
local function gen_target(src: Fuzz.Source): string
  local kind = src:int(1, 8)
  local sound = src:int(0, 2) ~= 0
  local port = if src:int(0, 5) == 0 then Fuzz.pick(src, { "0", "00", "080", "65535", "65536", "-1", "", "443x", "1" .. ("0"):rep(5) }) else
    tostring(src:int(1, 65535)) end
  if kind <= 4 then
    return gen_name(src, sound) .. ":" .. port
  elseif kind <= 6 then
    return gen_ipv4(src, sound) .. ":" .. port
  elseif kind == 7 then
    return "[" .. gen_ipv6(src, sound) .. "]:" .. port
  end
  return Fuzz.bytes(src, 12)
end

local HEADER_NAMES <const> = { "Host", "Proxy-Authorization", "proxy-authorization", "User-Agent", "X-A", "A B", "", "Bad:",
  "Connection", "Proxy-Connection", "Upgrade" }
local HEADER_VALUES <const> = { "x", "", "Basic YTpi", "  spaced \t", "\xff\xfe", "v", "v", ("v"):rep(100), "a\0b", "\1" }

--- A CONNECT request: its parts drawn (mostly sound ones), then damaged,
--- cut short or followed by what the tunnel carries.
local function gen_connect(src: Fuzz.Source): string
  local method = if src:int(0, 9) == 0 then Fuzz.pick(src, { "GET", "connect", "POST", "" }) else "CONNECT" end
  local version = if src:int(0, 9) == 0 then Fuzz.pick(src, { "HTTP/2", "HTTP/1.0", "http/1.1", "" }) else "HTTP/1.1" end
  local request_target = gen_target(src)
  -- A plain request to an absolute URL, as a proxy client sends one for http.
  if src:int(0, 4) == 0 then
    method = Fuzz.pick(src, { "GET", "POST", "HEAD" })
    request_target = Fuzz.pick(src, { "http://", "HTTP://", "https://" }) .. request_target:gsub(":%d+$", "", src:int(0, 1)) ..
      Fuzz.pick(src, { "/", "/a?b=c", "", "?q", "#f" })
  end
  local lines: mut {string} = { method .. " " .. request_target .. " " .. version }
  while Fuzz.more(src, #lines - 1, 6) do
    local name = if src:int(0, 5) == 0 then Fuzz.pick(src, HEADER_NAMES) else Fuzz.pick(src, { "Host", "Proxy-Authorization", "User-Agent" }) end
    local value = if src:int(0, 6) == 0 then Fuzz.pick(src, HEADER_VALUES) else Fuzz.pick(src, { "x", "Basic YTpi", "v" }) end
    lines[#lines + 1] = name .. ": " .. value
  end
  local text = table.concat(lines, "\r\n") .. "\r\n\r\n"
  local damaged = Fuzz.mutate(src, text, if src:int(0, 2) == 0 then 2 else 0 end)
  if src:int(0, 3) == 0 then
    damaged = damaged .. "\22\3\1tunnel"
  end
  return damaged
end

local function gen_greeting(src: Fuzz.Source): string
  local out: mut {string} = { if src:int(0, 9) == 0 then string.char(src:int(0, 255)) else "\5" end }
  local methods: mut {string} = {}
  while Fuzz.more(src, #methods, 5) do
    methods[#methods + 1] = string.char(Fuzz.pick(src, { 0, 0, 1, 2, 2, 255, src:int(0, 255) }))
  end
  out[#out + 1] = string.char(if src:int(0, 9) == 0 then src:int(0, 255) else #methods end)
  out[#out + 1] = table.concat(methods)
  local text = table.concat(out)
  if src:int(0, 4) == 0 then
    text = text .. Fuzz.bytes(src, 4)
  end
  return Fuzz.mutate(src, text, if src:int(0, 3) == 0 then 1 else 0 end)
end

local function gen_auth(src: Fuzz.Source): string
  local user = Fuzz.bytes(src, 8)
  local pass = Fuzz.bytes(src, 8)
  local text = (if src:int(0, 9) == 0 then "\2" else "\1" end) .. string.char(#user) .. user .. string.char(#pass) .. pass
  if src:int(0, 4) == 0 then
    text = text .. Fuzz.bytes(src, 4)
  end
  return Fuzz.mutate(src, text, if src:int(0, 3) == 0 then 2 else 0 end)
end

local function gen_socks_request(src: Fuzz.Source): string
  local atyp = if src:int(0, 9) == 0 then src:int(0, 6) else Fuzz.pick(src, { 1, 3, 3, 4 }) end
  local address: string
  if atyp == 1 then
    address = Fuzz.bytes(src, 4)
    address = address .. ("\0"):rep(4 - #address)
  elseif atyp == 4 then
    address = if src:int(0, 3) == 0 then Fuzz.bytes(src, 16) else Fixture.ipv6_bytes(("%x::%x"):format(src:int(0, 65535), src:int(0, 65535))) end
  else
    local name = gen_name(src, src:int(0, 2) ~= 0)
    name = name:sub(1, 255)
    address = string.char(#name) .. name
  end
  local command = if src:int(0, 6) == 0 then src:int(0, 4) else 1 end
  local port = if src:int(0, 9) == 0 then 0 else src:int(1, 65535) end
  local text = Fixture.socks_request(command, atyp, address, port)
  if src:int(0, 4) == 0 then
    text = text .. Fuzz.bytes(src, 4)
  end
  return Fuzz.mutate(src, text, if src:int(0, 3) == 0 then 2 else 0 end)
end

--- Extensions a hello may carry besides its server name.
local function gen_extras(src: Fuzz.Source): {string}
  local out: mut {string} = {}
  while Fuzz.more(src, #out, 4) do
    out[#out + 1] = Fixture.extension(Fuzz.pick(src, { 0, 10, 11, 21, 43, 0xfe0d, 0xffce, 0xff02, 0xff03, 65535 }), Fuzz.bytes(src, 8))
  end
  return out
end

local function gen_hello(src: Fuzz.Source): string
  local kind = src:int(0, 11)
  if kind == 0 then
    return Fuzz.bytes(src, 24)
  end
  local name: string? = nil
  if src:int(0, 4) ~= 0 then
    name = gen_name(src, src:int(0, 2) ~= 0)
  end
  local message = Fixture.hello({
    name = name,
    session = if src:int(0, 9) == 0 then src:int(0, 40) else src:int(0, 32) end,
    suites = if src:int(0, 9) == 0 then src:int(0, 3) else 2 end,
    extra = gen_extras(src),
    server_name = if src:int(0, 14) == 0 then Fuzz.bytes(src, 12) else nil end,
  })
  local sizes: mut {integer} = {}
  while Fuzz.more(src, #sizes, 4) do
    sizes[#sizes + 1] = src:int(1, 80)
  end
  local text = Fixture.records(message, sizes, Fuzz.pick(src, { 0x0301, 0x0303, 0x0301, 0x0304 }))
  if src:int(0, 4) == 0 then
    text = text .. Fuzz.bytes(src, 6)
  end
  -- Another record, or what looks like one, before the hello.
  if src:int(0, 9) == 0 then
    text = string.char(src:int(20, 24), 3, src:int(0, 5)) .. string.pack(">s2", Fuzz.bytes(src, 8)) .. text
  end
  return Fuzz.mutate(src, text, if src:int(0, 3) == 0 then 2 else 0 end)
end

local READERS <const>: {Format} = {
  { name = "connect head", fresh = connect_fresh, gen = gen_connect },
  { name = "socks greeting", fresh = greeting_fresh(false), gen = gen_greeting },
  { name = "socks greeting with a password", fresh = greeting_fresh(true), gen = gen_greeting },
  { name = "socks username and password", fresh = auth_fresh, gen = gen_auth },
  { name = "socks request", fresh = request_fresh, gen = gen_socks_request },
  { name = "client hello", fresh = hello_fresh, gen = gen_hello },
}

local function fuzz_no_reader_raises_or_consumes_past_its_input(): Fuzz.Target
  local properties: mut {Fuzz.Property} = {}
  for _, format in ipairs(READERS) do
    properties[#properties + 1] = {
      name = format.name .. " is total and bounded",
      gen = function(src: Fuzz.Source): string
        if src:int(0, 7) == 0 then
          return Fuzz.bytes(src, 40)
        end
        return format.gen(src)
      end,
      requires = { "more", "done", "refused" },
      shares = { more = 0.01, done = 0.05, refused = 0.1 },
      check = function(input: string): boolean, string
        local ok, got = pcall(whole, format, input)
        if not ok then
          return false, "raised " .. tostring(got)
        end
        local answer = got as Answer -- checked: cast_refused
        if answer.status ~= "more" and answer.status ~= "done" and answer.status ~= "refused" then
          return false, "answered " .. tostring(answer.status)
        end
        if answer.consumed > #input then
          return false, ("consumed %d of %d bytes"):format(answer.consumed, #input)
        end
        if (answer.status == "done") ~= (answer.consumed > 0) then
          return false, ("%s having consumed %d bytes"):format(answer.status, answer.consumed)
        end
        Fuzz.label(answer.status)
        return true, ""
      end,
    }
  end
  return Fuzz.targets(properties)
end

local function fuzz_feeding_in_pieces_agrees_with_feeding_the_whole(): Fuzz.Target
  local properties: mut {Fuzz.Property} = {}
  for _, format in ipairs(READERS) do
    properties[#properties + 1] = {
      name = format.name .. " in pieces",
      gen = format.gen,
      requires = { "done", "refused", "pieces" },
      shares = { done = 0.05, refused = 0.1 },
      check = function(input: string): boolean, string
        local all = whole(format, input)
        Fuzz.label(all.status)
        -- Fed in two pieces at every cut: what the first decides is what
        -- the whole decides, and the second ends where the whole does.
        for cut = 0, #input do
          local feed = format.fresh()
          local first = feed(input:sub(1, cut))
          if first.status ~= "more" then
            if first.key ~= all.key then
              return false, ("the first %d bytes answer %s, not %s"):format(cut, first.key, all.key)
            end
          elseif all.status ~= "more" then
            Fuzz.label("pieces")
          end
          local second = feed(input:sub(cut + 1))
          if second.key ~= all.key then
            return false, ("fed %d bytes and then the rest, it answers %s, not %s"):format(cut, second.key, all.key)
          end
          if feed("more bytes").key ~= all.key and all.status ~= "more" then
            return false, "an answer given is not given again"
          end
        end
        -- And a byte at a time.
        local feed = format.fresh()
        local last: Answer?
        for at = 1, #input do
          last = feed(input:sub(at, at))
        end
        if last ~= nil and last.key ~= all.key then
          return false, ("fed a byte at a time it answers %s, not %s"):format(last.key, all.key)
        end
        return true, ""
      end,
    }
  end
  return Fuzz.targets(properties)
end

--- Records of any kind, version and length, then a hello.
local function gen_hidden(src: Fuzz.Source): string
  local text = ""
  while Fuzz.more(src, #text, 40) do
    text = text .. string.char(src:int(0, 130), src:int(0, 4), src:int(0, 4)) .. string.pack(">s2", Fuzz.bytes(src, 8))
  end
  return text .. gen_hello(src)
end

--- The watch for a hidden hello, or for one after `first`, answers alike
--- however its bytes are split.
local function the_watch_agrees_in_pieces(name: string, first_hello?: Wire.Hello): Fuzz.Target
  return Fuzz.target({
    name = name,
    gen = gen_hidden,
    requires = { "hidden", "passed" },
    shares = { hidden = 0.1, passed = 0.05 },
    check = function(input: string): boolean, string
      local all = Wire.hello_watch(first_hello):feed(input)
      Fuzz.label(if all ~= nil then "hidden" else "passed" end)
      for cut = 0, #input do
        local watch = Wire.hello_watch(first_hello)
        local first = watch:feed(input:sub(1, cut))
        if (first or watch:feed(input:sub(cut + 1))) ~= all then
          return false, ("fed %d bytes and then the rest, it does not answer %s"):format(cut, tostring(all))
        end
      end
      local watch = Wire.hello_watch(first_hello)
      local found: string? = nil
      for at = 1, #input do
        found = found or watch:feed(input:sub(at, at))
      end
      return found == all, "fed a byte at a time it answers " .. tostring(found)
    end,
  })
end

local function fuzz_the_watch_agrees_in_pieces(): Fuzz.Target
  return the_watch_agrees_in_pieces("hidden client hello in pieces")
end

local function fuzz_the_watch_after_a_hello_agrees_in_pieces(): Fuzz.Target
  return the_watch_agrees_in_pieces("second client hello in pieces",
    { status = "name", consumed = 1, name = "svc.test" })
end

local function authority_of(host: string, kind: string, port: integer): string
  return (if kind == "ipv6" then "[" .. host .. "]" else host end) .. ":" .. tostring(port)
end

local function fuzz_a_request_built_from_an_answer_reads_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "connect head round trip",
    gen = gen_connect,
    requires = { "name", "ipv4", "ipv6", "authorization", "rebuilt" },
    shares = { name = 0.05, ipv4 = 0.02, ipv6 = 0.02, authorization = 0.02 },
    check = function(input: string): boolean, string
      local first = Wire.connect_reader():feed(input)
      if first.status ~= "done" then
        return true, ""
      end
      Fuzz.label(assert(first.kind))
      local headers: mut {string} = {}
      local authorization = first.authorization
      if authorization ~= nil then
        Fuzz.label("authorization")
        headers[1] = "Proxy-Authorization: " .. authorization
      end
      local rebuilt = Fixture.connect(authority_of(assert(first.host), assert(first.kind), assert(first.port)), headers)
      local second = Wire.connect_reader():feed(rebuilt)
      if second.status ~= "done" or second.host ~= first.host or second.kind ~= first.kind or second.port ~= first.port or
          second.authorization ~= first.authorization or second.consumed ~= #rebuilt then
        return false, ("%q read as %s %s %s and rebuilt as %q reads %s %s %s"):format(input, first.host, first.kind,
          first.port, rebuilt, tostring(second.host), tostring(second.kind), tostring(second.port))
      end
      Fuzz.label("rebuilt")
      return true, ""
    end,
  })
end

local function fuzz_a_socks_request_built_from_an_answer_reads_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "socks request round trip",
    gen = gen_socks_request,
    requires = { "name", "ipv4", "ipv6", "rebuilt" },
    shares = { name = 0.05, ipv4 = 0.02, ipv6 = 0.02 },
    check = function(input: string): boolean, string
      local first = Wire.socks_request_reader():feed(input)
      if first.status ~= "done" then
        return true, ""
      end
      local kind = assert(first.kind)
      Fuzz.label(kind)
      local address: string
      local host = assert(first.host)
      local first_kind = first.kind
      if first_kind == "name" then
        address = string.char(#host) .. host
      elseif first_kind == "ipv4" then
        local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        local oa, ob, oc, od = math.tointeger(tonumber(a)), math.tointeger(tonumber(b)),
          math.tointeger(tonumber(c)), math.tointeger(tonumber(d))
        assert(oa and ob and oc and od, "an ipv4 host is four numbers")
        address = string.char(oa, ob, oc, od)
      else
        address = Fixture.ipv6_bytes(host)
      end
      local first_kind2 = first.kind
      local atyp = if first_kind2 == "name" then 3 elseif first_kind2 == "ipv4" then 1 else 4 end
      local rebuilt = Fixture.socks_request(1, atyp, address, assert(first.port))
      local second = Wire.socks_request_reader():feed(rebuilt)
      if second.status ~= "done" or second.host ~= first.host or second.kind ~= first.kind or second.port ~= first.port or
          second.consumed ~= #rebuilt then
        return false, ("%q read as %s:%s and rebuilt as %q reads %s:%s"):format(input, first.host, first.port, rebuilt,
          tostring(second.host), tostring(second.port))
      end
      Fuzz.label("rebuilt")
      return true, ""
    end,
  })
end

local function fuzz_a_hello_built_from_an_answer_reads_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "client hello round trip",
    gen = gen_hello,
    requires = { "name", "rebuilt" },
    shares = { name = 0.05 },
    check = function(input: string): boolean, string
      local first = Wire.hello_reader():feed(input)
      if first.status ~= "name" then
        return true, ""
      end
      Fuzz.label("name")
      local rebuilt = Fixture.records(Fixture.hello({ name = first.name }))
      local second = Wire.hello_reader():feed(rebuilt)
      if second.status ~= "name" or second.name ~= first.name or second.consumed ~= #rebuilt then
        return false, ("%q read as %s and rebuilt as %q reads %s"):format(input, first.name, rebuilt, tostring(second.name))
      end
      Fuzz.label("rebuilt")
      return true, ""
    end,
  })
end

local function fuzz_a_username_and_password_built_from_an_answer_reads_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "socks auth round trip",
    gen = gen_auth,
    requires = { "rebuilt" },
    shares = { rebuilt = 0.02 },
    check = function(input: string): boolean, string
      local first = Wire.socks_auth_reader():feed(input)
      if first.status ~= "done" then
        return true, ""
      end
      local username, password = assert(first.username), assert(first.password)
      local rebuilt = "\1" .. string.char(#username) .. username .. string.char(#password) .. password
      local second = Wire.socks_auth_reader():feed(rebuilt)
      if second.status ~= "done" or second.username ~= first.username or second.password ~= first.password or
          second.consumed ~= #rebuilt then
        return false, ("%q read as %q:%q and rebuilt as %q"):format(input, first.username, first.password, rebuilt)
      end
      Fuzz.label("rebuilt")
      return true, ""
    end,
  })
end

local function fuzz_a_refusal_reply_is_one_status_line_of_visible_text(): Fuzz.Target
  return Fuzz.target({
    name = "connect refusal reply",
    gen = function(src: Fuzz.Source): string
      return Fuzz.pack({ tostring(src:int(400, 599)), if src:int(0, 5) == 0 then ("x"):rep(src:int(190, 220)) else Fuzz.bytes(src, 30) end })
    end,
    requires = { "controls", "visible" },
    shares = { controls = 0.1, visible = 0.1 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local status = math.tointeger(tonumber(fields[1]))
      local reason = fields[2]
      assert(status and reason, "the generator packs a status and a reason")
      local reply = Wire.connect_refusal(status, reason)
      local phrase = reply:match("^HTTP/1%.1 " .. tostring(status) .. " ([^\r\n]*)\r\n")
      if phrase == nil or phrase == "" or #phrase > 200 or phrase:find("[^\32-\126]") ~= nil then
        return false, ("%q gave the status line of %q"):format(reason, reply)
      end
      local told = Wire.connect_refusal(status, reason, nil, true)
      if told:match("\r\nContent%-Length: (%d+)\r\n\r\n") ~= tostring(#phrase + 1) or told:sub(-#phrase - 5) ~= "\r\n\r\n" .. phrase .. "\n" then
        return false, ("%q gave the text of %q"):format(reason, told)
      end
      local rest = reply:sub(#phrase + #tostring(status) + 13)
      -- The headers a status adds (`connect_refusal`): the method a 405 allows, and the credentials a 407 asks for.
      local added = if status == 405 then "Allow: CONNECT\r\n"
        elseif status == 407 then "Proxy-Authenticate: Basic realm=\"proxy\"\r\n" else "" end
      if rest ~= added .. "Connection: close\r\nContent-Length: 0\r\n\r\n" then
        return false, ("%q gave more than a status line: %q"):format(reason, reply)
      end
      Fuzz.label(if reason:find("[^\32-\126]") ~= nil then "controls" else "visible" end)
      return true, ""
    end,
  })
end

local function fuzz_a_hello_with_an_encrypted_server_name_is_never_named(): Fuzz.Target
  return Fuzz.target({
    name = "client hello encrypted server name",
    gen = function(src: Fuzz.Source): string
      local kinds: {integer} = { 0xfe0d, 0xffce, 0xff02, 0xff03 }
      local sizes: mut {integer} = {}
      while Fuzz.more(src, #sizes, 3) do
        sizes[#sizes + 1] = src:int(1, 60)
      end
      local sizes_text: mut {string} = {}
      for i, size in ipairs(sizes) do
        sizes_text[i] = tostring(size)
      end
      return Fuzz.pack({ gen_name(src, true), tostring(Fuzz.pick(src, kinds)), Fuzz.bytes(src, 12),
        if src:int(0, 1) == 0 then "before" else "after" end, table.concat(sizes_text, ",") })
    end,
    requires = { "encrypted" },
    shares = { encrypted = 0.5 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local sizes: mut {integer} = {}
      local sizes_text = fields[5]
      assert(sizes_text, "the generator packs the record sizes")
      for size in sizes_text:gmatch("%d+") do
        local number = math.tointeger(tonumber(size))
        assert(number, "the record sizes are digits")
        sizes[#sizes + 1] = number
      end
      local extension_kind = math.tointeger(tonumber(fields[2]))
      local extension_body = fields[3]
      assert(extension_kind and extension_body, "the generator packs an extension")
      local encrypted = Fixture.extension(extension_kind, extension_body)
      local extras = if fields[4] == "before" then { encrypted, Fixture.extension(21, "") } else { Fixture.extension(21, ""), encrypted } end
      local hello = Fixture.hello({ name = fields[1], extra = extras })
      local r = Wire.hello_reader():feed(Fixture.records(hello, sizes))
      if r.status == "name" or r.name ~= nil then
        return false, ("named %s although an extension encrypts it"):format(tostring(r.name))
      end
      if r.status ~= "encrypted_sni" then
        return false, ("answered %s %s"):format(r.status, tostring(r.reason))
      end
      Fuzz.label("encrypted")
      return true, ""
    end,
  })
end
