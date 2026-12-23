set -eu
tool=$COSMIC_ROOT_TOOL
proof=$(mktemp -d)
export XDG_CACHE_HOME="$proof/cache" COSMIC_PORTABLE_CACHE="$proof/cache/cores" COSMIC_TEST_SANDBOX=0 COSMIC_VERDICT_CACHE=0
mkdir -m 0700 "$proof/b"; cp "$COSMIC_BUILD_CACHE" "$proof/b/cache.db"; export COSMIC_BUILD_CACHE="$proof/b/cache.db"
id; stat -c '%A %U %n' "$tool" "$(dirname "$tool")" "$(dirname "$(dirname "$tool")")" /tmp
f=cmd/cosmic/sandbox_nest_tool_test.tl
end=$(( $(date +%s) + 240 ))
i=0
while [ "$(date +%s)" -lt "$end" ]; do
  i=$((i+1))
  if [ $((i % 2)) = 0 ]; then (timeout 3 sh -c 'while :; do :; done' & timeout 3 sh -c 'while :; do :; done' & timeout 3 sh -c 'while :; do :; done' & timeout 3 sh -c 'while :; do :; done' &) ; fi
  "$tool" test --all "$f" > "$proof/out" 2>&1 || true
  grep -E 'FAIL|SKIP' "$proof/out" | cut -c1-330 >> "$proof/all" || true
done
echo "rounds $i"; sort "$proof/all" | uniq -c
