--- `cosmic fetch`: a single GET over [`cosmic.http`] for quick inspection or digest-verified downloads. Without `-o`,
--- the body goes to standard output so `cosmic fetch <url> | cosmic json '$.items'` can read it. With `-o`, the body
--- goes to a temporary file, renamed into place only after the full body arrives and matches every requested
--- digest. Digests are computed while writing, and a mismatch leaves no target file and no `.part`. A device, FIFO or
--- process descriptor (`-o /dev/null`, `-o /dev/stdout`) is written in place like standard output, never replaced by
--- a regular file ([`Fs.output`]).
---
--- A digest comes from `--sha256`, `--sha512` or the URL fragment (`<url>#sha256=<hex>`). The fragment also accepts
--- `#sha256sum=`, `#sha512=` and `#sha512sum=`, with multiple entries joined by `&`, matching pip's format so one
--- string specifies both URL and digest. The fragment is stripped before sending the request and is never printed. An
--- unrelated fragment is dropped, unless a parameter looks like an unsupported checksum (`sha1=`, `SHA256=`,
--- `sha-256=`, `sha256:`, `md5=`). That exits 2, so a typo cannot leave a body unverified. A digest that is not hex
--- of the required length exits 2 before any request. If a flag and a fragment specify the same algorithm, they must
--- match or the command exits 2. If they specify different algorithms, both are checked and all must match. A
--- mismatch prints the algorithm, the expected digest and the actual digest.
---
--- Like `cosmic json`, it prints no summary; standard output is the body. Its `spec` (cmd/cosmic/verb_spec.tl) is
--- `bare`. Exit statuses:
---
--- * 0: the body was delivered.
--- * 1: the server returned a status outside 2xx, or a digest did not match.
--- * 2: the command line or URL was refused.
--- * 5: the fetch failed (no connection, truncated body, or a failed write to `-o` or standard output).
---
--- Three fixed decisions (not TODOs):
---
--- * GET only. It does not post, put or send headers. Callers that need more use [`cosmic.http`].
--- * A status outside 2xx always fails, like `curl -f`, with no flag to disable it. This prevents piping an error
---   page into `cosmic json` or saving it as a download. To inspect an error, `fetch head` prints the status and
---   headers before failing on a non-2xx.
--- * A digest without `-o` buffers the whole body in memory with no cap and writes it only if the digest matches.
---   Bytes already written to a pipe cannot be recalled, and `cosmic fetch --sha256 <hex> <url> | cosmic json` is
---   useful. The cost is buffering the body in memory; `-o` streams instead.
---
--- The fetch follows redirects as [`cosmic.http`] does, up to 10 hops ([`Http.Options.max_redirects`]). A longer
--- chain fails the fetch. A fetch starting at an https URL refuses a redirect to http by default (exit 5, with a
--- message). Pass `--allow-downgrade` to follow it. Like the verb's other defaults (a failing status, every
--- certificate verified), this is the safe default. A plaintext hop exposes the request and any body to anyone on the
--- path, who can also swap the body. Nobody who typed https chose that. This differs from curl's default, which
--- follows the downgrade, on purpose. For a mirror that redirects to http, `--allow-downgrade` with a digest says
--- what the script accepts. An http start URL may redirect to http or https.
---
--- If a body breaks off after some bytes go to standard output, those bytes stay sent (exit 5). A pipe cannot take
--- them back.
---
--- If SIGHUP, SIGINT or SIGTERM interrupts an `-o` download, the verb removes the temporary file, never creates the
--- target, and exits with that signal. The verb holds a [`Signal.guard`] for the download. [`Http.download`] checks
--- the guard between chunks, and any wait for data ends when the guard catches a signal. Closing the guard delivers
--- the signal again. Nothing can catch SIGKILL, so it leaves the `.part` file beside the target. This is a platform
--- limit, not a gap.
---
--- Certificates are always verified. There is no option to turn that off, and none will be added. [`Http.Options`]
--- selects what they are verified against. `--roots` sets the CA roots (`minimal`, the default, `mozilla`, `none`, or
--- root digests joined by commas). `--cacert` trusts a file's certificates in addition to them. `--pin` holds the
--- server's key to a public key pin, passed once for each pin it may match. A value of the wrong shape exits 2 before
--- any request. A `--cacert` file that cannot be read exits 5. A choice that leaves nothing to trust, or a `--cacert`
--- that holds no certificate, fails the fetch (exit 5).

local bare = require("internal.build.bare")
local Signal = require("cosmic.signal")
local Verb = require("cmd.cosmic.help.fetch")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local plural = require("lang.plural")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Stream = require("cosmic.stream")
local verb_spec = require("cmd.cosmic.verb_spec")
local String = require("cosmic.string")

--- The size of the longest text that came with a bad status and is shown.
local SAID_MOST <const> = 300

--- The `cosmic fetch` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` writes: what a test stands in for.
  record Io is bare.Io
    --- [`Http.Options.script`], for a test: canned replies in place of a
    --- connection.
    script?: {string}
  end
  --- Returns the schemes a redirect of `url` may lead to, for [`Http.Options.redirect_protocols`]. For an https
  --- `url`, returns https only, or both when `allow_downgrade` is true. Returns nil (both) for any other.
  redirect_protocols: function(url: string, allow_downgrade: boolean): {string}?
  --- Returns the message to print for an `Http` failure `why` when the fetch was limited to https redirects. Returns
  --- a plain sentence when `why` says a redirect to http is not allowed, and `why` as given otherwise or when
  --- `protocols` is nil.
  refusal: function(why: string, protocols: {string}?): string
end

--- `fetch`'s two commands: `get` (with no subcommand word) and `head`.
local commands = assert(Verb.subcommands, "fetch names its commands")
local get_command = assert(commands["get"], "fetch has a get")
local head_command = assert(commands["head"], "fetch has a head")

--- The digests a fetch can be held to: the flag `--<name>`, the fragment
--- keys that name it in a URL (`#sha256=<hex>`, the form pip reads, and
--- `#sha256sum=<hex>`), and the hex digits it takes.
local record Algorithm
  name: string
  digits: integer
  keys: {string}
end
local algorithms: {Algorithm} = {
  { name = "sha256", digits = 64, keys = { "sha256", "sha256sum" } },
  { name = "sha512", digits = 128, keys = { "sha512", "sha512sum" } },
}

function verb.redirect_protocols(url: string, allow_downgrade: boolean): {string}?
  local scheme = assert(url:match("^(%a+)://"), "is_url refused a URL without a scheme")
  if scheme:lower() ~= "https" then return nil end
  -- An https URL defaults to https redirects only, so an allowed downgrade must be requested explicitly.
  if allow_downgrade then return { "http", "https" } end
  return { "https" }
end

function verb.refusal(why: string, protocols: {string}?): string
  if protocols ~= nil and why:find("a redirect to http, a scheme opts.redirect_protocols does not allow", 1, true) ~= nil then
    return "refused a redirect from https to http (--allow-downgrade follows it)"
  end
  return why
end

--- Whether `key` is a fragment key that names one of `algorithms`.
local function recognized(key: string?): boolean
  for _, algorithm in ipairs(algorithms) do
    for _, name in ipairs(algorithm.keys) do
      if key == name then return true end
    end
  end
  return false
end

--- Returns whether a fragment parameter looks like an attempt at a checksum. It checks the name up to `=` or `:`
--- (ignoring case, `-` and `_`) for a hash prefix (`sha1`, `md5`) or a digest word. Dropping such a parameter as an
--- ordinary fragment would fetch unverified what the user believes is checked.
local function looks_like_a_checksum(parameter: string): boolean
  local head = assert(parameter:match("^[^=:]*"), "the pattern matches an empty name at worst")
  local name = (head:lower():gsub("[-_ ]", ""))
  local patterns: {string} = { "^sha%d", "^sha$", "^md%d", "^blake", "^crc%d", "^ripemd", "^whirlpool",
    "^hash$", "^hash%d", "^checksum", "^digest$", "^integrity$" }
  for _, pattern in ipairs(patterns) do
    if name:find(pattern) then return true end
  end
  return false
end

--- Parses a `--roots` value into [`Http.Options`]'s `roots`, or returns nil and an error message. Accepts a set name,
--- or comma-separated root digests of 64 hex digits (with or without `:` between bytes).
local function roots_of(value: string): ((string | {string})?, string)
  if value == "mozilla" or value == "minimal" or value == "none" then
    return value, ""
  end
  local digests: mut {string} = {}
  for digest in (value .. ","):gmatch("([^,]*),") do
    local bare_hex = digest:gsub(":", "")
    if #bare_hex ~= 64 or bare_hex:find("[^%x]") ~= nil then
      return nil, "--roots takes mozilla, minimal, none or root sha256 digests joined by commas, not " ..
        bare.shown(digest:sub(1, 80))
    end
    digests[#digests + 1] = bare_hex
  end
  return digests, ""
end

--- `body`'s digest in hex, by the name of one of `algorithms`.
local function digest_of(name: string, body: string): string
  if name == "sha512" then return Codec.hex(Hash.digest("sha512", body)) end
  return Codec.hex(Hash.digest("sha256", body))
end

--- Whether `url` names an http or https host, the only schemes there
--- are. [`Http.open`] would refuse others too, but as a failed fetch and
--- not a usage error.
local function is_url(url: string): boolean
  local authority = url:match("^%a+://([^/?#]*)")
  if authority == nil then return false end
  local scheme = assert(url:match("^(%a+)://"), "the authority matched after a scheme"):lower()
  if scheme ~= "http" and scheme ~= "https" then return false end
  local host = authority:match("([^@]*)$")
  assert(host ~= nil, "the pattern matches an empty tail at worst")
  if host:sub(1, 1) == "[" then
    return host:match("^%[.+%]") ~= nil
  end
  return host:match("^[^:]*") ~= ""
end

--- Returns `text` with terminal control bytes (below 0x20 except tab and newline, plus 0x7f) escaped as `\xNN`, so a
--- hostile server's header cannot inject an escape sequence or a line of its own. Invalid UTF-8 bytes and characters
--- that hide or reorder text are escaped too. Newlines pass because header lines are split on them, and `fetch head`
--- splits a joined Set-Cookie value on them and prefixes each piece with the header name. A newline therefore never
--- starts a line the server chose.
local function escaped(text: string): string
  return bare.escape(text, { keep_tab_newline = true, strict_utf8 = true })
end

local standard: verb.Io = { out = bare.out, err = bare.err }

--- Closes a response, which always succeeds.
local function done(response: Http.Response)
  local _, _ = response:close()
end

--- Runs the command that Flags.dispatch parsed into `read`, reading and writing through `to`, as [`verb.run`]
--- describes.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  -- `shown` is the URL as it may be printed. Any complaint carrying the original URL from a transport diagnostic is
  -- rewritten to use `shown`.
  local shown = ""
  local given = ""
  local say = bare.complainer("fetch", to.err)
  local function complain(line: string)
    if given ~= "" and shown ~= given then
      line = line:gsub(given:gsub("%p", "%%%0"), (shown:gsub("%%", "%%%%")))
    end
    say(line)
  end
  -- `cosmic fetch head <url>` asks for the status and headers; any other line is a GET.
  local head = read.path[1] == "head"
  local command = if head then head_command else get_command end
  local refuser = Flags.refuser(command, if head then "cosmic fetch head" else "cosmic fetch" end, complain)
  -- head's own refusals are labeled as Flags.dispatch labels its refusals of head's options.
  local function refuse(why: string): integer
    return refuser(if head then "head: " .. why else why end)
  end
  local parsed = read.line
  if #parsed.words ~= 1 then
    return refuse("give one URL, not " .. plural.count(#parsed.words, "word"))
  end
  -- The fragment never reaches a request, a redirect or a message: it
  -- is taken off first, and only the digests it names are kept.
  local word = parsed.words[1]
  local before, fragment = word:match("^([^#]*)#(.*)$")
  local url = before or word
  shown, given = bare.redact_url(url), url
  if url == "" then return refuse("the URL is empty") end
  if not is_url(url) then
    return refuse(url .. " is not an http:// or https:// URL")
  end
  local target = parsed.values["-o"]
  if target ~= nil and target == "" then
    return refuse("an empty file name after -o")
  end
  -- `-o -` is standard output, where the body goes with no -o.
  if target == "-" then target = nil end
  -- What the body must hash to, by algorithm, and where each came from.
  local wants: mut {string:string} = {}
  local from: mut {string:string} = {}
  local function want_digest(algorithm: Algorithm, digest: string, source: string, sep: string): string?
    local name = algorithm.name
    if #digest ~= algorithm.digits or digest:find("[^%x]") ~= nil then
      return source .. " wants " .. plural.count(algorithm.digits, "hex digit") .. ", not " .. bare.shown(digest)
    end
    digest = digest:lower()
    local earlier = wants[name]
    if earlier ~= nil and earlier ~= digest then
      return assert(from[name], "a wanted digest has its source") .. " and " .. source .. sep .. digest .. " name different " .. name .. " digests"
    end
    wants[name], from[name] = digest, source .. sep .. digest
    return nil
  end
  for _, algorithm in ipairs(algorithms) do
    local given_flag = parsed.values["--" .. algorithm.name]
    if given_flag ~= nil then
      local why = want_digest(algorithm, given_flag, "--" .. algorithm.name, " ")
      if why ~= nil then return refuse(why) end
    end
  end
  for parameter in (fragment or ""):gmatch("[^&]+") do
    local key, value = parameter:match("^([^=]+)=(.*)$")
    if looks_like_a_checksum(parameter) and not recognized(key) then
      local named = assert(parameter:match("^[^=]*"), "the pattern matches an empty name at worst")
      return refuse("#" .. named:sub(1, 40) ..
          " looks like a checksum but is not one this verb checks (it reads #sha256=, " ..
          "#sha256sum=, #sha512= and #sha512sum=, in lowercase), and the body would go unverified")
    end
    for _, algorithm in ipairs(algorithms) do
      for _, name in ipairs(algorithm.keys) do
        if key ~= nil and value ~= nil and key == name then
          local why = want_digest(algorithm, value, "#" .. key, "=")
          if why ~= nil then return refuse(why) end
        end
      end
    end
  end
  local as_json = parsed.set["--json"] == true
  if head and next(wants) ~= nil then
    return refuse("prints no body, so there is nothing for a digest to check")
  end

  local roots: (string | {string})? = nil
  local given_roots = parsed.values["--roots"]
  if given_roots ~= nil then
    local chosen, why = roots_of(given_roots)
    if chosen == nil then return refuse(why) end
    roots = chosen
  end
  local ca: string? = nil
  local cacert = parsed.values["--cacert"]
  if cacert == "" then return refuse("--cacert: " .. bare.empty_file) end
  if cacert ~= nil then
    local text, why = Flags.read(cacert)
    if text == nil then
      complain("--cacert: " .. tostring(why))
      return bare.undone
    end
    ca = text
  end
  local pins = parsed.all["--pin"]
  if pins ~= nil then
    for _, pin in ipairs(pins) do
      if #pin ~= 52 or pin:match("^sha256//[%w+/]+=$") == nil then
        return refuse("--pin takes sha256// and the base64 of 32 bytes, as Http.public_key_pin makes, not " ..
            bare.shown(pin:sub(1, 80)))
      end
    end
  end
  local redirect_protocols = verb.redirect_protocols(url, parsed.set["--allow-downgrade"] == true)
  local function failed_status(status: integer, said?: string): integer
    complain(shown .. ": HTTP " .. tostring(status) .. (if said ~= nil and said ~= "" then ": " .. said else "" end))
    return bare.failed
  end
  local function written(ok: boolean, why: string): integer
    return bare.written(complain, ok, why)
  end

  -- A device, a FIFO or one of the process's own descriptors (`-o /dev/null`, a named pipe, `-o /dev/stdout`)
  -- receives the body in place like standard output ([`Fs.output`]). The rename used for a regular `-o` file would
  -- replace it with a regular file. A digest still holds the body back until it matches.
  local out = to.out
  local device: Fs.Staged? = nil
  local _ <close> = Defer.new(function()
    local held = device
    if held ~= nil then local _, _ = held:close() end
  end)
  if target ~= nil then
    local in_place, look_trouble = Fs.in_place(target)
    if in_place == nil then
      complain(tostring(look_trouble))
      return bare.undone
    end
    if in_place then
      local file, open_trouble = Fs.output(target)
      if file == nil then
        complain(tostring(open_trouble))
        return bare.undone
      end
      device = file
      out = function(text: string): boolean, string
        local wrote, why = file:write(text)
        if not wrote then return false, tostring(why) end
        return true, ""
      end
      target = nil
    end
  end

  if target ~= nil then
    local digests: mut {Hash.Algorithm:string} = {}
    local s256, s512 = wants["sha256"], wants["sha512"]
    if s256 ~= nil then digests["sha256"] = s256 end
    if s512 ~= nil then digests["sha512"] = s512 end
    local function download(): integer
      local downloaded, why = Http.download(url, target, {
        timeout_ns = Http.FOREVER, script = to.script, roots = roots, ca = ca, pin = pins,
        redirect_protocols = redirect_protocols, digests = digests, mode = Fs.output_mode(target),
        max_bytes = math.maxinteger,
      })
      if downloaded then return bare.ok end
      local status = why.code
      if why.kind == "library" and status ~= nil then return failed_status(status) end
      complain(verb.refusal(tostring(why), redirect_protocols))
      return if why.kind == "mismatch" then bare.failed else bare.undone end
    end
    -- Held for the download and closed on any exit, including if `complain` raises. Closing re-delivers a caught
    -- signal so the process still dies from it. If no guard can be created (no descriptor left for its pipe), the
    -- download stays uninterruptible.
    local held, _ = Signal.guard()
    if held == nil then return download() end
    local _guard <close> = held
    return download()
  end

  local response, open_trouble = Http.open(url, {
    timeout_ns = Http.FOREVER, script = to.script, roots = roots, ca = ca, pin = pins,
    redirect_protocols = redirect_protocols,
  })
  if response == nil then
    complain(shown .. ": " .. verb.refusal(tostring(open_trouble), redirect_protocols))
    return bare.undone
  end
  local ok2 = response.status >= 200 and response.status < 300

  if head then
    local names: mut {string} = {}
    for name in pairs(response.headers) do
      names[#names + 1] = name
    end
    table.sort(names)
    done(response)
    local code: integer
    if as_json then
      code = bare.print_json(out, complain, {
        status = response.status, url = bare.redact_url(response.url), headers = response.headers,
      }, "expanded")
    else
      -- The reason phrase is not kept, so the status line is `HTTP <code>`.
      local lines: mut {string} = { "HTTP " .. tostring(response.status) }
      for _, name in ipairs(names) do
        -- A repeated Set-Cookie arrives joined with "\n": a line each.
        for value in String.lines((assert(response.headers[name], "a header named is a header held"))) do
          lines[#lines + 1] = escaped(name .. ": " .. value)
        end
      end
      code = written(out(table.concat(lines, "\n") .. "\n"))
    end
    if code == bare.ok and not ok2 then return failed_status(response.status) end
    return code
  end

  if not ok2 then
    -- Such as why the proxy of a machine does not reach the host. A page of HTML says nothing in its first line. A short text comes with
    -- the status, and another one could keep this waiting.
    local said = ""
    local length = math.tointeger(tonumber(response.headers["content-length"] or "")) or math.maxinteger
    if length <= SAID_MOST and (response.headers["content-type"] or ""):lower():match("^text/plain") ~= nil then
      local text, _ = Stream.read_up_to(response, SAID_MOST)
      said = String.trim((text or ""):match("^[^\r\n]*") or "")
    end
    done(response)
    return failed_status(response.status, said)
  end

  if next(wants) ~= nil then
    local body, read_trouble = Stream.read_all(response)
    done(response)
    if body == nil then
      complain(shown .. ": " .. tostring(read_trouble))
      return bare.undone
    end
    for _, algorithm in ipairs(algorithms) do
      local wanted = wants[algorithm.name]
      if wanted ~= nil then
        local got = digest_of(algorithm.name, body)
        if got ~= wanted then
          complain(shown .. ": " .. algorithm.name .. " mismatch: want " .. wanted .. ", got " .. got)
          return bare.failed
        end
      end
    end
    return written(out(body))
  end

  while true do
    local chunk, read_trouble = response:read()
    if chunk == nil or chunk == false then
      done(response)
      if chunk == nil then
        complain(shown .. ": " .. tostring(read_trouble))
        return bare.undone
      end
      return bare.ok
    end
    local sent, why = out(chunk)
    if not sent then
      done(response)
      return written(false, why)
    end
  end
end

--- `cosmic fetch <url> [options]`: returns the exit code. `argv` is the
--- command line, `fetch` at slot 1. `io` is where the body and complaints
--- go; the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("fetch", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `fetch` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads a URL it is
--- given, never the tree: never stale-checked (`bare` in
--- cmd/cosmic/verb_spec.tl).
verb.spec = {
  name = "fetch",
  guide = "questions about a data file",
  tests = { "cmd.cosmic.fetch_test", "cmd.cosmic.fetch_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`fetch` prints only the body. It exits 0 on delivery, 1 if the server returns a status outside 2xx or a digest does not match, 2 if it refuses the command line or URL, and 5 if the fetch fails (no connection, cut-off body, or failed write).",
  passthrough = "its output is the body for a pipe, so its exit status is the verdict (cmd/cosmic/fetch_test.tl)",
}

return verb
