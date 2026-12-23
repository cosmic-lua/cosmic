--- The check of the tree that a function of the standard library answers a failure as a `Failure` ([`cosmic.failure`]),
--- which says its kind, errno and path, and not as words alone.

local _ = require("internal.build.reads.all")
local String = require("cosmic.string")
local symbols = require("internal.cosmic.symbols")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_failures
end

--- The parts of `text` between the bytes `at` that no bracket holds, without the spaces around each.
local function parts(text: string, at: string): {string}
  local out: mut {string} = {}
  local depth, from = 0, 1
  for index = 1, #text do
    local char = text:sub(index, index)
    if char:find("[(<{]") ~= nil then
      depth = depth + 1
    elseif char:find("[)>}]") ~= nil then
      depth = depth - 1
    elseif char == at and depth == 0 then
      out[#out + 1] = String.trim(text:sub(from, index - 1))
      from = index + 1
    end
  end
  out[#out + 1] = String.trim(text:sub(from))
  return out
end

--- What the function of `signature` (a function's, a function type's, or a field's of one) returns, as the signature
--- spells it; "" where it returns nothing or is no function.
local function returned(signature: string): string
  local bare = signature:gsub("^mut ", "")
  local after = bare:match("^function[^(]*(%(.*)$") or bare:match("^[%w_]+%??: function[^(]*(%(.*)$") or
    bare:match("^type [^=]*= function[^(]*(%(.*)$")
  if after == nil then return "" end
  local params = after:match("^%b()")
  if params == nil then return "" end
  return after:sub(#params + 1):match("^:%s*(.*)$") or ""
end

--- Whether the function of `signature` answers a failure as words: a pair whose second is a `string` (or a `string?`)
--- beside a first that is nil, may be, or is a boolean or `false`.
function tree_failures.words(signature: string): boolean
  for _, answer in ipairs(parts(returned(signature), "|")) do
    local values = parts(answer:match("^%((.*)%)$") or answer, ",")
    local first, second = values[1], values[2]
    if #values == 2 and first ~= nil and (second == "string" or second == "string?") and
        (first == "nil" or first == "boolean" or first == "false" or first:sub(-1) == "?") then
      return true
    end
  end
  return false
end

--- The functions that still answer words, by `<module> <symbol>`.
-- TODO: move each to `(T) | (nil, Failure)`, a family of one module at a time, and take it out of this list. One whose
-- nil says none, not a failure, answers `false` for it; one that only tells yes from no answers a boolean alone.
local worded: {string} = {
  "cosmic.acme Request",
  "cosmic.agent Session.prompt",
  "cosmic.agent Session.resume",
  "cosmic.agent Session.settle",
  "cosmic.agent Session.warm",
  "cosmic.agent.attachment check",
  "cosmic.agent.attachment fits_session",
  "cosmic.agent.attachment from_file",
  "cosmic.agent.attachment new",
  "cosmic.agent.auth Send",
  "cosmic.agent.auth Sign",
  "cosmic.agent.auth from",
  "cosmic.agent.openrouter OpenRouter.sign",
  "cosmic.agent.openrouter sign",
  "cosmic.agent.policy hold_git",
  "cosmic.agent.policy of",
  "cosmic.agent.policy put_aside",
  "cosmic.agent.policy session",
  "cosmic.agent.provider message",
  "cosmic.agent.sessions add",
  "cosmic.agent.sessions answer",
  "cosmic.agent.sessions fork",
  "cosmic.agent.sessions latest",
  "cosmic.agent.sessions list",
  "cosmic.agent.sessions load",
  "cosmic.agent.sessions mark",
  "cosmic.agent.sessions open",
  "cosmic.agent.sessions output",
  "cosmic.agent.sessions read",
  "cosmic.agent.sessions request",
  "cosmic.agent.sessions shown",
  "cosmic.agent.sessions start",
  "cosmic.agent.stream message",
  "cosmic.edit apply",
  "cosmic.flags dispatch",
  "cosmic.flags parse",
  "cosmic.flags read",
  "cosmic.flags reader",
  "cosmic.flags spool",
  "cosmic.flags write",
  "cosmic.fuzz Property.check",
  "cosmic.fuzz replay",
  "cosmic.http.fields params",
  "cosmic.http.fields sendable",
  "cosmic.log Logger.complain",
  "cosmic.log Logger.say",
  "cosmic.mdns MdnsResponder.answering",
  "cosmic.mdns MdnsResponder:serve",
  "cosmic.net.passage Gate:pass",
  "cosmic.netstack Conn:address",
  "cosmic.netstack Conn:peer",
  "cosmic.netstack Conn:shutdown",
  "cosmic.netstack.packet parse",
  "cosmic.policy decode",
  "cosmic.proc gone",
  "cosmic.project directory",
  "cosmic.protobuf decode",
  "cosmic.protobuf decode_varint",
  "cosmic.protobuf describe",
  "cosmic.protobuf encode",
  "cosmic.protobuf.schema Schema.Build.close",
  "cosmic.protobuf.schema Schema.Build.done",
  "cosmic.protobuf.schema Schema.Codec.decode",
  "cosmic.protobuf.schema Schema.Codec.encode",
  "cosmic.protobuf.schema Schema.Codec.read",
  "cosmic.protobuf.schema Schema.Codec.write",
  "cosmic.relay.address check",
  "cosmic.relay.address permitted",
  "cosmic.sandbox.term_relay TermRelay.run",
  "cosmic.sandbox.term_relay run",
  "cosmic.shape Shape.Typed.decode_into",
  "cosmic.shape Shape.Typed.into",
  "cosmic.shape Shape.decode_into",
  "cosmic.shape Shape.into",
  "cosmic.stream Duplex.shutdown",
  "cosmic.stream Hashing.digest",
  "cosmic.test needs_of",
  "cosmic.tls Certs:begin",
  "cosmic.tls Certs:load",
  "cosmic.tls Client:accepts",
  "cosmic.tls Client:session",
  "cosmic.web.assets Source.get",
  "cosmic.web.dev SuperviseOptions.start",
  "cosmic.web.dev supervise",
  "cosmic.web.tailnet Reached.put_up",
  "cosmic.web.types App.url_for",
  "cosmic.web.types AppSpec.lifespan",
  "cosmic.web.types MountOptions.reverse",
  "cosmic.web.types Request.base_url",
  "cosmic.web.types Request.bytes",
  "cosmic.web.types Request.query",
  "cosmic.web.types Request.text",
  "cosmic.web.types Request.url_for",
  "cosmic.web.types ReverseEntry.resolve",
  "cosmic.web.types Route.reverse",
  "cosmic.web.types Router.reverse",
  "cosmic.webauthn credential_id",
  "cosmic.webauthn verify_authentication",
  "cosmic.webauthn verify_registration",
}

--- Each public function of `db` that answers a failure as words ([`tree_failures.words`]) and is not of `held` (by
--- default the list above), as `<file>:<line>: <module> <symbol> ...`, and each of `held` that no longer does.
function tree_failures.worded(db: Build, held?: {string}): {string}
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.signature, d.file, d.line FROM docs d WHERE " .. symbols.shown_docs("d", true) ..
      " AND d.signature LIKE '%string%' ORDER BY d.file, d.line, d.id")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local left: mut {string: boolean} = {}
  for _, name in ipairs(held or worded) do
    left[name] = true
  end
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local name = row:text(1) .. " " .. row:text(2)
    if tree_failures.words(row:text(3)) then
      if left[name] == true then
        seen[name] = true
      else
        out[#out + 1] = row:text(4) .. ":" .. tostring(row:integer(5)) .. ": " .. name .. " answers a failure as a " ..
          "string, which holds no kind, errno or path: return `(T) | (nil, Failure)` (cosmic/failure.tl), " ..
          "`(true) | (nil, Failure)` where it has no value to return"
      end
    end
  end
  for _, name in ipairs(held or worded) do
    if seen[name] ~= true then
      out[#out + 1] = name .. " is listed in internal/build/tree_checks/failures.tl as answering a failure as a " ..
        "string, but no public function of that name does: take it out"
    end
  end
  return out
end

return tree_failures
