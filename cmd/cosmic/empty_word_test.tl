--- What the verbs say of an empty word on their command lines. A refusal that repeats it would end after a colon, which
--- reads as a message cut short, so each says that the word is empty.

local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local invoke = require("cmd.cosmic.invoke")

local record Case
  words: {string}
  says: string
end

local function test_a_refusal_says_that_the_word_is_empty(tmp: string)
  local cases: {Case} = {
    { words = { "agent", "ask", "--audio=", "hi" }, says = "agent: ask: --audio: an empty value; usage: " },
    { words = { "agent", "ask", "--image=", "hi" }, says = "agent: ask: --image: an empty value; usage: " },
    { words = { "agent", "ask", "--mcp=", "hi" }, says = "agent: ask: --mcp: an empty value; usage: " },
    { words = { "agent", "ask", "--run-text=", "hi" }, says = "agent: ask: --run-text: an empty value; usage: " },
    { words = { "agent", "policy", "--connect=" }, says = "agent: policy: --connect: an empty value; usage: " },
    { words = { "agent", "policy", "--grant=" }, says = "agent: policy: --grant: an empty value; usage: " },
    { words = { "agent", "policy", "--uncap=" }, says = "agent: policy: --uncap: an empty value; usage: " },
    { words = { "archive", "create", "", "a.csv" }, says = "archive: create: an empty file name; usage: " },
    { words = { "bom", "cyclonedx", "-o", "" }, says = "bom: cyclonedx: -o: an empty file name; usage: " },
    { words = { "bom", "a", "" }, says = "bom: an empty word names no file" },
    { words = { "build", "-o", "" }, says = "build: -o: an empty directory name\n" },
    { words = { "cache", "" }, says = "cache: no such command: an empty word names none; usage: " },
    { words = { "cache", "clean", "" }, says = "cache: no such cache: an empty word names none; it takes " },
    { words = { "check", "" }, says = "check: an empty file name" },
    { words = { "check", "--standalone", "" }, says = "check: an empty file name" },
    { words = { "codec", "" }, says = "codec: no such encoding: an empty word names none; there are hex" },
    { words = { "fetch", "" }, says = "fetch: the URL is empty; usage: " },
    { words = { "fetch", "head", "" }, says = "fetch: head: the URL is empty; usage: " },
    { words = { "fetch", "--cacert=", "https://example.com/" }, says = "fetch: --cacert: an empty file name; usage: " },
    { words = { "fetch", "--pin=", "https://example.com/" }, says = "makes, not \"\"; usage: " },
    { words = { "fetch", "--=x", "https://example.com/" },
      says = "fetch: no such option: --=x; an option's name goes before the \"=\"" },
    { words = { "fix", "" }, says = "fix: an empty file name" },
    { words = { "hash", "--hmac-file=", "a.csv" }, says = "hash: --hmac-file: an empty file name; usage: " },
    { words = { "help", "" }, says = "help: no such verb: an empty word names none; usage: " },
    { words = { "lsp", "" }, says = "lsp: takes no words, given \"\"; usage: " },
    { words = { "mcp", "tools", "--timeout=", "--", "x" }, says = "at most 86400, not \"\"; usage: " },
    { words = { "pack", "-o", "" }, says = "pack: -o: an empty file name" },
    { words = { "pack", "--cacert=" }, says = "pack: --cacert: an empty file name" },
    { words = { "pack", "--onecrl=" }, says = "pack: --onecrl: an empty file name" },
    { words = { "pack", "--tzdata=" }, says = "pack: --tzdata: an empty file name" },
    { words = { "pack", "" }, says = "pack: an empty file name" },
    { words = { "sandbox", "--", "" }, says = "sandbox: the program's name is empty; see " },
    { words = { "sql", "a.csv", "--as=" }, says = "no format \"\" (known: " },
    { words = { "sql", "a.csv", "--at=" }, says = "sql: --at \"\": " },
    { words = { "test", "--timeout=" }, says = "--timeout must be a positive whole number, not \"\"\n" },
    { words = { "test", "--bench", "--against=" }, says = "test: --against: an empty name of a cosmic or a commit\n" },
    { words = { "test", "--mutate=" }, says = "test: --mutate: an empty file name\n" },
    { words = { "test", "" }, says = "test: an empty word names no test; name a file" },
    { words = { "fetch", "--roots=", "https://example.com/" }, says = "joined by commas, not \"\"; usage: " },
    { words = { "fetch", "https://example.com/#sha256=" }, says = "wants 64 hex digits, not \"\"" },
    { words = { "help", "time", "add", "" }, says = "has no commands of its own, so none named by an empty word" },
    { words = { "lsp", "--listen=" }, says = "in brackets, given \"\"; usage: " },
    { words = { "lsp", "--socket=" }, says = "lsp: --socket takes a file's path, given \"\"; usage: " },
    { words = { "rand", "int", "", "1" }, says = "the bounds are whole numbers, not \"\" and 1" },
    { words = { "release", "list", "--commit=" }, says = "hex digits, not \"\"; usage: " },
    { words = { "release", "list", "--until=" }, says = "or a date, not \"\"; usage: " },
    { words = { "sandbox", "--cwd=", "--", "x" }, says = "sandbox: --cwd takes a directory, not \"\"; see " },
    { words = { "sandbox", "--database=" }, says = "sandbox: --database: an empty file name; see " },
    { words = { "sandbox", "--modules=", "--", "x" }, says = "cosmic.fs, not \"\"; see " },
    { words = { "sandbox", "--set-env=", "--", "x" }, says = "as LANG=C, not \"\"; see " },
    { words = { "sandbox", "--user=", "--", "x" }, says = "to 4294967294, not \"\"; see " },
    { words = { "tailscale", "forward", "" }, says = "15432:db:5432, not \"\"; usage: " },
    { words = { "tailscale", "proxy", "--password-file=" }, says = "--password-file: an empty file name" },
    { words = { "wireguard", "proxy", "" }, says = "wireguard: an empty file name; usage: " },
    { words = { "wireguard", "relay", "" }, says = "\"\" is no host:port of a WireGuard endpoint, such as 192.0.2.1:51820; usage: " },
    { words = { "wireguard", "relay", "--token-file=", "192.0.2.1:51820" }, says = "--token-file: an empty file name; usage: " },
    { words = { "--version", "" }, says = "--version takes nothing after it, not an empty word\n" },
  }
  assert(Fs.write(tmp .. "/a.csv", "a\n1\n"))
  for _, case in ipairs(cases) do
    local ran = invoke.run(case.words, { cwd = tmp })
    local line = "cosmic"
    for _, word in ipairs(case.words) do
      line = line .. (" %q"):format(word)
    end
    assert(ran.code == 2 and ran.stdout == "", ("%s: exit %d: %s%s"):format(line, ran.code, ran.stdout, ran.stderr))
    assert(String.starts_with(ran.stderr, "cosmic: ") and ran.stderr:find(case.says, 1, true) ~= nil, line .. ": " .. ran.stderr)
  end
end
