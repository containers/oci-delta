#!/usr/bin/env bash
# ref-bump.sh - open downstream dist-git MRs that bump the E2E test pin
#
# The gating plans in the oci-delta dist-git repos pin discover.ref in
# plans/e2e.fmf to an upstream commit SHA (mutable branches and tags are
# not valid pins for gating plans). When the E2E test files those plans
# consume change upstream, this script opens merge requests that bump
# the pin, so it cannot go stale unnoticed. A stale pin does not fail:
# it silently keeps gating runs testing an outdated version of the test.
#
# Merge requests are still reviewed and merged by humans; ref bumps stay
# deliberate, reviewed dist-git changes.
#
# Usage:
#   tools/ref-bump.sh [--dry-run] [--ref SHA] [--target SUBSTRING]
#                     [--targets FILE]
#
# By default the pin candidate is the last commit on the upstream main
# branch that touched the consumed test files; --ref pins an explicit
# commit instead. --dry-run fetches and edits locally, prints the diff,
# and never pushes or creates merge requests. --target limits processing
# to targets whose "project branch" string contains SUBSTRING.
#
# Environment:
#   GITLAB_TOKEN  GitLab access token with api scope, able to read the
#                 target projects and push to the push projects listed
#                 in the targets file. Optional for public projects in
#                 --dry-run, required for everything else.
#   GH_TOKEN      optional GitHub token for the upstream PR lookup,
#                 avoids unauthenticated API rate limits.
#   TRACKING_TAG  optional ticket reference appended to the MR
#                 description ("Tracking: <TRACKING_TAG>"). Populated
#                 by the workflow from a repository variable, so
#                 internal ticket keys stay out of this repo.
#
# Must be run inside a clone of containers/oci-delta (any directory).

set -euo pipefail

# Never hang waiting for credentials: private targets without a valid
# GITLAB_TOKEN should fail fast instead.
export GIT_TERMINAL_PROMPT=0

TRACKING_TAG="${TRACKING_TAG:-}"

REPO="containers/oci-delta"
REPO_URL="https://github.com/$REPO"
GITLAB_HOST="${GITLAB_HOST:-gitlab.com}"
GITLAB_TOKEN="${GITLAB_TOKEN:-}"
GH_TOKEN="${GH_TOKEN:-}"

# Upstream files consumed by the downstream gating plans; changes to
# these are the reason for a pin bump.
CONSUMED_FILES=(
    tests/e2e-bootc-test.fmf
    tests/e2e-bootc-test.sh
    tests/e2e-config.toml
)

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
DEFAULT_TARGETS="$SCRIPT_DIR/ref-bump.targets"

usage() {
    sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    echo "ref-bump: error: $*" >&2
    exit 1
}

urlencode() {
    jq -rn --arg v "$1" '$v|@uri'
}

# GitLab API call. api GET <path> [data]
api() {
    local method=$1 path=$2 data=${3-}
    local args=(-sS --max-time 60 -X "$method" "https://$GITLAB_HOST/api/v4$path")
    [ -n "$TOKEN_HEADER_FILE" ] && args+=(-H @"$TOKEN_HEADER_FILE")
    if [ -n "$data" ]; then
        args+=(-H "Content-Type: application/json" -d "$data")
    fi
    curl "${args[@]}"
}

DRY_RUN=0
REF=""
TARGETS="$DEFAULT_TARGETS"
TARGET_FILTER=""

while [ $# -gt 0 ]; do
    case $1 in
        --dry-run) DRY_RUN=1 ;;
        --ref) [ $# -ge 2 ] || die "--ref needs a value"; REF=$2; shift ;;
        --targets) [ $# -ge 2 ] || die "--targets needs a value"; TARGETS=$2; shift ;;
        --target) [ $# -ge 2 ] || die "--target needs a value"; TARGET_FILTER=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
    shift
done

cd "$(git rev-parse --show-toplevel 2>/dev/null)" \
    || die "not run inside a clone of $REPO"

# Resolve the pin candidate.
if [ -z "$REF" ]; then
    base=""
    for candidate in upstream/main origin/main; do
        if git rev-parse --verify -q "$candidate" >/dev/null; then
            base=$candidate
            break
        fi
    done
    base=${base:-HEAD}
    REF=$(git log --first-parent -1 --format=%H "$base" -- "${CONSUMED_FILES[@]}")
    [ -n "$REF" ] || die "no commit touching ${CONSUMED_FILES[*]} found in history of $base"
fi
[[ $REF =~ ^[0-9a-f]{40}$ ]] || die "expected a full 40-char commit SHA, got: $REF"
SHORT=${REF:0:10}

# Look up the upstream PR the candidate belongs to (merge commits of
# PRs return the PR; direct pushes return an empty list).
prs=$(curl -sS --max-time 60 ${GH_TOKEN:+-H "Authorization: Bearer $GH_TOKEN"} \
    "https://api.github.com/repos/$REPO/commits/$REF/pulls")
PR_NUM=$(jq -r '.[0].number // empty' <<<"$prs")
PR_TITLE=$(jq -r '.[0].title // empty' <<<"$prs")

# New trailing lines of the pin comment block in the plan.
if [ -n "$PR_NUM" ]; then
    COMMENT_LINE="# Pin to the merge commit of $REPO PR #$PR_NUM."
    MR_TITLE="plans: bump E2E test ref to $SHORT (upstream PR #$PR_NUM)"
else
    COMMENT_LINE="# Pin to $REPO commit $SHORT."
    MR_TITLE="plans: bump E2E test ref to $SHORT"
fi

# Rewrite the pin comment and the ref line in a plan file. Keeps the
# static part of the comment (why the pin exists) and replaces the
# part that describes which upstream change the pin points at.
edit_plan() {
    local f=$1
    grep -q '^[[:space:]]*# deliberate, reviewed dist-git changes\.' "$f" \
        || die "anchor comment not found in $f; the plan comment changed," \
               "update $0 or bump the ref manually"
    awk -v newref="$REF" -v prline="$COMMENT_LINE" '
        /^[[:space:]]*# deliberate, reviewed dist-git changes\./ {
            sub(/\..*/, ".")
            print
            print "    " prline
            skipping=1
            next
        }
        skipping && /^[[:space:]]*ref:/ { skipping=0 }
        skipping { next }
        /^[[:space:]]*ref:[[:space:]]*[0-9a-f]+$/ && length($2) == 40 {
            print "    ref: " newref
            next
        }
        { print }
    ' "$f" > "$f.new" && mv "$f.new" "$f"
    grep -q "ref: $REF" "$f" || die "failed to rewrite the ref pin in $f"
}

ASKPASS_FILE=""
TOKEN_HEADER_FILE=""
cleanup() {
    [ -n "$ASKPASS_FILE" ] && rm -f "$ASKPASS_FILE"
    [ -n "$TOKEN_HEADER_FILE" ] && rm -f "$TOKEN_HEADER_FILE"
    # Never let the trap change the script's exit status.
    return 0
}
trap cleanup EXIT

# Keep the token out of argv: git reads the password through
# GIT_ASKPASS, and curl reads the PRIVATE-TOKEN header from a file, so
# the token never shows up in argv, URLs, or error messages.
setup_askpass() {
    ASKPASS_FILE=$(mktemp)
    printf '#!/bin/sh\nprintf "%%s\\n" "$GITLAB_TOKEN"\n' > "$ASKPASS_FILE"
    chmod +x "$ASKPASS_FILE"
    if [ -n "$GITLAB_TOKEN" ]; then
        TOKEN_HEADER_FILE=$(mktemp)
        printf 'PRIVATE-TOKEN: %s\n' "$GITLAB_TOKEN" > "$TOKEN_HEADER_FILE"
        chmod 600 "$TOKEN_HEADER_FILE"
    fi
}

git_url() {
    local project=$1
    if [ -n "$GITLAB_TOKEN" ]; then
        echo "https://oauth2@$GITLAB_HOST/$project.git"
    else
        echo "https://$GITLAB_HOST/$project.git"
    fi
}

process_target() {
    local project=$1 branch=$2 plan=$3 push_project=$4
    local enc
    enc=$(urlencode "$project")
    # One branch per target: targets that share a push fork must not
    # clobber each other's branches, since one force-push would swap
    # the tree an already-open MR points at.
    local branch_name="ref-bump/${branch}-$SHORT"

    local raw_args=(-sS --max-time 60)
    [ -n "$TOKEN_HEADER_FILE" ] && raw_args+=(-H @"$TOKEN_HEADER_FILE")
    local plan_content
    plan_content=$(curl "${raw_args[@]}" \
        "https://$GITLAB_HOST/api/v4/projects/$enc/repository/files/$(urlencode "$plan")/raw?ref=$branch") \
        || die "failed to fetch $plan from $project/$branch"
    [[ "$plan_content" == '{"message":'* ]] \
        && die "GitLab API error fetching $plan from $project/$branch: $plan_content"

    local current
    current=$(awk '/^[[:space:]]*ref:[[:space:]]*[0-9a-f]+$/ && length($2) == 40 {print $2}' \
        <<<"$plan_content")
    [ -n "$current" ] || die "no ref pin found in $plan on $project/$branch"

    if [ "$current" = "$REF" ]; then
        echo "[$project $branch] up to date (${current:0:10})"
        return 0
    fi

    echo "[$project $branch] stale: ${current:0:10} -> $SHORT"
    echo "[$project $branch] would open MR: $MR_TITLE"

    local workdir
    workdir=$(mktemp -d)
    git clone --quiet --depth 1 --branch "$branch" "$(git_url "$project")" "$workdir"
    [ -f "$workdir/$plan" ] || die "$plan missing on $project/$branch"

    edit_plan "$workdir/$plan"

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[$project $branch] dry run, diff of $plan:"
        git -C "$workdir" --no-pager diff -- "$plan"
        rm -rf "$workdir"
        return 0
    fi

    [ -n "$GITLAB_TOKEN" ] || die "GITLAB_TOKEN is required to open merge requests"

    git -C "$workdir" add "$plan"
    git -C "$workdir" \
        -c user.name="${GIT_AUTHOR_NAME:-$REPO ref-bump}" \
        -c user.email="${GIT_AUTHOR_EMAIL:-ref-bump@users.noreply.github.com}" \
        commit --quiet -m "$MR_TITLE"

    git -C "$workdir" push --force --quiet \
        "$(git_url "$push_project")" "HEAD:refs/heads/$branch_name"

    # Skip creation if an MR for this branch is already open; the
    # force-push above already rebased it onto the current target tip.
    local existing
    existing=$(api GET \
        "/projects/$enc/merge_requests?state=opened&source_branch=$(urlencode "$branch_name")")
    jq -e 'type == "array"' <<<"$existing" >/dev/null \
        || die "unexpected response listing MRs on $project/$branch: $existing"
    if [ "$(jq 'length' <<<"$existing")" -gt 0 ]; then
        echo "[$project $branch] MR already open: $(jq -r '.[0].web_url' <<<"$existing")"
        rm -rf "$workdir"
        return 0
    fi

    local desc tracking=""
    [ -n "$TRACKING_TAG" ] && tracking="Tracking: $TRACKING_TAG"
    desc=$(jq -n \
        --arg plan "$plan" \
        --arg cur "$current" --arg new "$REF" \
        --arg pr "#${PR_NUM:-}" --arg prtitle "$PR_TITLE" \
        --arg track "$tracking" \
        '{description: ("Automated ref bump opened by tools/ref-bump.sh in containers/oci-delta\n\n" +
            "Pin in " + $plan + ": " + $cur + " -> " + $new + "\n" +
            (if $prtitle != "" then "Upstream PR: containers/oci-delta" + $pr + " - " + $prtitle + "\n" else "" end) +
            "Compare: https://github.com/containers/oci-delta/compare/" + $cur + "..." + $new + "\n\n" +
            "The plan pins discover.ref to a full upstream commit SHA on purpose:\n" +
            "mutable branches and tags are not valid pins for gating plans. Review\n" +
            "and merge as usual, ref bumps stay deliberate, reviewed dist-git changes." +
            (if $track != "" then "\n\n" + $track else "" end))}')

    # Create the MR through the push project. For fork targets this is
    # required: a project access token on the fork can only write to
    # its own project, so the upstream MR must be created on the fork
    # endpoint with target_project_id pointing downstream. A personal
    # access token works through either endpoint.
    local api_base="/projects/$enc" extra=""
    if [ "$push_project" != "$project" ]; then
        local target_id
        target_id=$(api GET "/projects/$enc" | jq '.id')
        api_base="/projects/$(urlencode "$push_project")"
        extra=", \"target_project_id\": $target_id"
    fi
    body=$(jq -n --arg title "$MR_TITLE" --arg sb "$branch_name" --arg tb "$branch" \
        "{title: \$title, source_branch: \$sb, target_branch: \$tb, remove_source_branch: true$extra}")

    local resp url
    resp=$(api POST "$api_base/merge_requests" "$(jq -n -c --argjson d "$desc" --argjson b "$body" '$b * $d')")
    url=$(jq -r '.web_url // empty' <<<"$resp")
    [ -n "$url" ] || die "failed to open MR on $project/$branch: $(jq -r '.message' <<<"$resp")"
    echo "[$project $branch] opened MR: $url"

    rm -rf "$workdir"
}

[ -f "$TARGETS" ] || die "targets file not found: $TARGETS"

echo "pin candidate: $SHORT${PR_NUM:+ (upstream PR #$PR_NUM: $PR_TITLE)}"
[ "$DRY_RUN" -eq 1 ] && echo "dry run: no pushes, no merge requests"

# Set up the credential helper before the target loop: private targets
# need it for the clone already, and git never invokes it for public
# clones, so this is harmless when no token is configured.
setup_askpass
export GIT_ASKPASS="$ASKPASS_FILE"

while read -r project branch plan push_project; do
    case $project in ""|\#*) continue ;; esac
    if [ -n "$TARGET_FILTER" ]; then
        case "$project $branch" in
            *"$TARGET_FILTER"*) ;;
            *) continue ;;
        esac
    fi
    process_target "$project" "$branch" "$plan" "${push_project:-$project}"
done < "$TARGETS"
