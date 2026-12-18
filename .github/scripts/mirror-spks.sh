#!/bin/bash
#--------------------------------------------------------------------
# mirror-spks.sh
#
# Backs up the third-party .spk files that spkrepo/index.json links to
# in case the repo or user gets deleted.
# Each package version becomes one release in MIRROR_REPO (tag
# <package>-<version>) and each .spk is an asset of that release.
#
# Reads only .packages[].package, .version and .link from index.json.
# Skips links that are not on github.com / raw.githubusercontent.com,
# and links owned by SKIP_OWNERS (your own repos).
# Files already in the mirror are skipped, so it is cheap to run every time.
#
# Env:
#   GH_TOKEN     token that can write to MIRROR_REPO (gh uses it)
#   MIRROR_REPO  e.g. 007revad/spk_mirrors (must already exist, with a commit)
#   REPO_DIR     default: spkrepo
#   SKIP_OWNERS  default: 007revad   (space separated, case-insensitive)
#
# Exit status is 1 if any file could not be mirrored, so the workflow
# run shows red. Run it AFTER index.json has been committed and pushed.
#--------------------------------------------------------------------

# No -e: one bad package must not stop the others being mirrored.
set -uo pipefail

REPO_DIR="${REPO_DIR:-spkrepo}"
MIRROR_REPO="${MIRROR_REPO:?MIRROR_REPO is not set}"
SKIP_OWNERS="${SKIP_OWNERS:-007revad}"
INDEX="${REPO_DIR}/index.json"

if [[ ! -f "$INDEX" ]]; then
    echo "::error::${INDEX} not found"
    exit 1
fi
if ! jq -e '(.packages | length) > 0' "$INDEX" >/dev/null 2>&1; then
    echo "::error::${INDEX} is invalid or has no packages"
    exit 1
fi
if ! gh repo view "$MIRROR_REPO" >/dev/null 2>&1; then
    echo "::error::Cannot access ${MIRROR_REPO} (does it exist, and can the token write to it?)"
    exit 1
fi

# %20 -> space etc. (not '+', which is a literal character in a URL path)
urldecode() { printf '%b' "${1//%/\\x}"; }

# tag -> newline-delimited asset names already in that release,
# or "-" when the release does not exist yet
declare -A tag_assets

mirrored=0
skipped=0
failed=0

while IFS=$'\t' read -r pkg ver link; do
    [[ -z "$pkg" || -z "$ver" || -z "$link" ]] && continue

    if [[ ! "$link" =~ ^https://(github\.com|raw\.githubusercontent\.com)/([^/]+)/ ]]; then
        echo "INFO: Not a GitHub link, not mirroring: ${link}"
        continue
    fi
    owner="${BASH_REMATCH[2]}"

    own=0
    for o in $SKIP_OWNERS; do
        [[ "${owner,,}" == "${o,,}" ]] && own=1
    done
    if [[ "$own" -eq 1 ]]; then
        continue
    fi

    fname=$(urldecode "$(basename "$link")")
    fname="${fname//[^A-Za-z0-9._-]/_}"
    tag="${pkg}-${ver}"
    tag="${tag//[^A-Za-z0-9._-]/_}"

    # Look up what the mirror already holds for this tag (once per tag)
    if [[ -z "${tag_assets[$tag]+x}" ]]; then
        if names=$(gh release view "$tag" --repo "$MIRROR_REPO" --json assets --jq '.assets[].name' 2>/dev/null); then
            tag_assets[$tag]=$'\n'"${names}"$'\n'
        else
            tag_assets[$tag]="-"
        fi
    fi

    if [[ "${tag_assets[$tag]}" == *$'\n'"${fname}"$'\n'* ]]; then
        echo "INFO: Already mirrored: ${tag}/${fname}"
        skipped=$(( skipped + 1 ))
        continue
    fi

    tmpdir=$(mktemp -d)
    f="${tmpdir}/${fname}"

    if ! curl -fsSL --globoff --retry 3 --max-time 600 -o "$f" "$link" || [[ ! -s "$f" ]]; then
        echo "::error::Could not download ${link}"
        failed=$(( failed + 1 ))
        rm -rf "$tmpdir"
        continue
    fi

    # Every SPK has an INFO file at its root (update-spkrepo.sh reads it the same way)
    if ! tar -tf "$f" INFO >/dev/null 2>&1; then
        echo "::error::${fname} from ${link} is not a valid SPK (no INFO file) - not mirroring"
        failed=$(( failed + 1 ))
        rm -rf "$tmpdir"
        continue
    fi

    notes="Mirrored from ${link}"$'\n'"Package: ${pkg}"$'\n'"Version: ${ver}"$'\n'"Mirrored: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

    ok=0
    if [[ "${tag_assets[$tag]}" == "-" ]]; then
        gh release create "$tag" "$f" --repo "$MIRROR_REPO" \
            --title "${pkg} ${ver}" --notes "$notes" && ok=1
    fi
    if [[ "$ok" -eq 0 ]]; then
        gh release upload "$tag" "$f" --repo "$MIRROR_REPO" --clobber && ok=1
    fi

    if [[ "$ok" -eq 1 ]]; then
        echo "INFO: Mirrored ${tag}/${fname}"
        if [[ "${tag_assets[$tag]}" == "-" ]]; then
            tag_assets[$tag]=$'\n'"${fname}"$'\n'
        else
            tag_assets[$tag]+="${fname}"$'\n'
        fi
        mirrored=$(( mirrored + 1 ))
    else
        echo "::error::Failed to upload ${fname} to ${MIRROR_REPO} (${tag})"
        failed=$(( failed + 1 ))
    fi
    rm -rf "$tmpdir"
done < <(jq -r '.packages[] | select((.link // "") != "") | [.package, .version, .link] | @tsv' "$INDEX")

echo "Mirror summary: ${mirrored} uploaded, ${skipped} already mirrored, ${failed} failed."
exit $(( failed > 0 ? 1 : 0 ))
