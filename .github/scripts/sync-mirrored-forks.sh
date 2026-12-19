#!/bin/bash
#--------------------------------------------------------------------
# sync-forks.sh
#
# Keeps a backup of every third-party package repo in YOUR fork of it.
#
# The list of upstream repos is read from the make_entries lines in
# LIST_SCRIPT (update-spkrepo.sh), so there is no second list to maintain:
#   entries+=( "$(make_entries "<owner>" "<repo>" ... "<branch>")" )
# Commented-out lines and your own repos (FORK_OWNER) are skipped.
#
# For each upstream repo it:
#   1. finds your fork <FORK_OWNER>/<repo> and checks it really is a fork of it
#   2. clones the upstream repo (bare)
#   3. pushes the upstream default branch (and the optional branch given as
#      the 5th make_entries argument, e.g. rabitpos' synology-spk) into your
#      fork as branch  upstream/<branch>  -- fast-forward only
#   4. pushes all upstream tags -- never overwrites an existing tag
#
# Your fork's own branches (main, your setuid work, ...) are never touched.
#
# Run is RED (exit 1) if an upstream can't be cloned (deleted/renamed/private),
# or a push is rejected (upstream rewrote a branch, or the token lacks the
# Workflows permission for a tag whose commits change .github/workflows).
# Only a ::warning:: (run stays green) for: repos you have not forked yet, and
# tags that already exist in the fork with a different commit (never overwritten).
#
# Env:
#   GH_TOKEN       token with Contents read/write on the forks (used by gh + git)
#   LIST_SCRIPT    default: .github/scripts/update-spkrepo.sh
#   FORK_OWNER     default: 007revad
#   FORK_NAMES     optional, space separated "owner/repo=fork_name" for forks
#                  that are not named like the upstream repo
#   GIT_TIMEOUT    seconds per clone / push, default: 300
#   LIST_ONLY      set to 1 to just print the repos found in LIST_SCRIPT
#   UPSTREAM_BASE / FORK_BASE   default https://github.com (for testing only)
#--------------------------------------------------------------------

# No -e: one bad repo must not stop the others being synced.
set -uo pipefail

LIST_SCRIPT="${LIST_SCRIPT:-.github/scripts/update-spkrepo.sh}"
FORK_OWNER="${FORK_OWNER:-007revad}"
FORK_NAMES="${FORK_NAMES:-}"
GIT_TIMEOUT="${GIT_TIMEOUT:-300}"
LIST_ONLY="${LIST_ONLY:-}"
UPSTREAM_BASE="${UPSTREAM_BASE:-https://github.com}"
FORK_BASE="${FORK_BASE:-https://github.com}"

# A missing repo must fail, not sit waiting for a username/password
export GIT_TERMINAL_PROMPT=0

if [[ ! -f "$LIST_SCRIPT" ]]; then
    echo "::error::${LIST_SCRIPT} not found"
    exit 1
fi

#---- Read the upstream list from update-spkrepo.sh ------------------
declare -A seen
pairs=()
while IFS= read -r line; do
    rest="${line#*make_entries }"
    mapfile -t a < <(grep -o '"[^"]*"' <<< "$rest" | sed 's/^"//; s/"$//')
    owner="${a[0]:-}"
    repo="${a[1]:-}"
    extra="${a[4]:-}"
    [[ -z "$owner" || -z "$repo" ]] && continue
    [[ "${owner,,}" == "${FORK_OWNER,,}" ]] && continue
    key="${owner}/${repo}"
    [[ -n "${seen[$key]+x}" ]] && continue
    seen[$key]=1
    pairs+=( "${owner}|${repo}|${extra}" )
done < <(grep -E '^[[:space:]]*entries\+=\([[:space:]]*"\$\(make_entries ' "$LIST_SCRIPT")

if [[ "${#pairs[@]}" -eq 0 ]]; then
    echo "::error::No make_entries lines found in ${LIST_SCRIPT} - has its layout changed?"
    exit 1
fi

if [[ -n "$LIST_ONLY" ]]; then
    for p in "${pairs[@]}"; do
        IFS='|' read -r owner repo extra <<< "$p"
        echo "${owner}/${repo}${extra:+  (extra branch: ${extra})}"
    done
    echo "${#pairs[@]} upstream repos"
    exit 0
fi

if [[ -z "${GH_TOKEN:-}" ]]; then
    echo "::error::GH_TOKEN is not set"
    exit 1
fi

# Same style of auth header actions/checkout uses; masked so it never shows in logs.
AUTH_B64=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)
echo "::add-mask::${AUTH_B64}"
AUTH_CFG="http.https://github.com/.extraheader=Authorization: Basic ${AUTH_B64}"

fork_name_for() {   # <owner/repo> -> name of your fork
    local m
    for m in $FORK_NAMES; do
        if [[ "${m%%=*}" == "$1" ]]; then
            printf '%s' "${m#*=}"
            return
        fi
    done
    printf '%s' "${1#*/}"
}

tmp_root=$(mktemp -d)
trap 'rm -rf "$tmp_root"' EXIT

synced=0
failed=0
unforked=()
clashes=()

for p in "${pairs[@]}"; do
    IFS='|' read -r owner repo extra <<< "$p"
    up="${owner}/${repo}"
    fork_name=$(fork_name_for "$up")
    echo "=== ${up} -> ${FORK_OWNER}/${fork_name}"

    # 1. Is there a fork, and is it a fork of this repo?
    if ! info=$(timeout 60 gh api "repos/${FORK_OWNER}/${fork_name}" \
            --jq '[.fork, (.parent.full_name // "-"), (.source.full_name // "-")] | map(tostring) | join("|")' \
            2>/dev/null </dev/null); then
        echo "::warning::No fork ${FORK_OWNER}/${fork_name} for ${up} - fork it (or add ${up}=<fork name> to FORK_NAMES)"
        unforked+=( "$up" )
        continue
    fi
    IFS='|' read -r is_fork parent source <<< "$info"
    if [[ "$is_fork" != "true" || ( "${parent,,}" != "${up,,}" && "${source,,}" != "${up,,}" ) ]]; then
        echo "::warning::${FORK_OWNER}/${fork_name} is not a fork of ${up} (parent: ${parent}) - skipped"
        unforked+=( "$up" )
        continue
    fi

    # 2. Clone the upstream repo
    dir="${tmp_root}/${owner}__${repo}.git"
    if ! timeout "$GIT_TIMEOUT" git clone --bare --quiet \
            "${UPSTREAM_BASE}/${owner}/${repo}.git" "$dir" </dev/null; then
        echo "::error::Could not clone ${up} - deleted, renamed or private? ${FORK_OWNER}/${fork_name} still holds the last mirrored copy."
        failed=$(( failed + 1 ))
        continue
    fi

    # 3. Which branches to mirror: the default branch, plus the optional extra one
    branches=()
    default=$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null || true)
    if [[ -n "$default" ]] && git -C "$dir" show-ref --verify --quiet "refs/heads/${default}"; then
        branches+=( "$default" )
    fi
    if [[ -n "$extra" && "$extra" != "HEAD" && "$extra" != "$default" ]]; then
        if git -C "$dir" show-ref --verify --quiet "refs/heads/${extra}"; then
            branches+=( "$extra" )
        else
            echo "::warning::${up} has no branch '${extra}'"
        fi
    fi

    refspecs=()
    for b in ${branches[@]+"${branches[@]}"}; do
        refspecs+=( "refs/heads/${b}:refs/heads/upstream/${b}" )
    done
    refspecs+=( "refs/tags/*:refs/tags/*" )

    # 4. Push into the fork (no '+': fast-forward only, existing tags never overwritten)
    push_out="${tmp_root}/push.out"
    timeout "$GIT_TIMEOUT" git -c "$AUTH_CFG" -C "$dir" push \
        "${FORK_BASE}/${FORK_OWNER}/${fork_name}.git" "${refspecs[@]}" </dev/null 2>&1 | tee "$push_out"
    rc=${PIPESTATUS[0]}

    # A tag that already exists in the fork with a different commit is never
    # overwritten. That is normally the fork's own tag (or an old copy), so on
    # its own it is only a warning. Any other rejection is a failure.
    n_rejected=$(grep -cE '^ ! \[(remote )?rejected\]' "$push_out" || true)
    n_clash=$(grep -cE '^ ! \[rejected\].*\(already exists\)' "$push_out" || true)
    clash_tags=$(grep -E '^ ! \[rejected\].*\(already exists\)' "$push_out" | awk '{print $3}' | tr '\n' ' ')

    if [[ "$rc" -eq 0 ]]; then
        echo "INFO: ${up} mirrored (${branches[*]:-no branches}, tags)"
        synced=$(( synced + 1 ))
    elif [[ "$n_clash" -gt 0 && "$n_rejected" -eq "$n_clash" ]]; then
        echo "::warning::${FORK_OWNER}/${fork_name}: tags already in the fork with a different commit, not overwritten: ${clash_tags}"
        echo "INFO: ${up} mirrored (${branches[*]:-no branches}, tags) except those tags"
        clashes+=( "${fork_name}" )
        synced=$(( synced + 1 ))
    else
        echo "::error::Push to ${FORK_OWNER}/${fork_name} failed or was partly rejected - see the git output above ('workflow' scope = token needs the Workflows permission; non-fast-forward = ${up} rewrote history)"
        failed=$(( failed + 1 ))
    fi
done

if [[ "${#unforked[@]}" -gt 0 ]]; then
    echo "::warning::Not mirrored, no usable fork yet (${#unforked[@]}): ${unforked[*]}"
fi
echo "Fork sync summary: ${synced} mirrored (${#clashes[@]} with tag clashes), ${failed} failed, ${#unforked[@]} without a fork."
exit $(( failed > 0 ? 1 : 0 ))
