#!/usr/bin/env bash
#
# Multi-source auto-update checker for the Kernel workflow.
#
# Watches three upstreams and, once a changed one has been quiet for
# DEBOUNCE_MINUTES, bumps the pinned state and dispatches kernel.yml to rebuild
# and release ONLY the affected variant(s):
#
#   * kernel source  raspberry-vanilla/android_kernel_brcm_rpi (branch
#                    $UPSTREAM_BRANCH)              -> rebuilds BOTH variants
#   * BakaSU manager Baka-SU/BakaSU latest release  -> rebuilds bakasu only
#   * FinaSU manager LyraVoid/FinaSU latest release -> rebuilds finasu only
#
# Debounce (the "wait, and reset the timer on every new change" from the
# request): each poll reads the current upstream id and its timestamp, and only
# acts once that id is at least DEBOUNCE_MINUTES old, i.e. the source has been
# quiet for that long. A fresh change during the window moves the timestamp
# forward, so the clock effectively restarts and a burst yields a single
# rebuild. This is stateless per source - no timer to store; the upstream
# timestamp IS the timer. Each source is debounced independently.
#
# State (the "last built" markers this compares against) lives in:
#   kernel/KERNEL_REV        - pinned kernel commit (40-char SHA)
#   kernel/roots/bakasu.tag  - last-built BakaSU release tag
#   kernel/roots/finasu.tag  - last-built FinaSU release tag
# An empty root tag file is "unseeded": the first poll records the current
# release WITHOUT rebuilding (there is no "previous" to compare), then rebuilds
# on later releases. The manager tag tracked here is exactly the one the build's
# addon/fetch-manager-apk.sh would bundle: the latest *stable* release's APK,
# else the newest release of any kind (pre-releases included) that has an APK.
#
# The variant's root tag is also advanced whenever that variant is rebuilt for
# any reason (e.g. a kernel bump). That "consumes" any manager release that
# happened in the meantime - it is already in the fresh build - so we don't
# redundantly rebuild it again on the next poll, while still catching any
# release that lands afterwards.
#
# Environment:
#   GH_TOKEN          token for `gh api` (public repos read fine in Actions)
#   UPSTREAM          kernel source repo (default raspberry-vanilla/...)
#   UPSTREAM_BRANCH   kernel source branch (default android-17.0)
#   BAKASU_REPO       default Baka-SU/BakaSU
#   FINASU_REPO       default LyraVoid/FinaSU
#   DEBOUNCE_MINUTES  quiet window, default 10
#   FORCE             "true" to skip the debounce wait for changed sources
#   GITHUB_REF_NAME   branch to commit to / dispatch kernel.yml on
#   WORKFLOW          workflow file to dispatch (default kernel.yml)
#   GH                `gh` binary (override for tests), default "gh"
#   DRY_RUN           "1" to print the commit/dispatch instead of running them
#                     (state files are still written so they can be inspected)
#
set -euo pipefail

UPSTREAM="${UPSTREAM:-raspberry-vanilla/android_kernel_brcm_rpi}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-android-17.0}"
BAKASU_REPO="${BAKASU_REPO:-Baka-SU/BakaSU}"
FINASU_REPO="${FINASU_REPO:-LyraVoid/FinaSU}"
DEBOUNCE_MINUTES="${DEBOUNCE_MINUTES:-10}"
FORCE="${FORCE:-false}"
WORKFLOW="${WORKFLOW:-kernel.yml}"
GH="${GH:-gh}"
REF_NAME="${GITHUB_REF_NAME:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)}"

KERNEL_REV_FILE="${KERNEL_REV_FILE:-kernel/KERNEL_REV}"
BAKASU_TAG_FILE="${BAKASU_TAG_FILE:-kernel/roots/bakasu.tag}"
FINASU_TAG_FILE="${FINASU_TAG_FILE:-kernel/roots/finasu.tag}"

WINDOW=$(( DEBOUNCE_MINUTES * 60 ))
NOW=$(date -u +%s)

gh_api() { "$GH" api "$@"; }

# First non-comment, non-blank line of a state file (whitespace stripped), or
# "". awk (not a grep pipeline) so it stays well-behaved under pipefail and
# exits 0 even when nothing matches (an unseeded, all-comments file).
read_state() {
  [ -f "$1" ] || return 0
  awk '!/^[[:space:]]*#/ && NF { gsub(/[[:space:]]/,""); print; exit }' "$1"
}

# Seconds since an ISO-8601 timestamp (huge number if unparseable/empty).
age_of() {
  local ts; ts=$(date -u -d "$1" +%s 2>/dev/null) || { echo 999999999; return; }
  echo $(( NOW - ts ))
}

# Current kernel tip: prints "<sha>\t<committer-date>".
kernel_current() {
  gh_api "repos/$UPSTREAM/commits/$UPSTREAM_BRANCH" \
    --jq '[.sha, .commit.committer.date] | @tsv'
}

# Release tag + publish time that addon/fetch-manager-apk.sh would bundle for a
# root repo: the newest full (non-draft, non-prerelease) release if it has an
# APK, else the newest release of any kind (pre-releases included, drafts
# excluded) with an APK. Prints "<tag>\t<published_at>", or "" if none.
#
# This is ONE call to the releases LIST, deliberately not /releases/latest:
# that endpoint 404s for a repo that only publishes pre-releases (e.g. BakaSU),
# and `gh api` prints the 404 body to stdout bypassing --jq, which would leak a
# JSON error object in place of a tag. The list endpoint returns 200 (an array,
# possibly empty), so jq always runs. A sanity filter drops anything that still
# looks like an error body, just in case.
root_current() {
  local out
  out=$(gh_api "repos/$1/releases?per_page=30" --jq '
    def hasapk: any(.assets[]?; (.name|ascii_downcase|endswith(".apk")));
    ( [ .[] | select(.draft|not) | select(.prerelease|not) ][0] ) as $stable
    | ( if ($stable != null and ($stable|hasapk)) then $stable
        else ( [ .[] | select(.draft|not) | select(hasapk) ][0] ) end )
    | if . == null then empty else [.tag_name, (.published_at // .created_at)] | @tsv end
  ' 2>/dev/null || true)
  case "$out" in *'{'*|*'"message"'*|*'"documentation_url"'*) out="" ;; esac
  printf '%s' "$out"
}

# "ready" if changed from stored AND (forced OR quiet long enough).
# Echoes: ready | wait | unchanged | unknown
classify() {
  local cur="$1" stored="$2" date="$3"
  [ -n "$cur" ] || { echo unknown; return; }
  [ "$cur" != "$stored" ] || { echo unchanged; return; }
  [ "$FORCE" = true ] && { echo ready; return; }
  local age; age=$(age_of "$date")
  [ "$age" -ge "$WINDOW" ] && echo ready || echo wait
}

# ---------------------------------------------------------------------------
# Gather current upstream state.
# ---------------------------------------------------------------------------
pinned_kernel="$(read_state "$KERNEL_REV_FILE")"
[ -n "$pinned_kernel" ] || { echo "::error::no SHA in $KERNEL_REV_FILE"; exit 1; }

# `read` returns non-zero at EOF (e.g. a root with no APK release prints
# nothing); `|| true` keeps that from tripping set -e, leaving the vars empty.
IFS=$'\t' read -r k_sha k_date < <(kernel_current) || true
IFS=$'\t' read -r bk_tag bk_date < <(root_current "$BAKASU_REPO") || true
IFS=$'\t' read -r fn_tag fn_date < <(root_current "$FINASU_REPO") || true

bk_stored="$(read_state "$BAKASU_TAG_FILE")"
fn_stored="$(read_state "$FINASU_TAG_FILE")"

echo "kernel : pinned=$pinned_kernel tip=${k_sha:-?} ($k_date)"
echo "bakasu : stored=${bk_stored:-<unseeded>} latest=${bk_tag:-?} ($bk_date)"
echo "finasu : stored=${fn_stored:-<unseeded>} latest=${fn_tag:-?} ($fn_date)"

# ---------------------------------------------------------------------------
# Seed unseeded root tags: record the current release but do NOT rebuild.
# ---------------------------------------------------------------------------
changed_files=()
seeded=()

write_root_tag() { # file repo variant tag
  cat > "$1" <<EOF
# Last-built $3 ($2) manager release tag. Tracked by
# .github/workflows/kernel-autoupdate.yml to rebuild the $3 kernel when a new
# $3 version is released. Empty = unseeded; the next auto-update poll records
# the current release here WITHOUT rebuilding, then rebuilds on later releases.
$4
EOF
  changed_files+=("$1")
}

if [ -z "$bk_stored" ] && [ -n "$bk_tag" ]; then
  write_root_tag "$BAKASU_TAG_FILE" "$BAKASU_REPO" bakasu "$bk_tag"
  bk_stored="$bk_tag"; seeded+=("bakasu=$bk_tag")
fi
if [ -z "$fn_stored" ] && [ -n "$fn_tag" ]; then
  write_root_tag "$FINASU_TAG_FILE" "$FINASU_REPO" finasu "$fn_tag"
  fn_stored="$fn_tag"; seeded+=("finasu=$fn_tag")
fi

# ---------------------------------------------------------------------------
# Classify each source and decide what to rebuild.
# ---------------------------------------------------------------------------
k_state="$(classify "$k_sha" "$pinned_kernel" "$k_date")"
bk_state="$(classify "$bk_tag" "$bk_stored" "$bk_date")"
fn_state="$(classify "$fn_tag" "$fn_stored" "$fn_date")"
echo "state  : kernel=$k_state bakasu=$bk_state finasu=$fn_state force=$FORCE"

kernel_ready=false; [ "$k_state" = ready ] && kernel_ready=true
build_bakasu=false; build_finasu=false
if $kernel_ready; then build_bakasu=true; build_finasu=true; fi
[ "$bk_state" = ready ] && build_bakasu=true
[ "$fn_state" = ready ] && build_finasu=true
true  # keep the exit status clean for set -e after the && shorthands above

# ---------------------------------------------------------------------------
# Update state files for whatever we are about to build.
# ---------------------------------------------------------------------------
if $kernel_ready; then
  ver="$(gh_api "repos/$UPSTREAM/contents/Makefile?ref=$k_sha" \
           -H 'Accept: application/vnd.github.raw' 2>/dev/null \
         | awk -F' *= *' '/^VERSION/{v=$2} /^PATCHLEVEL/{p=$2} /^SUBLEVEL/{s=$2} END{print v"."p"."s}' \
         || true)"
  [ -n "$ver" ] && [ "$ver" != ".." ] || ver="unknown"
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
  echo "kernel : will bump to ${k_sha:0:12} (Linux ${ver})"
fi

# Advance a variant's root tag to the current latest whenever it is rebuilt
# (consumes any manager release folded into this build). Skip if the file was
# just seeded to the same value, or already matches.
if $build_bakasu && [ -n "$bk_tag" ] && [ "$(read_state "$BAKASU_TAG_FILE")" != "$bk_tag" ]; then
  write_root_tag "$BAKASU_TAG_FILE" "$BAKASU_REPO" bakasu "$bk_tag"
fi
if $build_finasu && [ -n "$fn_tag" ] && [ "$(read_state "$FINASU_TAG_FILE")" != "$fn_tag" ]; then
  write_root_tag "$FINASU_TAG_FILE" "$FINASU_REPO" finasu "$fn_tag"
fi

# De-duplicate changed_files.
if [ "${#changed_files[@]}" -gt 0 ]; then
  mapfile -t changed_files < <(printf '%s\n' "${changed_files[@]}" | sort -u)
fi

# Pick the dispatch target.
dispatch_root=none
if $build_bakasu && $build_finasu; then dispatch_root=both
elif $build_bakasu;                 then dispatch_root=bakasu
elif $build_finasu;                 then dispatch_root=finasu
fi
kernel_ref="$pinned_kernel"; $kernel_ready && kernel_ref="$k_sha"

echo "RESULT : dispatch_root=$dispatch_root kernel_ready=$kernel_ready kernel_ref=${kernel_ref:0:12} seeded=[${seeded[*]:-}] files=[${changed_files[*]:-}]"

# Note sources that changed but are still inside the quiet window.
for pair in "kernel:$k_state" "bakasu:$bk_state" "finasu:$fn_state"; do
  [ "${pair#*:}" = wait ] && echo "waiting: ${pair%%:*} changed < ${DEBOUNCE_MINUTES} min ago; a newer change restarts the window."
done

# Nothing changed on disk at all -> truly nothing to do.
if [ "${#changed_files[@]}" -eq 0 ]; then
  echo "Nothing to do."
  exit 0
fi

# ---------------------------------------------------------------------------
# Commit the state change, and dispatch a build when there is one.
# ---------------------------------------------------------------------------
commit_msg() {
  local parts=()
  $kernel_ready && parts+=("kernel ${k_sha:0:12}")
  if [ "${#seeded[@]}" -gt 0 ]; then parts+=("seed ${seeded[*]}"); fi
  $build_bakasu && [ "$bk_state" = ready ] && parts+=("bakasu ${bk_tag}")
  $build_finasu && [ "$fn_state" = ready ] && parts+=("finasu ${fn_tag}")
  local IFS=', '; echo "auto: ${parts[*]:-state update}"
}
MSG="$(commit_msg)"

if [ "${DRY_RUN:-}" = 1 ]; then
  echo "DRYRUN commit: $MSG"
  echo "DRYRUN add   : ${changed_files[*]}"
  if [ "$dispatch_root" != none ]; then
    echo "DRYRUN run   : $WORKFLOW --ref $REF_NAME -f root=$dispatch_root -f kernel_ref=$kernel_ref -f release=true"
  else
    echo "DRYRUN run   : (none - seed only)"
  fi
  exit 0
fi

git config user.name  "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add -- "${changed_files[@]}"
git commit -m "$MSG"
git push

if [ "$dispatch_root" != none ]; then
  "$GH" workflow run "$WORKFLOW" \
    --ref "$REF_NAME" \
    -f root="$dispatch_root" \
    -f kernel_ref="$kernel_ref" \
    -f release=true
  echo "Dispatched $WORKFLOW (release) root=$dispatch_root kernel_ref=${kernel_ref:0:12}."
else
  echo "Seeded root state only; no build dispatched."
fi
