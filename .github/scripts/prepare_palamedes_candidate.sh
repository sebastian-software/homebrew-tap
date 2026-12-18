#!/usr/bin/env bash
# Make the generated formula the exact source cloned by Homebrew.
set -euo pipefail
[[ ${1:-} =~ ^palamedes-v[0-9]+\.[0-9]+\.[0-9]+$ ]]
test "${GITHUB_REPOSITORY:?}" = sebastian-software/homebrew-tap
workspace="${GITHUB_WORKSPACE:?}"
test "$(git -C "$workspace" rev-parse HEAD)" = "${GITHUB_SHA:?}"
test -z "$(git -C "$workspace" diff --cached --name-only)"
status_lines="$(git -C "$workspace" status --porcelain --untracked-files=all)"
case "$status_lines" in
  " M Formula/palamedes.rb"|"?? Formula/palamedes.rb") ;;
  *)
    echo "Expected only Formula/palamedes.rb to be modified or added; found:" >&2
    printf '%s\n' "$status_lines" >&2
    exit 1
    ;;
esac
# Explicit paths keep other formulae outside this candidate commit.
git -C "$workspace" add -- Formula/palamedes.rb
test "$(git -C "$workspace" diff --cached --name-only)" = Formula/palamedes.rb
git -C "$workspace" -c user.name='github-actions[bot]' \
  -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit -m "Update verified palamedes to ${1#palamedes-v}" -- Formula/palamedes.rb
printf 'candidate_head=%s\n' "$(git -C "$workspace" rev-parse HEAD)" >> "${GITHUB_OUTPUT:?}"
printf 'formula_sha=%s\n' "$(shasum -a 256 "$workspace/Formula/palamedes.rb" | cut -d ' ' -f 1)" >> "$GITHUB_OUTPUT"
