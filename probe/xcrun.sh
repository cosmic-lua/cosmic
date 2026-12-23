D=$1; DEV=$(xcode-select -p); echo "dev $DEV"; ls -ld /var/db/xcode_select_link; env | grep -i "xcode\|sdk\|toolch\|developer"
cat > /tmp/x.tl <<'T'
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local dev = assert(sys.realpath("/var/db/xcode_select_link"))
local tmp = assert(sys.realpath("/tmp")) .. "/xw"
local _, _ = sys.mkdir(tmp, 448)
local app = dev:match("^(.*%.app)/") or dev
local function try(name: string, argv: {string}, extra: {string:string}, tmpdir: boolean)
  local started = Clock.monotonic_ns()
  local env: mut {string:string} = { PATH = "/usr/bin:/bin", HOME = tmp }
  for k, v in pairs(extra) do
    env[k] = v
  end
  local r, why = Child.run(argv, { cwd = tmp, stdout = "capture", stderr = "capture", stdin = "null", timeout_ns = Clock.seconds(40),
    policy = { grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" }, { path = app, letters = "rx" }, { path = tmp, letters = "rwc" } },
      setup = { set_env = env, tmp = tmpdir } } })
  print("== " .. name, (Clock.monotonic_ns() - started) // 1000000, "ms")
  if r == nil then
    print("no start: " .. tostring(why))
  else
    print(r.code, r.signal, r.timed_out, (r.stdout or ""):sub(1, 600), (r.stderr or ""):sub(1, 1500))
  end
end
for _, t in ipairs({ false, true }) do
  print("---- tmp", t)
  try("sh -> git shim", { "/bin/sh", "-c", "/usr/bin/git --version" }, {}, t)
  try("sh -> git shim again", { "/bin/sh", "-c", "/usr/bin/git --version" }, {}, t)
  try("sh -> python3", { "/bin/sh", "-c", "/usr/bin/python3 -c 'print(1)'" }, {}, t)
  try("sh -> git, DEVELOPER_DIR", { "/bin/sh", "-c", "/usr/bin/git --version" }, { DEVELOPER_DIR = dev }, t)
  try("sh -> git, DEV+SDKROOT", { "/bin/sh", "-c", "/usr/bin/git --version; /usr/bin/xcrun --find git; /usr/bin/make --version" }, { DEVELOPER_DIR = dev, SDKROOT = dev .. "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" }, t)
end
try("xcrun git", { "/usr/bin/xcrun", "git", "--version" }, {}, true)
try("xcrun verbose", { "/bin/sh", "-c", "xcrun --verbose --find git; ls -la $TMPDIR" }, {}, true)
try("cc", { "/bin/sh", "-c", "echo 'int main(void){return 0;}' > a.c; cc -o a a.c && echo built" }, {}, true)
T
"$D" --version; "$D" /tmp/x.tl
echo "--- denials"; /usr/bin/log show --last 3m --style compact --predicate 'eventMessage CONTAINS "Sandbox: "' | grep -E "xcrun|git|python3|xcodebuild|sh\(|make|cc|clang" | sed 's/.*Sandbox: //' | sort | uniq -c | sort -rn | head -80
