#!/usr/bin/env bash
#
# Off-device test of kernel/autoupdate.sh. A mock `gh` serves canned GitHub JSON
# and runs the script's REAL --jq filters against it, so the release-selection
# logic (which must mirror addon/fetch-manager-apk.sh, including BakaSU's
# all-pre-release case) and the multi-source decision logic are both covered.
# Runs with DRY_RUN=1, so no commits or dispatches actually happen.
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/autoupdate.sh"
command -v jq >/dev/null || { echo "jq required" >&2; exit 1; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/json" "$T/data/roots"
fail(){ echo "FAIL: $*" >&2; exit 1; }

PIN=1111111111111111111111111111111111111111
NEWK=2222222222222222222222222222222222222222
OLD="$(date -u -d '-30 min' +%Y-%m-%dT%H:%M:%SZ)"

cat > "$T/json/commit.json" <<J
{"sha":"@SHA@","commit":{"committer":{"date":"$OLD"}}}
J
# BakaSU publishes ONLY pre-releases -> /releases/latest 404s upstream; the
# selector must still pick the newest pre-release that has an APK.
cat > "$T/json/bakasu.json" <<J
[{"tag_name":"v4.2.0-rc3","draft":false,"prerelease":true,"published_at":"$OLD","assets":[{"name":"BakaSU-arm64.apk"}]},
 {"tag_name":"v4.1.0","draft":false,"prerelease":true,"published_at":"$OLD","assets":[{"name":"BakaSU.apk"}]}]
J
cat > "$T/json/finasu.json" <<J
[{"tag_name":"v2.0.2","draft":false,"prerelease":false,"published_at":"$OLD","assets":[{"name":"FinaSU.apk"}]}]
J
printf 'VERSION = 6\nPATCHLEVEL = 18\nSUBLEVEL = 66\n' > "$T/json/Makefile"

# Mock gh: apply the script's own --jq filter to the canned JSON for the endpoint.
cat > "$T/bin/gh" <<MOCK
#!/usr/bin/env bash
[ "\$1" = api ] || exit 0
ep="\$2"; shift 2
filter=""
while [ \$# -gt 0 ]; do case "\$1" in --jq) filter="\$2"; shift 2;; *) shift;; esac; done
case "\$ep" in
  *contents/Makefile*) cat "$T/json/Makefile"; exit 0 ;;
  *commits/*)                 src="$T/json/commit.json" ;;
  *Baka-SU/BakaSU/releases*)  src="$T/json/bakasu.json" ;;
  *LyraVoid/FinaSU/releases*) src="$T/json/finasu.json" ;;
  *) exit 0 ;;
esac
if [ -n "\$filter" ]; then jq -r "\$filter" < "\$src"; else cat "\$src"; fi
MOCK
chmod +x "$T/bin/gh"

run(){ # <kernel-sha-in-upstream> ; prints autoupdate.sh output
  sed "s/@SHA@/$1/" > "$T/json/commit.json" <<<"$(printf '{"sha":"@SHA@","commit":{"committer":{"date":"%s"}}}' "$OLD")"
  GH="$T/bin/gh" DRY_RUN=1 FORCE=false GITHUB_REF_NAME=testbranch \
  KERNEL_REV_FILE="$T/data/KERNEL_REV" \
  BAKASU_TAG_FILE="$T/data/roots/bakasu.tag" FINASU_TAG_FILE="$T/data/roots/finasu.tag" \
  bash "$SCRIPT" 2>&1
}
seed_state(){ printf '# c\n%s\n' "$PIN" > "$T/data/KERNEL_REV"
  printf '%s\n' "$1" > "$T/data/roots/bakasu.tag"; printf '%s\n' "$2" > "$T/data/roots/finasu.tag"; }
tagval(){ awk '!/^#/&&NF{print;exit}' "$1"; }

echo "== 1) both roots unseeded, kernel unchanged -> seed correct tags, NO rebuild =="
seed_state '# unseeded' '# unseeded'
out="$(run "$PIN")"; echo "$out" | sed -n 's/^RESULT/  RESULT/p'
echo "$out" | grep -q 'dispatch_root=none' || fail "seed-only must not dispatch"
bk="$(tagval "$T/data/roots/bakasu.tag")"; fn="$(tagval "$T/data/roots/finasu.tag")"
case "$bk$fn" in *'{'*|*message*|*Not*Found*) fail "seed leaked a JSON error body: bakasu='$bk'";; esac
[ "$bk" = v4.2.0-rc3 ] || fail "bakasu seeded '$bk', expected v4.2.0-rc3 (newest pre-release w/ APK)"
[ "$fn" = v2.0.2 ]     || fail "finasu seeded '$fn', expected v2.0.2"
echo "PASS: seeded bakasu=$bk finasu=$fn, no rebuild"

echo; echo "== 2) BakaSU moved (stored old) -> rebuild bakasu only, advance its tag =="
seed_state 'v4.1.0' 'v2.0.2'
out="$(run "$PIN")"; echo "$out" | sed -n 's/^RESULT/  RESULT/p'
echo "$out" | grep -q 'dispatch_root=bakasu' || fail "expected dispatch_root=bakasu"
[ "$(tagval "$T/data/roots/bakasu.tag")" = v4.2.0-rc3 ] || fail "bakasu tag not advanced"
[ "$(tagval "$T/data/roots/finasu.tag")" = v2.0.2 ] || fail "finasu tag should be untouched"
echo "PASS: bakasu-only rebuild"

echo; echo "== 3) kernel moved -> rebuild BOTH =="
seed_state 'v4.2.0-rc3' 'v2.0.2'
out="$(run "$NEWK")"; echo "$out" | sed -n 's/^RESULT/  RESULT/p'
echo "$out" | grep -q 'dispatch_root=both' || fail "expected dispatch_root=both"
echo "$out" | grep -q "kernel_ref=${NEWK:0:12}" || fail "kernel_ref not the new sha"
echo "PASS: kernel change rebuilds both"

echo; echo "ALL AUTOUPDATE TESTS PASSED"
