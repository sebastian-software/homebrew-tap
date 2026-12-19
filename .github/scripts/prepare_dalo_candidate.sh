#!/usr/bin/env bash
# Make the generated Dalo formula the exact source cloned by Homebrew.
set -euo pipefail
tag="${1:-}"
version="${2:-}"
action="${3:-upgrade}"
[[ "$tag" =~ ^(dalo-)?v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
case "$action" in
  upgrade|bootstrap) commit_message="Update Dalo to ${version}" ;;
  rollback) commit_message="Rollback Dalo to ${version}" ;;
  *)
    echo "Unsupported Dalo update action: ${action}" >&2
    exit 1
    ;;
esac

test "${GITHUB_REPOSITORY:?}" = sebastian-software/homebrew-tap
workspace="${GITHUB_WORKSPACE:?}"
test "$(git -C "$workspace" rev-parse HEAD)" = "${GITHUB_SHA:?}"
test -z "$(git -C "$workspace" diff --cached --name-only)"
status_lines="$(git -C "$workspace" status --porcelain --untracked-files=all)"
case "$status_lines" in
  " M Formula/dalo.rb"|"?? Formula/dalo.rb") ;;
  *)
    echo "Expected only Formula/dalo.rb to be modified or added; found:" >&2
    printf '%s\n' "$status_lines" >&2
    exit 1
    ;;
esac

# Explicit paths keep other formulae outside this candidate commit.
git -C "$workspace" add -- Formula/dalo.rb
test "$(git -C "$workspace" diff --cached --name-only)" = Formula/dalo.rb
git -C "$workspace" -c user.name='github-actions[bot]' \
  -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit -m "$commit_message" -- Formula/dalo.rb
printf 'candidate_head=%s\n' "$(git -C "$workspace" rev-parse HEAD)" >> "${GITHUB_OUTPUT:?}"
printf 'formula_sha=%s\n' "$(shasum -a 256 "$workspace/Formula/dalo.rb" | cut -d ' ' -f 1)" >> "$GITHUB_OUTPUT"
printf 'commit_message=%s\n' "$commit_message" >> "$GITHUB_OUTPUT"
