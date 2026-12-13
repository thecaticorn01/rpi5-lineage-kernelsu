#!/usr/bin/env bash
#
# Auto-update checker behind .github/workflows/kernel-autoupdate.yml.
#
# Each variant's kernel is built from three upstream inputs. When any of them
# changes (and has then been quiet for DEBOUNCE_MINUTES), this dispatches
# kernel.yml to rebuild and release ONLY the affected variant(s):
#
#   kernel   raspberry-vanilla/android_kernel_brcm_rpi, branch $UPSTREAM_BRANCH.
#            Shared by both variants, so a change rebuilds both.
#   source   The root solution's KERNEL-SIDE code: the newest commit on its
#            build branch that touches a path the build compiles into the kernel
#              BakaSU  Baka-SU/BakaSU   main    kernel/ uapi/
#              FinaSU  LyraVoid/FinaSU  master  kernel/ uapi/ userspace/nomount/kernel/src/
#            (kernel/include/uapi is a symlink to ../../uapi in both repos, and
#            FinaSU's NoMount VFS driver is compiled in from
#            userspace/nomount/kernel/src - see kernel/integrate-ksu.sh).
#            Commits that only touch the manager app, ksud, docs or CI do not
#            change the kernel, so they do not trigger a rebuild on their own.
#   manager  The root's release whose APK the build bundles - the same choice
#            addon/fetch-manager-apk.sh makes: the newest stable release with
#            an APK, else the newest release of any kind (pre-releases
#            included) with an APK. BakaSU currently only ships pre-releases.
#
# The dispatched build is pinned to exactly what was seen here: kernel_ref is
# the kernel commit and bakasu_ref / finasu_ref the root branch-tip commit, so
# the state recorded below is the state that gets built.
#
# Debounce ("wait, and restart the wait on every new change"): an input that
# differs from the recorded state only counts as ready once its newest commit /
# release is at least DEBOUNCE_MINUTES old. A newer change moves that timestamp
# forward, which restarts the wait - the upstream timestamp IS the timer, so
# there is no timer state to store. A variant is built once at least one of its
# inputs is ready and none of them is still inside its quiet window, so a burst
# of commits (or a release right after a commit) yields a single build.
#
# State: kernel/roots/<variant>.state holds the inputs of the variant's last
# dispatched build (kernel=, source=, manager=, plus built= for reference). A
# missing file or key counts as "changed", so a variant with no state is built
# once to establish it. Delete a state file to force one rebuild of that
# variant on the next poll. kernel/KERNEL_REV (the default for manual builds)
# is bumped whenever an automatic build uses a newer kernel.
#
# State advances when a build is DISPATCHED. If that build then fails, GitHub
# emails the failure: re-run it from the Actions tab (the run keeps its pinned
# inputs), or delete the variant's state file to have the next poll dispatch a
# fresh build.
#
# Environment:
#   GH_TOKEN          token for `gh` (GITHUB_TOKEN reads public repos fine)
#   UPSTREAM          kernel source repo   (default raspberry-vanilla/android_kernel_brcm_rpi)
#   UPSTREAM_BRANCH   kernel source branch (default android-17.0)
#   BAKASU_REPO / BAKASU_BRANCH / BAKASU_PATHS   (Baka-SU/BakaSU, main, "kernel uapi")
#   FINASU_REPO / FINASU_BRANCH / FINASU_PATHS   (LyraVoid/FinaSU, master,
#                                                 "kernel uapi userspace/nomount/kernel/src")
#   DEBOUNCE_MINUTES  quiet window, default 10
#   FORCE             "true" to skip the quiet window for changed inputs
#   GITHUB_REF_NAME   branch to commit to / dispatch kernel.yml on
#   WORKFLOW          workflow file to dispatch (default kernel.yml)
#   KERNEL_REV_FILE   default kernel/KERNEL_REV
#   STATE_DIR         default kernel/roots
#   GH                `gh` binary (override for tests), default "gh"
#   DRY_RUN           "1": write state files but only print the dispatch/commit
#
set -euo pipefail

UPSTREAM="${UPSTREAM:-raspberry-vanilla/android_kernel_brcm_rpi}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-android-17.0}"
BAKASU_REPO="${BAKASU_REPO:-Baka-SU/BakaSU}"
BAKASU_BRANCH="${BAKASU_BRANCH:-main}"
BAKASU_PATHS="${BAKASU_PATHS:-kernel uapi}"
FINASU_REPO="${FINASU_REPO:-LyraVoid/FinaSU}"
FINASU_BRANCH="${FINASU_BRANCH:-master}"
FINASU_PATHS="${FINASU_PATHS:-kernel uapi userspace/nomount/kernel/src}"
DEBOUNCE_MINUTES="${DEBOUNCE_MINUTES:-10}"
FORCE="${FORCE:-false}"
WORKFLOW="${WORKFLOW:-kernel.yml}"
GH="${GH:-gh}"
REF_NAME="${GITHUB_REF_NAME:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)}"
KERNEL_REV_FILE="${KERNEL_REV_FILE:-kernel/KERNEL_REV}"
STATE_DIR="${STATE_DIR:-kernel/roots}"

WINDOW=$(( DEBOUNCE_MINUTES * 60 ))
NOW=$(date -u +%s)
VARIANTS=(bakasu finasu)

declare -A NAME REPO BRANCH PATHS
NAME[bakasu]=BakaSU; REPO[bakasu]="$BAKASU_REPO"; BRANCH[bakasu]="$BAKASU_BRANCH"; PATHS[bakasu]="$BAKASU_PATHS"
NAME[finasu]=FinaSU; REPO[finasu]="$FINASU_REPO"; BRANCH[finasu]="$FINASU_BRANCH"; PATHS[finasu]="$FINASU_PATHS"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# `gh api ... --jq F`, printing the filtered result or NOTHING. On an HTTP error
# gh prints the error's JSON body to stdout (bypassing --jq) and exits non-zero;
# that must never be taken for data (it once got recorded as a release tag). So
# a failed call prints nothing, and any output containing "{" - which none of
# the filters here can produce - is dropped as well.
q() {
  local out
  out=$("$GH" api "$@" 2>/dev/null) || return 0
  case "$out" in *'{'*) return 0 ;; esac
  printf '%s' "$out"
}

# First non-comment, non-blank line of a file, whitespace stripped (KERNEL_REV).
read_state() {
  [ -f "$1" ] || return 0
  awk '!/^[[:space:]]*#/ && NF { gsub(/[[:space:]]/,""); print; exit }' "$1"
}

# Value of "key=value" in a state file, or "".
read_kv() {
  [ -f "$1" ] || return 0
  awk -v k="$2" '!/^[[:space:]]*#/ && index($0, "=") {
    key = substr($0, 1, index($0, "=") - 1); gsub(/[[:space:]]/, "", key)
    if (key == k) { v = substr($0, index($0, "=") + 1); gsub(/[[:space:]]/, "", v); print v; exit }
  }' "$1"
}

epoch() { date -u -d "$1" +%s 2>/dev/null || echo 0; }

# "ready" if changed from stored AND (forced OR quiet long enough).
# Echoes: ready | wait | unchanged | unknown
classify() {
  local cur="$1" stored="$2" date="$3"
  [ -n "$cur" ] || { echo unknown; return; }
  [ "$cur" != "$stored" ] || { echo unchanged; return; }
  [ "$FORCE" = true ] && { echo ready; return; }
  local ts; ts=$(date -u -d "$date" +%s 2>/dev/null) || { echo ready; return; }
  [ $(( NOW - ts )) -ge "$WINDOW" ] && echo ready || echo wait
}

# Kernel branch tip: "<sha>\t<committer-date>".
kernel_current() {
  q "repos/$UPSTREAM/commits/$UPSTREAM_BRANCH" --jq '[.sha, .commit.committer.date] | @tsv'
}

# Tip commit of a root repo's build branch (what the build gets pinned to).
branch_tip() {
  q "repos/$1/commits/$2" --jq '.sha'
}

# Newest commit on <branch> touching any of <paths>: "<sha>\t<committer-date>".
# Prints nothing if any of the queries fails, so a transient API error can never
# look like "no change" or like a bogus change. A path with no commits at all
# (e.g. removed upstream) is skipped.
source_current() {
  local repo=$1 branch=$2; shift 2
  local p out sha date ts best="" best_date="" best_ts=-1
  for p in "$@"; do
    out=$(q "repos/$repo/commits?sha=$branch&path=$p&per_page=1" \
            --jq 'if length == 0 then "none" else (.[0] | [.sha, .commit.committer.date] | @tsv) end')
    [ -n "$out" ] || return 0
    [ "$out" = none ] && continue
    IFS=$'\t' read -r sha date <<<"$out"
    ts=$(epoch "$date")
    if [ "$ts" -gt "$best_ts" ]; then best_ts=$ts; best=$sha; best_date=$date; fi
  done
  if [ -n "$best" ]; then printf '%s\t%s' "$best" "$best_date"; fi
}

# Manager release that addon/fetch-manager-apk.sh would bundle:
# "<tag>\t<published_at>", or "" if none. Uses the releases LIST, not
# /releases/latest, which 404s for a repo that only publishes pre-releases.
root_current() {
  q "repos/$1/releases?per_page=30" --jq '
    def hasapk: any(.assets[]?; (.name|ascii_downcase|endswith(".apk")));
    ( [ .[] | select(.draft|not) | select(.prerelease|not) ][0] ) as $stable
    | ( if ($stable != null and ($stable|hasapk)) then $stable
        else ( [ .[] | select(.draft|not) | select(hasapk) ][0] ) end )
    | if . == null then empty else [.tag_name, (.published_at // .created_at)] | @tsv end'
}

short() { [ -n "$1" ] && printf '%s' "${1:0:${2:-12}}" || printf '<none>'; }

# ---------------------------------------------------------------------------
# Gather upstream state and decide per variant.
# ---------------------------------------------------------------------------
pinned_kernel="$(read_state "$KERNEL_REV_FILE")"
[ -n "$pinned_kernel" ] || { echo "::error::no SHA in $KERNEL_REV_FILE"; exit 1; }

k_sha=""; k_date=""
IFS=$'\t' read -r k_sha k_date < <(kernel_current) || true
echo "kernel : $UPSTREAM@$UPSTREAM_BRANCH tip=$(short "$k_sha") (${k_date:-query failed}), KERNEL_REV=$(short "$pinned_kernel")"

declare -A TIP SRC SRC_DATE MGR MGR_DATE CK CS CM DECISION FRESH
summary=()
for v in "${VARIANTS[@]}"; do
  f="$STATE_DIR/$v.state"
  s=""; sd=""; m=""; md=""
  TIP[$v]="$(branch_tip "${REPO[$v]}" "${BRANCH[$v]}")"
  # shellcheck disable=SC2086 # PATHS is a space-separated list on purpose
  IFS=$'\t' read -r s sd < <(source_current "${REPO[$v]}" "${BRANCH[$v]}" ${PATHS[$v]}) || true
  IFS=$'\t' read -r m md < <(root_current "${REPO[$v]}") || true
  SRC[$v]=$s; SRC_DATE[$v]=$sd; MGR[$v]=$m; MGR_DATE[$v]=$md

  st_k="$(read_kv "$f" kernel)"; st_s="$(read_kv "$f" source)"; st_m="$(read_kv "$f" manager)"
  [ -f "$f" ] && FRESH[$v]=false || FRESH[$v]=true
  CK[$v]="$(classify "$k_sha" "$st_k" "$k_date")"
  CS[$v]="$(classify "$s" "$st_s" "$sd")"
  CM[$v]="$(classify "$m" "$st_m" "$md")"
  # The build is pinned to the branch tip; without it, don't build this round.
  [ -n "${TIP[$v]}" ] || CS[$v]=unknown

  states=" ${CK[$v]} ${CS[$v]} ${CM[$v]} "
  case "$states" in
    *" unknown "*) DECISION[$v]="skip" ;;
    *" wait "*)    DECISION[$v]="wait" ;;
    *" ready "*)   DECISION[$v]="build" ;;
    *)             DECISION[$v]="unchanged" ;;
  esac

  note=""; if ${FRESH[$v]}; then note=" (no state recorded yet -> one build to establish it)"; fi
  echo "${v} : ${DECISION[$v]}${note}"
  printf '  kernel  %-9s built=%s now=%s\n' "${CK[$v]}" "$(short "$st_k")" "$(short "$k_sha")"
  printf '  source  %-9s built=%s now=%s (%s) [%s@%s: %s]\n' "${CS[$v]}" "$(short "$st_s")" \
    "$(short "$s")" "${sd:-query failed}" "${REPO[$v]}" "${BRANCH[$v]}" "${PATHS[$v]}"
  printf '  manager %-9s built=%s now=%s (%s)\n' "${CM[$v]}" "${st_m:-<none>}" "${m:-?}" "${md:-no APK release found / query failed}"
  printf '  tip     %s\n' "$(short "${TIP[$v]}")"
  summary+=("| ${NAME[$v]} | ${DECISION[$v]} | ${CK[$v]} | ${CS[$v]} \`$(short "$s" 8)\` | ${CM[$v]} \`${m:-?}\` |")
done

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Kernel auto-update"
    echo "Kernel tip \`$(short "$k_sha")\` (${k_date:-query failed}); quiet window ${DEBOUNCE_MINUTES} min; force=${FORCE}"
    echo
    echo "| Variant | Decision | Kernel | Source (kernel-side) | Manager |"
    echo "|---|---|---|---|---|"
    printf '%s\n' "${summary[@]}"
  } >> "$GITHUB_STEP_SUMMARY"
fi

# Seconds until an input dated <date> has been quiet for the whole window.
remaining() { local ts; ts=$(epoch "$1"); echo $(( WINDOW - (NOW - ts) )); }

# For a waiting variant, the time until ALL its waiting inputs are quiet; over
# all waiting variants, the soonest. Printed as NEXT_CHECK_IN=<seconds> so the
# workflow can re-check within the same run instead of leaving it to the next
# scheduled poll (GitHub fires those far less often than the cron asks).
next_check=""
for v in "${VARIANTS[@]}"; do
  case "${DECISION[$v]}" in
    wait)
      echo "waiting: $v changed < ${DEBOUNCE_MINUTES} min ago; a newer change restarts the wait."
      w=0
      [ "${CK[$v]}" = wait ] && { r=$(remaining "$k_date");          [ "$r" -gt "$w" ] && w=$r; }
      [ "${CS[$v]}" = wait ] && { r=$(remaining "${SRC_DATE[$v]}");  [ "$r" -gt "$w" ] && w=$r; }
      [ "${CM[$v]}" = wait ] && { r=$(remaining "${MGR_DATE[$v]}");  [ "$r" -gt "$w" ] && w=$r; }
      if [ -z "$next_check" ] || [ "$w" -lt "$next_check" ]; then next_check=$w; fi
      ;;
    skip) echo "::warning::$v: an upstream query failed or found no manager APK release; skipping it this poll." ;;
  esac
done
[ -n "$next_check" ] && echo "NEXT_CHECK_IN=$(( next_check + 30 ))"

build=()
for v in "${VARIANTS[@]}"; do [ "${DECISION[$v]}" = build ] && build+=("$v"); done
true  # keep set -e happy after the && shorthand

if [ "${#build[@]}" -eq 0 ]; then
  echo "RESULT : dispatch_root=none"
  echo "Nothing to do."
  exit 0
fi

# ---------------------------------------------------------------------------
# Record the state of what is about to be built.
# ---------------------------------------------------------------------------
changed_files=()
reasons=()
mkdir -p "$STATE_DIR"
for v in "${build[@]}"; do
  f="$STATE_DIR/$v.state"
  cat > "$f" <<EOF
# Inputs of the last automatic ${NAME[$v]} kernel build. Written by
# kernel/autoupdate.sh (.github/workflows/kernel-autoupdate.yml) when it
# dispatches a ${NAME[$v]} build; the ${NAME[$v]} kernel is rebuilt when any of
# these changes upstream:
#   kernel  = ${UPSTREAM}@${UPSTREAM_BRANCH} tip
#   source  = newest ${REPO[$v]}@${BRANCH[$v]} commit touching: ${PATHS[$v]}
#   manager = ${REPO[$v]} release whose APK is bundled
#   built   = ${REPO[$v]} commit the kernel was built from (for reference)
# Delete this file to force one rebuild of the ${NAME[$v]} kernel.
kernel=${k_sha}
source=${SRC[$v]}
manager=${MGR[$v]}
built=${TIP[$v]}
EOF
  changed_files+=("$f")
  r=()
  if ${FRESH[$v]}; then r+=("first tracked build")
  else
    [ "${CK[$v]}" = ready ] && r+=("kernel ${k_sha:0:12}")
    [ "${CS[$v]}" = ready ] && r+=("source ${SRC[$v]:0:8}")
    [ "${CM[$v]}" = ready ] && r+=("manager ${MGR[$v]}")
  fi
  reasons+=("$v (${r[*]})")
done

if [ "$k_sha" != "$pinned_kernel" ]; then
  ver="$("$GH" api "repos/$UPSTREAM/contents/Makefile?ref=$k_sha" \
           -H 'Accept: application/vnd.github.raw' 2>/dev/null \
         | awk -F' *= *' '/^VERSION/{v=$2} /^PATCHLEVEL/{p=$2} /^SUBLEVEL/{s=$2} END{print v"."p"."s}' \
         || true)"
  case "$ver" in [0-9]*.[0-9]*.[0-9]*) ;; *) ver="unknown" ;; esac
  cat > "$KERNEL_REV_FILE" <<EOF
# Pinned raspberry-vanilla/android_kernel_brcm_rpi commit to build the kernel from
# (branch ${UPSTREAM_BRANCH}). This is the single source of truth for the kernel version;
# the build reads the 40-char SHA below and ignores the comment lines.
#
# .github/workflows/kernel-autoupdate.yml bumps this automatically when upstream
# publishes a newer kernel. To pin by hand, replace the SHA (and update the
# version note) and either run the Kernel workflow or push this change.
#
# Linux ${ver}
${k_sha}
EOF
  changed_files+=("$KERNEL_REV_FILE")
  echo "kernel : KERNEL_REV -> ${k_sha:0:12} (Linux ${ver})"
fi

if [ "${#build[@]}" -eq 2 ]; then dispatch_root=both; else dispatch_root="${build[0]}"; fi
args=(-f root="$dispatch_root" -f kernel_ref="$k_sha" -f release=true)
for v in "${build[@]}"; do args+=(-f "${v}_ref=${TIP[$v]}"); done

MSG="auto: build ${reasons[*]}"
echo "RESULT : dispatch_root=$dispatch_root kernel_ref=${k_sha:0:12} $(for v in "${build[@]}"; do printf '%s_ref=%s ' "$v" "${TIP[$v]:0:12}"; done)files=[${changed_files[*]}]"

if [ "${DRY_RUN:-}" = 1 ]; then
  echo "DRYRUN run   : $WORKFLOW --ref $REF_NAME ${args[*]}"
  echo "DRYRUN commit: $MSG"
  echo "DRYRUN add   : ${changed_files[*]}"
  exit 0
fi

# ---------------------------------------------------------------------------
# Dispatch first, then record. If the dispatch fails nothing is recorded and
# the next poll tries again; if recording fails after a dispatch, the worst
# case is one duplicate build on the next poll.
# ---------------------------------------------------------------------------
"$GH" workflow run "$WORKFLOW" --ref "$REF_NAME" "${args[@]}"
echo "Dispatched $WORKFLOW (release): ${args[*]}"

git config user.name  "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add -- "${changed_files[@]}"
git commit -q -m "$MSG"
for attempt in 1 2 3 4; do
  if git push -q origin "HEAD:$REF_NAME"; then echo "Recorded: $MSG"; exit 0; fi
  echo "push rejected (attempt $attempt); rebasing on the latest $REF_NAME"
  sleep $(( attempt * 5 ))
  git pull -q --rebase origin "$REF_NAME" || true
done
echo "::error::could not record the new state; the next poll may dispatch this build again"
exit 1
