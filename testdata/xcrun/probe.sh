# temporary: records on GitHub's Mac
X=/Applications/Xcode.app/Contents/Developer
show() {
  echo "== $1"; ls -ld /var/db/xcode_select_link /Applications/Xcode.app /Library/Developer/CommandLineTools
  xcode-select -p; echo "status $?"; xcrun --find git; xcrun --find cc; xcrun --show-sdk-path
}
rec() { show "$1"; bin/cosmic internal/build/write_xcrun_cases.tl "$1" || echo "RECORD FAILED $1"; }
rec "Xcode chosen by xcode-select"
sudo xcode-select -s /Library/Developer/CommandLineTools
rec "Command Line Tools chosen, Xcode installed"
sudo xcode-select -r
rec "nothing chosen, Xcode and Command Line Tools installed"
sudo ln -s /nowhere /var/db/xcode_select_link; show "dangling link"
sudo rm /var/db/xcode_select_link
sudo mv /Applications/Xcode.app /Applications/Xcode-aside.app
rec "nothing chosen, Command Line Tools installed"
sudo mkdir -p $X; show "empty Xcode.app developer dir"
sudo mkdir -p $X/usr/bin; show "usr/bin"
sudo mkdir -p $X/usr/lib; show "usr/lib"
sudo touch $X/usr/lib/libxcrun.dylib; show "touched libxcrun"
for f in xcrun xcodebuild git make; do sudo touch $X/usr/bin/$f; sudo chmod 755 $X/usr/bin/$f; show "touched $f"; done
sudo mkdir -p /nowhere2 /tmp/empty; sudo ln -s /tmp/empty /var/db/xcode_select_link; show "link to an empty directory"; sudo rm /var/db/xcode_select_link
sudo rm -rf /Applications/Xcode.app
sudo mv /Applications/Xcode-aside.app /Applications/Xcode.app
sudo mv /Library/Developer/CommandLineTools /Library/Developer/CLT-aside
show "nothing chosen, Xcode only"
sudo mv /Library/Developer/CLT-aside /Library/Developer/CommandLineTools
echo "== CASES BEGIN"; cat testdata/xcrun/cases.json; echo "== CASES END"
