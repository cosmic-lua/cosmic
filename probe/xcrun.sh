D=$1; DEV=$(xcode-select -p); echo "dev $DEV"; ls -ld /var/db/xcode_select_link; env | grep -i "xcode\|sdk\|toolch\|developer"
cat > /tmp/x.tl <<'T'
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local dev = assert(sys.realpath("/var/db/xcode_select_link"))
local tmp = assert(sys.realpath("/tmp")) .. "/xw"
local _, _ = sys.mkdir(tmp, 448)
local app = dev:match("^(.*%.app)/") or dev
local clt = "/Library/Developer/CommandLineTools"
print("clt", sys.stat(clt) ~= nil, sys.stat("/Library/Preferences/com.apple.dt.Xcode.plist") ~= nil)
local PLIST <const> = "/Library/Preferences/com.apple.dt.Xcode.plist"
local function try(name: string, script: string, dir: string, extra: {string:string}, plist: boolean, tmpdir: boolean)
  local started = Clock.monotonic_ns()
  local env: mut {string:string} = { PATH = "/usr/bin:/bin", HOME = tmp }
  for k, v in pairs(extra) do
    env[k] = v
  end
  local grants: mut {Sandbox.Grant} = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
    { path = dir, letters = "rx" }, { path = tmp, letters = "rwc" } }
  if plist then grants[#grants + 1] = { path = PLIST, letters = "r" } end
  local r, why = Child.run({ "/bin/sh", "-c", script }, { cwd = tmp, stdout = "capture", stderr = "capture", stdin = "null",
    timeout_ns = Clock.seconds(40), policy = { grants = grants, setup = { set_env = env, tmp = tmpdir } } })
  print("== " .. name, (Clock.monotonic_ns() - started) // 1000000, "ms")
  if r == nil then
    print("no start: " .. tostring(why))
  else
    print(r.code, r.signal, r.timed_out, (r.stdout or ""):sub(1, 700), (r.stderr or ""):sub(1, 1500))
  end
end
local ALL <const> = "git --version; python3 -c 'print(1)'; xcrun --find git; xcrun git --version; make --version | head -1; echo 'int main(void){return 0;}' > a.c; cc -o a a.c && echo built; printf 'all:\\n\\t@cc -o b a.c && echo nested\\n' > Makefile; make; ls $TMPDIR"
try("dev only, plist, tmp", ALL, dev, {}, true, true)
try("dev only, plist, tmp, git", "git --version", dev, {}, true, true)
try("dev only, no plist, tmp, git", "git --version", dev, {}, false, true)
try("dev only, plist, tmp, SDKROOT, git", "git --version", dev, { SDKROOT = dev .. "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" }, true, true)
T
"$D" --version; "$D" /tmp/x.tl
echo "--- denials"; /usr/bin/log show --last 3m --style compact --predicate 'eventMessage CONTAINS "Sandbox: "' | grep -E "xcrun|git|python3|xcodebuild|sh\(|make|cc|clang" | sed 's/.*Sandbox: //' | sort | uniq -c | sort -rn | head -80
