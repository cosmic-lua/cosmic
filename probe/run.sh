set -eux
out=$PWD/o/probe; mkdir -p "$out"
git worktree add -q ../was origin/main
v=$(curl -fs https://use.cosmic.as/ | sed -n 's|.*src="/\([0-9a-f]*\)/app.js".*|\1|p' | head -1)
mkdir -p desktop/out/cosmic
base=https://use.cosmic.as/$v
curl -fs "$base/files.json" | tr ',{}' '\n\n\n' | sed -n 's|^"\(cosmic/[^"]*\)":.*|\1|p' | xargs -P 8 -I{} curl -fs --retry 3 -o desktop/out/{} "$base/{}"
curl -fs --retry 3 -o desktop/out/core.wasm "$base/core.wasm"
cp -r desktop/out ../was/desktop/out
node probe/serve.mjs ../was 8090 "$out/was.log" & node probe/serve.mjs . 8091 "$out/now.log" &
brew list xcodegen >/dev/null 2>&1 || HOMEBREW_NO_AUTO_UPDATE=1 brew install -q xcodegen
xcrun simctl list devices available | grep -i iphone | head -20
xcrun simctl list runtimes | grep -i ios
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false
name=$(xcrun simctl list devices available | grep -oE 'iPhone 17 Pro \(|iPhone 17 \(|iPhone 16 Pro \(' | head -1 | sed 's/ ($//')
id=$(xcrun simctl create trial "$name")
xcrun simctl bootstatus "$id" -b
xcrun simctl spawn "$id" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
(cd probe && xcodegen -q)
xcodebuild test -quiet -project probe/Probe.xcodeproj -scheme App -destination "id=$id" -resultBundlePath "$out/r.xcresult" CODE_SIGNING_ALLOWED=NO || true
xcrun xcresulttool export attachments --path "$out/r.xcresult" --output-path "$out/shots" || true
rm -rf "$out/r.xcresult"; set +x
# What it found goes in the log, as small pictures.
for f in was now; do echo "@@LOG $f"; grep -v scroll= "$out/$f.log"; echo @@SCROLL; grep -v 'bar=662' "$out/$f.log" | grep scroll= | head -60; done
python3 - "$out/shots" <<'P'
import json,sys,subprocess,base64,os
d=sys.argv[1]
for t in json.load(open(d+'/manifest.json')):
  for a in t['attachments']:
    if not a['suggestedHumanReadableName'].startswith('809'): continue
    f=d+'/'+a['exportedFileName'];o='/tmp/x.jpg'
    subprocess.run(['sips','-Z','900','-s','format','jpeg','-s','formatOptions','45',f,'--out',o],stdout=subprocess.DEVNULL)
    print('@@SHOT',a['suggestedHumanReadableName'],base64.b64encode(open(o,'rb').read()).decode())
P
