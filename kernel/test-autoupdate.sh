#!/usr/bin/env bash
#
# Off-device test of kernel/autoupdate.sh. A mock `gh` serves canned GitHub API
# JSON per endpoint and runs the script's REAL --jq filters against it; an
# endpoint with no canned file answers like real `gh` does on a 404 (JSON error
# body on stdout, non-zero exit), so the error handling is exercised too.
# Runs with DRY_RUN=1: state files are written, nothing is committed/dispatched.
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/autoupdate.sh"
command -v jq >/dev/null || { echo "jq required" >&2; exit 1; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
M="$T/mock"; D="$T/data"
mkdir -p "$T/bin" "$M" "$D"
fail(){ echo "FAIL: $*" >&2; [ -n "${out:-}" ] && printf '%s\n' "--- output ---" "$out" >&2; exit 1; }

ts(){ date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ; }
OLDER="$(ts '-3 hours')"; OLD="$(ts '-60 min')"; MID="$(ts '-30 min')"; RECENT="$(ts '-2 min')"
h(){ printf '%040d' "$1" | tr 0 "$2"; }   # fake 40-char sha: h <n> <char>
PIN=$(h 0 1); NEWK=$(h 0 2)
BTIP=$(h 0 a); BK1=$(h 0 b); BU1=$(h 0 c); BK2=$(h 0 d)
FTIP=$(h 0 e); FK1=$(h 0 f); FU1=$(h 0 3); FN1=$(h 0 4); FN2=$(h 0 5); FK2=$(h 0 6)

cat > "$T/bin/gh" <<'MOCK'
#!/usr/bin/env bash
[ "$1" = api ] || { echo "gh $*" >> "$MOCK_DIR/calls"; exit 0; }
ep="$2"; shift 2; filter=""
while [ $# -gt 0 ]; do case "$1" in --jq) filter="$2"; shift 2;; *) shift;; esac; done
case "$ep" in *contents/Makefile*) printf 'VERSION = 6\nPATCHLEVEL = 18\nSUBLEVEL = 70\n'; exit 0 ;; esac
src="$MOCK_DIR/$(printf '%s' "$ep" | tr -c 'A-Za-z0-9' '_')"
if [ ! -f "$src" ]; then
  echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest","status":"404"}'
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
if [ -n "$filter" ]; then jq -r "$filter" < "$src"; else cat "$src"; fi
MOCK
chmod +x "$T/bin/gh"

mk(){ printf '%s\n' "$2" > "$M/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"; }
rmk(){ rm -f "$M/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"; }
commit(){ printf '{"sha":"%s","commit":{"committer":{"date":"%s"},"message":"x {y}"}}' "$1" "$2"; }
K=repos/raspberry-vanilla/android_kernel_brcm_rpi; B=repos/Baka-SU/BakaSU; F=repos/LyraVoid/FinaSU
ktip(){ mk "$K/commits/android-17.0" "$(commit "$1" "$2")"; }
path(){ mk "$1/commits?sha=$2&path=$3&per_page=1" "[$(commit "$4" "$5")]"; }   # repo branch path sha date
tip(){  mk "$1/commits/$2" "$(commit "$3" "$OLD")"; }
bk_releases(){ mk "$B/releases?per_page=30" "$1"; }
fn_releases(){ mk "$F/releases?per_page=30" "$1"; }

world(){ # the baseline upstream: everything settled long ago
  rm -f "$M"/*
  ktip "$PIN" "$OLDER"
  tip "$B" main "$BTIP";   path "$B" main kernel "$BK1" "$OLD"; path "$B" main uapi "$BU1" "$OLDER"
  tip "$F" master "$FTIP"; path "$F" master kernel "$FK1" "$OLD"; path "$F" master uapi "$FU1" "$OLDER"
  path "$F" master userspace/nomount/kernel/src "$FN1" "$OLDER"
  # BakaSU publishes ONLY pre-releases (/releases/latest 404s upstream); the
  # newest one with an APK must be picked. A newer one without an APK is ignored.
  bk_releases "[{\"tag_name\":\"v4.2.0-rc4\",\"draft\":false,\"prerelease\":true,\"published_at\":\"$OLD\",\"assets\":[{\"name\":\"notes.txt\"}]},
   {\"tag_name\":\"v4.2.0-rc3\",\"draft\":false,\"prerelease\":true,\"published_at\":\"$OLDER\",\"assets\":[{\"name\":\"BakaSU-arm64.apk\"}]},
   {\"tag_name\":\"v4.1.0\",\"draft\":false,\"prerelease\":true,\"published_at\":\"$OLDER\",\"assets\":[{\"name\":\"BakaSU.apk\"}]}]"
  fn_releases "[{\"tag_name\":\"v2.0.3-beta\",\"draft\":false,\"prerelease\":true,\"published_at\":\"$OLD\",\"assets\":[{\"name\":\"FinaSU.apk\"}]},
   {\"tag_name\":\"v2.0.2\",\"draft\":false,\"prerelease\":false,\"published_at\":\"$OLDER\",\"assets\":[{\"name\":\"FinaSU.apk\"}]}]"
}

run(){ # [VAR=val ...] -> output of autoupdate.sh in $out
  out="$(cd "$T" && env MOCK_DIR="$M" GH="$T/bin/gh" DRY_RUN=1 FORCE=false GITHUB_REF_NAME=testbranch \
    KERNEL_REV_FILE="$D/KERNEL_REV" STATE_DIR="$D/roots" "$@" bash "$SCRIPT" 2>&1)" \
    || fail "autoupdate.sh exited non-zero"
  printf '%s\n' "$out" | sed -n 's/^\(RESULT\|DRYRUN run\)/  &/p'
}
kv(){ awk -F= -v k="$2" '$1==k{print $2; exit}' "$D/roots/$1.state"; }
has(){ case "$out" in *"$1"*) ;; *) fail "expected output to contain: $1" ;; esac; }
hasnt(){ case "$out" in *"$1"*) fail "output must not contain: $1" ;; esac; }
snap(){ (cd "$D" && find . -type f -exec sha256sum {} + | sort); }
clean_state(){ grep -rqE '[{}]|message|Not Found' "$D" && fail "a JSON error body leaked into state"; true; }

rm -rf "$D"; mkdir -p "$D"; printf '# c\n# Linux 6.18.66\n%s\n' "$PIN" > "$D/KERNEL_REV"

echo "== 1) no state yet -> build BOTH once, pinned to exactly what was seen =="
world; run
has 'dispatch_root=both'
has "-f kernel_ref=$PIN"; has "-f bakasu_ref=$BTIP"; has "-f finasu_ref=$FTIP"
[ "$(kv bakasu source)" = "$BK1" ]        || fail "bakasu source should be newest path commit (kernel/)"
[ "$(kv bakasu manager)" = v4.2.0-rc3 ]   || fail "bakasu manager: newest PRE-release with an APK"
[ "$(kv finasu manager)" = v2.0.2 ]       || fail "finasu manager: newest STABLE release with an APK"
[ "$(kv finasu source)" = "$FK1" ]        || fail "finasu source should be newest path commit"
[ "$(kv finasu built)" = "$FTIP" ]        || fail "finasu built should be the branch tip"
[ "$(kv bakasu kernel)" = "$PIN" ]        || fail "kernel recorded"
grep -q "$PIN" "$D/KERNEL_REV" && grep -q '6.18.66' "$D/KERNEL_REV" || fail "KERNEL_REV must be untouched"
hasnt "$D/KERNEL_REV"; clean_state
echo "PASS"

echo; echo "== 2) nothing moved -> nothing to do, no file touched =="
before="$(snap)"; run
has 'dispatch_root=none'; has 'Nothing to do.'; hasnt 'NEXT_CHECK_IN'
[ "$(snap)" = "$before" ] || fail "state changed although nothing moved"
echo "PASS"

echo; echo "== 3) FinaSU NoMount (compiled-in) source moved -> rebuild finasu only =="
path "$F" master userspace/nomount/kernel/src "$FN2" "$MID"; run
has 'dispatch_root=finasu'; has "-f finasu_ref=$FTIP"; hasnt 'bakasu_ref'
[ "$(kv finasu source)" = "$FN2" ] || fail "finasu source not advanced to the NoMount commit"
[ "$(kv bakasu source)" = "$BK1" ] || fail "bakasu state must be untouched"
has 'auto: build finasu (source 55555555)'
echo "PASS"

echo; echo "== 4) FinaSU kernel/ commit 2 min ago -> wait (debounce); FORCE -> build =="
path "$F" master kernel "$FK2" "$RECENT"; before="$(snap)"; run
has 'finasu : wait'; has 'dispatch_root=none'
[ "$(snap)" = "$before" ] || fail "must not record anything while waiting"
# 10 min window, change 2 min old -> re-check in ~8 min (+30 s margin)
n="$(printf '%s\n' "$out" | sed -n 's/^NEXT_CHECK_IN=//p')"
[ -n "$n" ] && [ "$n" -ge 470 ] && [ "$n" -le 540 ] || fail "NEXT_CHECK_IN='$n', expected ~510"
run FORCE=true
has 'dispatch_root=finasu'; [ "$(kv finasu source)" = "$FK2" ] || fail "forced build not recorded"
echo "PASS"

echo; echo "== 5) new BakaSU pre-release with an APK -> rebuild bakasu only =="
bk_releases "[{\"tag_name\":\"v4.2.0\",\"draft\":true,\"prerelease\":false,\"published_at\":\"$MID\",\"assets\":[{\"name\":\"BakaSU.apk\"}]},
 {\"tag_name\":\"v4.2.0-rc5\",\"draft\":false,\"prerelease\":true,\"published_at\":\"$MID\",\"assets\":[{\"name\":\"BakaSU-arm64.APK\"}]}]"
run
has 'dispatch_root=bakasu'; has "-f bakasu_ref=$BTIP"; hasnt 'finasu_ref'
[ "$(kv bakasu manager)" = v4.2.0-rc5 ] || fail "bakasu manager not advanced (draft must be ignored)"
has 'manager v4.2.0-rc5'
echo "PASS"

echo; echo "== 6) a manager-app-only commit (no compiled path touched) -> no rebuild =="
tip "$F" master "$(h 0 7)"; run   # branch tip moved, kernel-side paths did not
has 'dispatch_root=none'
echo "PASS"

echo; echo "== 7) kernel moved while FinaSU is mid-burst -> bakasu now, finasu after its quiet window =="
ktip "$NEWK" "$OLD"; path "$F" master kernel "$FK1" "$RECENT"
run
has 'dispatch_root=bakasu'; has "-f kernel_ref=$NEWK"; has 'finasu : wait'; has 'NEXT_CHECK_IN='
grep -q "$NEWK" "$D/KERNEL_REV" && grep -q 'Linux 6.18.70' "$D/KERNEL_REV" || fail "KERNEL_REV not bumped"
[ "$(kv bakasu kernel)" = "$NEWK" ] || fail "bakasu kernel not recorded"
[ "$(kv finasu kernel)" = "$PIN" ]  || fail "finasu must still record the old kernel"
path "$F" master kernel "$FK1" "$MID"; run      # FinaSU went quiet
has 'dispatch_root=finasu'; has "-f kernel_ref=$NEWK"
[ "$(kv finasu kernel)" = "$NEWK" ] || fail "finasu did not pick up the new kernel"
echo "PASS"

echo; echo "== 8) API failures -> skip that variant, never record an error body =="
before="$(snap)"
rmk "$F/commits?sha=master&path=uapi&per_page=1"; path "$B" main kernel "$BK2" "$MID"
run
has 'finasu : skip'; has 'dispatch_root=bakasu'
[ "$(kv finasu source)" = "$FK1" ] || fail "finasu state must be untouched on query failure"
clean_state
world; ktip "$NEWK" "$OLD"; rmk "$K/commits/android-17.0"; before="$(snap)"; run
has 'dispatch_root=none'; [ "$(snap)" = "$before" ] || fail "kernel query failure must change nothing"
rmk "$B/releases?per_page=30"; run; has 'bakasu : skip'
clean_state
echo "PASS"

echo; echo "ALL AUTOUPDATE TESTS PASSED"
