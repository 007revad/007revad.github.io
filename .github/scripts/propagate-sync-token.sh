#!/bin/bash
#
# Copies this repo's SYNC_TOKEN secret to every other repo you own that already
# has a secret with that name, so after renewing the token it only has to be
# pasted in one place (007revad.github.io).
#
# Repos considered: yours, not forks, not archived, excluding SOURCE_REPO.
# Of those, only repos that already have a secret called SECRET_NAME are
# updated, so it can never add the token to a repo that didn't have it.
# A repo that fails does not stop the others; the run is red if any failed.
#
# Env (required):
#   GH_TOKEN      token used for the API calls. Fine-grained PAT with
#                 "Secrets: Read and write" on the target repos.
#   SECRET_VALUE  the token value to copy (the SYNC_TOKEN secret of this repo)
# Env (optional):
#   OWNER         default 007revad
#   SECRET_NAME   default SYNC_TOKEN
#   SOURCE_REPO   never touched; default $GITHUB_REPOSITORY
#   DRY_RUN       "true" = only list what would be updated
#   EXTRA_REPOS   space separated repos (name or owner/name) to set even though
#                 they don't have the secret yet (a new package repo)
#   SKIP_REPOS    space separated repos (name or owner/name) to leave alone

set -uo pipefail   # no -e: one repo failing must not stop the rest

OWNER="${OWNER:-007revad}"
SECRET_NAME="${SECRET_NAME:-SYNC_TOKEN}"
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

# Never spread a value that doesn't work: it must be a live token for OWNER.
login=$(GH_TOKEN="$SECRET_VALUE" gh api user --jq .login 2>/dev/null) || login=""
if [[ "${login,,}" != "${OWNER,,}" ]]; then
    fail "The ${SECRET_NAME} value on ${SOURCE_REPO} is not a working token for ${OWNER} (expired, revoked or pasted wrongly?) - not copying it anywhere"
fi

tmp=$(mktemp)
trap 'rm -f "$tmp" "$tmp.err"' EXIT

gh api --paginate "user/repos?affiliation=owner&per_page=100" \
    --jq '.[] | select(.fork == false and .archived == false) | .full_name' \
    > "$tmp" 2> "$tmp.err" \
    || fail "Could not list ${OWNER}'s repos: $(head -c 300 "$tmp.err")"

declare -A skip=()
skip["${SOURCE_REPO,,}"]=1
for r in $SKIP_REPOS; do skip["$(full_name "$r" | tr '[:upper:]' '[:lower:]')"]=1; done

targets=()
failed=()
without_secret=0
while IFS= read -r r; do
    [[ -z "$r" || -n "${skip[${r,,}]+x}" ]] && continue
    if ! names=$(gh secret list --repo "$r" --json name --jq '.[].name' 2> "$tmp.err" < /dev/null); then
        echo "::error::${r}: could not check for ${SECRET_NAME}: $(head -c 200 "$tmp.err")"
        failed+=( "$r" )
        continue
    fi
    if grep -qx "$SECRET_NAME" <<< "$names"; then
        targets+=( "$r" )
    else
        without_secret=$(( without_secret + 1 ))
    fi
done < <(sort -u "$tmp")

for r in $EXTRA_REPOS; do
    r=$(full_name "$r")
    [[ -n "${skip[${r,,}]+x}" ]] && continue
    already=0
    for t in "${targets[@]}"; do [[ "${t,,}" == "${r,,}" ]] && already=1; done
    [[ "$already" -eq 0 ]] && targets+=( "$r" )
done

if [[ ${#targets[@]} -eq 0 ]]; then
    fail "No repo of ${OWNER} has a ${SECRET_NAME} secret (besides ${SOURCE_REPO}) - nothing to update. Is the token allowed to list secrets (Secrets: Read)?"
fi

updated=()
for r in "${targets[@]}"; do
    if [[ "$DRY_RUN" == "true" ]]; then
        echo "DRY RUN: would set ${SECRET_NAME} on ${r}"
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
    summary="Dry run: ${#targets[@]} repos would get ${SECRET_NAME}; ${without_secret} other repos don't have it and are left alone; ${#failed[@]} could not be checked."
else
    summary="${SECRET_NAME} set on ${#updated[@]} repos; ${without_secret} other repos don't have it and were left alone; ${#failed[@]} failed."
fi
echo "$summary"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        echo "### ${summary}"
        echo
        if [[ "$DRY_RUN" == "true" ]]; then
            printf -- '- would update %s\n' "${targets[@]}"
        elif [[ ${#updated[@]} -gt 0 ]]; then
            printf -- '- updated %s\n' "${updated[@]}"
        fi
        if [[ ${#failed[@]} -gt 0 ]]; then
            printf -- '- **FAILED** %s\n' "${failed[@]}"
        fi
    } >> "${GITHUB_STEP_SUMMARY}"
fi

if [[ ${#failed[@]} -gt 0 ]]; then
    echo "::error::${#failed[@]} repo(s) failed: ${failed[*]}"
    exit 1
fi
