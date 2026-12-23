--- permessage-deflate (internal/cosmic/message_deflate.tl): the handshake's words, and messages packed and unpacked,
--- held to RFC 7692's own examples (its 7.2.3).

local MessageDeflate = require("internal.cosmic.message_deflate")

local ALONE <const> = "permessage-deflate; server_no_context_takeover; client_no_context_takeover"

local function codec(kept: boolean): MessageDeflate.Codec
  return MessageDeflate.codec({ send_kept = kept, receive_kept = kept, send_bits = 15, answer = "" })
end

local function test_a_server_takes_the_first_offer_it_can()
  local record Case
    offer: string
    kept: boolean
    answer: string
  end
  local cases: {Case} = {
    { offer = "permessage-deflate", kept = true, answer = "permessage-deflate" },
    { offer = "permessage-deflate", kept = false, answer = ALONE },
    -- As Chrome and Firefox offer it.
    { offer = "permessage-deflate; client_max_window_bits", kept = true, answer = "permessage-deflate" },
    { offer = "x-webkit-deflate-frame, Permessage-Deflate;client_max_window_bits=\"10\"", kept = true, answer = "permessage-deflate" },
    { offer = "permessage-deflate; server_no_context_takeover", kept = true, answer = "permessage-deflate; server_no_context_takeover" },
    { offer = "permessage-deflate; client_no_context_takeover", kept = true, answer = "permessage-deflate; client_no_context_takeover" },
    { offer = "permessage-deflate; server_max_window_bits=15", kept = true, answer = "permessage-deflate; server_max_window_bits=15" },
    { offer = "permessage-deflate; server_max_window_bits=12", kept = true, answer = "permessage-deflate; server_max_window_bits=12" },
    { offer = "permessage-deflate; server_max_window_bits=9", kept = false, answer = ALONE .. "; server_max_window_bits=9" },
    -- A smaller window than this end can hold to: the next offer is taken.
    { offer = "permessage-deflate; server_max_window_bits=8, permessage-deflate", kept = true, answer = "permessage-deflate" },
    { offer = "permessage-deflate; server_max_window_bits=8", kept = true, answer = "" },
    { offer = "permessage-deflate; server_max_window_bits", kept = true, answer = "" },
    { offer = "permessage-deflate; client_max_window_bits=7", kept = true, answer = "" },
    { offer = "permessage-deflate; client_max_window_bits=08", kept = true, answer = "" },
    { offer = "permessage-deflate; server_no_context_takeover=1", kept = true, answer = "" },
    { offer = "permessage-deflate; client_no_context_takeover; client_no_context_takeover", kept = true, answer = "" },
    { offer = "permessage-deflate; unknown", kept = true, answer = "" },
    { offer = "permessage-bzip2", kept = true, answer = "" },
    { offer = "", kept = true, answer = "" },
  }
  for _, case in ipairs(cases) do
    local agreed = MessageDeflate.agree(case.offer, case.kept)
    local answer = if agreed ~= nil then agreed.answer else "" end
    assert(answer == case.answer, case.offer .. ": " .. answer)
    if agreed ~= nil then
      assert(agreed.send_kept == (answer:find("server_no", 1, true) == nil), case.offer)
      assert(agreed.receive_kept == (answer:find("client_no", 1, true) == nil), case.offer)
      assert(tostring(agreed.send_bits) == (answer:match("window_bits=(%d+)") or "15"), case.offer)
    end
  end
  assert((MessageDeflate.agree(nil, true)) == nil)
end

local function test_a_client_takes_only_an_answer_to_its_offer()
  assert(MessageDeflate.offer(true) == "permessage-deflate" and MessageDeflate.offer(false) == ALONE)
  local both = assert(MessageDeflate.answered("permessage-deflate; server_max_window_bits=9", true))
  assert(both.send_kept and both.receive_kept)
  local alone = assert(MessageDeflate.answered("permessage-deflate; server_no_context_takeover", false))
  assert(not alone.send_kept and not alone.receive_kept)
  local mixed = assert(MessageDeflate.answered("permessage-deflate; client_no_context_takeover", true))
  assert(not mixed.send_kept and mixed.receive_kept)
  for _, answer in ipairs({ "permessage-deflate; client_max_window_bits=15", "permessage-bzip2", "", "permessage-deflate; x",
      "permessage-deflate, permessage-deflate" }) do
    assert((MessageDeflate.answered(answer, true)) == nil, answer)
  end
  local none, why = MessageDeflate.answered("permessage-deflate", false)
  assert(none == nil and why:find("alone", 1, true) ~= nil, tostring(why))
end

local function test_the_rfcs_examples_are_read()
  local other = codec(true)
  assert(other:unpack("\xf2\x48\xcd\xc9\xc9\x07\x00", 5) == "Hello")
  assert(other:unpack("\xf2\x00\x11\x00\x00", 5) == "Hello")
  -- A stored block, a stream ended in its message, and two blocks.
  assert(other:unpack("\x00\x05\x00\xfa\xff\x48\x65\x6c\x6c\x6f\x00", 5) == "Hello")
  assert(other:unpack("\xf3\x48\xcd\xc9\xc9\x07\x00\x00", 5) == "Hello")
  assert(other:unpack("\xf2\x48\x05\x00\x00\x00\xff\xff\xca\xc9\xc9\x07\x00", 5) == "Hello")
  assert(other:unpack("\0", 5) == "")
  assert(other:unpack(assert(codec(false):pack("")), 1) == "")
end

local function test_a_message_refers_to_those_before()
  local one, other = codec(true), codec(true)
  local first = assert(one:pack("Hello"))
  one:sent()
  local second = assert(one:pack("Hello"))
  assert(#second < #first and #second <= 5, tostring(#second))
  assert(other:unpack(first, 5) == "Hello" and other:unpack(second, 5) == "Hello")
end

--- A server refers back only as far as the window the client asked for: to a message within it, and not to one past.
local function test_a_message_refers_no_further_back_than_the_window_agreed()
  local agreed = assert(MessageDeflate.agree("permessage-deflate; server_max_window_bits=9", true))
  local one, other = MessageDeflate.codec(agreed), codec(true)
  local function sent(text: string): integer
    local packed = assert(one:pack(text))
    one:sent()
    assert(other:unpack(packed, #text) == text)
    return #packed
  end
  local text = "The quick brown fox jumps over the lazy dog"
  local first = sent(text)
  assert(sent(text) < first // 2)
  local far: mut {string} = {}
  for i = 1, 600 do
    far[i] = string.char(128 + (i * i) % 127)
  end
  sent(table.concat(far))
  assert(sent(text) >= first - 2)
end

local function test_messages_alone_refer_to_no_other()
  local one = codec(false)
  local first = assert(one:pack("Hello"))
  assert(first == assert(one:pack("Hello")) and one.deflater == nil)
  local other = codec(false)
  assert(other:unpack(first, 5) == "Hello" and other.inflater == nil)
  -- One that refers to an earlier message is refused.
  local none, why = other:unpack("\xf2\x00\x11\x00\x00", 5)
  assert(none == nil and why.code == 1007, tostring(why))
end

local function test_a_message_is_held_to_its_limit()
  local packed = assert(codec(false):pack(("x"):rep(5000000)))
  assert(#packed < 10000)
  assert(#assert(codec(false):unpack(packed, 5000000)) == 5000000)
  local none, why = codec(false):unpack(packed, 4999999)
  assert(none == nil and why.code == 1009, tostring(why))
end

local function test_bytes_after_the_end_of_the_data_are_refused()
  for _, data in ipairs({ "\3\0\3\0\0", "\3\0x", "\7" }) do
    local none, why = codec(true):unpack(data, 100)
    assert(none == nil and why.code == 1007, ("%q: %s"):format(data, tostring(why)))
  end
end

--- A message that was packed and never sent is not referred to.
local function test_a_message_never_sent_is_not_referred_to()
  local one, other = codec(true), codec(true)
  assert(one:pack("Hello"))
  local packed = assert(one:pack("Hello"))
  one:sent()
  assert(other:unpack(packed, 5) == "Hello")
  assert(other:unpack(assert(one:pack("Hello")), 5) == "Hello")
  one:close()
  other:close()
  assert(one.deflater == nil and one.unsent == nil and other.inflater == nil)
end
