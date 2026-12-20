#!/bin/bash
#
# Copies this repo's SYNC_TOKEN secret to your package repos, so after renewing
# the token it only has to be pasted in one place (007revad.github.io).
#
# The repos are the ones owned by OWNER in the make_entries lines of
# LIST_SCRIPT (update-spkrepo.sh), so there is no second list to maintain:
#   entries+=( "$(make_entries "007revad" "Syno_Toolbox" ...)" )
# Commented-out lines and other people's repos are skipped. Nothing else is
# touched: your other repos never get the secret.
#
# A repo that fails does not stop the others; the run is red if any failed.
#
# Env (required):
#   GH_TOKEN      token used for the API calls. Fine-grained PAT with
#                 "Secrets: Read and write" on the package repos.
#   SECRET_VALUE  the token value to copy (the SYNC_TOKEN secret of this repo)
# Env (optional):
#   OWNER         default 007revad
#   SECRET_NAME   default SYNC_TOKEN
#   LIST_SCRIPT   default .github/scripts/update-spkrepo.sh
#   SOURCE_REPO   never touched; default $GITHUB_REPOSITORY
#   DRY_RUN       "true" = write nothing; check that each repo can be reached
#                 and say whether it already has the secret
#   EXTRA_REPOS   space separated repos (name or owner/name) to set as well,
#                 e.g. a repo that isn't in update-spkrepo.sh
#   SKIP_REPOS    space separated repos (name or owner/name) to leave alone

set -uo pipefail   # no -e: one repo failing must not stop the rest

OWNER="${OWNER:-007revad}"
SECRET_NAME="${SECRET_NAME:-SYNC_TOKEN}"
LIST_SCRIPT="${LIST_SCRIPT:-.github/scripts/update-spkrepo.sh}"
SOURCE_REPO="${SOURCE_REPO:-${GITHUB_REPOSITORY:-${OWNER}/${OWNER}.github.io}}"
DRY_RUN="${DRY_RUN:-false}"
EXTRA_REPOS="${EXTRA_REPOS:-}"
SKIP_REPOS="${SKIP_REPOS:-}"

fail() { echo "::error::$*"; exit 1; }

full_name() { [[ "$1" == */* ]] && echo "$1" || echo "${OWNER}/$1"; }

[[ -n "${GH_TOKEN:-}" ]]      || fail "GH_TOKEN is empty"
[[ -n "${SECRET_VALUE:-}" ]]  || fail "SECRET_VALUE is empty - is the ${SECRET_NAME} secret set on ${SOURCE_REPO}?"
if [[ "$SECRET_VALUE" =~ [[:space:]] || ${#SECRET_VALUE} -lt 30 ]]; then
    fail "${SECRET_NAME} on ${SOURCE_REPO} doesn't look like a token (whitespace in it, or too short) - not copying it anywhere"
fi
[[ -f "$LIST_SCRIPT" ]] || fail "${LIST_SCRIPT} not found"

# Never spread a value that doesn't work: it must be a live token for OWNER.
login=$(GH_TOKEN="$SECRET_VALUE" gh api user --jq .login 2>/dev/null) || login=""
if [[ "${login,,}" != "${OWNER,,}" ]]; then
    fail "The ${SECRET_NAME} value on ${SOURCE_REPO} is not a working token for ${OWNER} (expired, revoked or pasted wrongly?) - not copying it anywhere"
fi

tmp=$(mktemp)
trap 'rm -f "$tmp" "$tmp.err"' EXIT

#---- Package repos: OWNER's make_entries lines in LIST_SCRIPT --------
declare -A skip=()
skip["${SOURCE_REPO,,}"]=1
for r in $SKIP_REPOS; do skip["$(full_name "$r" | tr '[:upper:]' '[:lower:]')"]=1; done

declare -A seen=()
targets=()
add_target() {
    local r="$1"
    [[ -z "$r" || -n "${skip[${r,,}]+x}" || -n "${seen[${r,,}]+x}" ]] && return
    seen["${r,,}"]=1
    targets+=( "$r" )
}

n_lines=0
while IFS= read -r line; do
    n_lines=$(( n_lines + 1 ))
    rest="${line#*make_entries }"
    mapfile -t a < <(grep -o '"[^"]*"' <<< "$rest" | sed 's/^"//; s/"$//')
    owner="${a[0]:-}"
    repo="${a[1]:-}"
    [[ -z "$owner" || -z "$repo" ]] && continue
    [[ "${owner,,}" == "${OWNER,,}" ]] || continue
    add_target "${owner}/${repo}"
done < <(grep -E '^[[:space:]]*entries\+=\([[:space:]]*"\$\(make_entries ' "$LIST_SCRIPT")

[[ "$n_lines" -gt 0 ]] || fail "No make_entries lines found in ${LIST_SCRIPT} - has its layout changed?"

for r in $EXTRA_REPOS; do add_target "$(full_name "$r")"; done

[[ ${#targets[@]} -gt 0 ]] || fail "No repos of ${OWNER} found in ${LIST_SCRIPT} - nothing to update"

#---- Set (or, in a dry run, check) the secret on each repo ------------
updated=()
failed=()
for r in "${targets[@]}"; do
    if [[ "$DRY_RUN" == "true" ]]; then
        if names=$(gh secret list --repo "$r" --json name --jq '.[].name' 2> "$tmp.err" < /dev/null); then
            if grep -qx "$SECRET_NAME" <<< "$names"; then
                echo "DRY RUN: ${r} - has ${SECRET_NAME}, would update it"
            else
                echo "DRY RUN: ${r} - has no ${SECRET_NAME}, would create it"
            fi
            updated+=( "$r" )
        else
            echo "::error::${r}: cannot read its secrets: $(head -c 200 "$tmp.err")"
            failed+=( "$r" )
        fi
        continue
    fi
    if out=$(printf '%s' "$SECRET_VALUE" | timeout 60 gh secret set "$SECRET_NAME" --repo "$r" 2>&1); then
        echo "INFO: Set ${SECRET_NAME} on ${r}"
        updated+=( "$r" )
    else
        echo "::error::${r}: could not set ${SECRET_NAME}: $(head -c 300 <<< "$out")"
        failed+=( "$r" )
    fi
done

if [[ "$DRY_RUN" == "true" ]]; then
    summary="Dry run: ${#updated[@]} of ${#targets[@]} repos reachable, ${#failed[@]} not. Nothing was changed."
else
    summary="${SECRET_NAME} set on ${#updated[@]} of ${#targets[@]} repos, ${#failed[@]} failed."
fi
echo "$summary"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        echo "### ${summary}"
        echo
        if [[ ${#updated[@]} -gt 0 ]]; then
            printf -- '- ok %s\n' "${updated[@]}"
        fi
        if [[ ${#failed[@]} -gt 0 ]]; then
            printf -- '- **FAILED** %s\n' "${failed[@]}"
        fi
    } >> "${GITHUB_STEP_SUMMARY}"
fi

if [[ ${#failed[@]} -gt 0 ]]; then
    echo "::error::${#failed[@]} repo(s) failed: ${failed[*]}. A 403 means the token lacks 'Secrets: Read and write' (or access to that repo)."
    exit 1
fi
