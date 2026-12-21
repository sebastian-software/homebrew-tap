#!/usr/bin/env bash
# Commit one reviewed formula candidate locally so Homebrew clones the exact bytes.
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo 'Usage: prepare_formula_candidate.sh <formula> <version> [action]' >&2
  exit 1
fi

formula="$1"
version="$2"
action="${3:-upgrade}"

case "$formula" in
  dalo|mdtheme|palamedes) ;;
  *)
    echo "Unsupported formula: ${formula}" >&2
    exit 1
    ;;
esac

if [[ "$formula" == "dalo" ]]; then
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
else
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
fi

case "$action" in
  upgrade|bootstrap)
    if [[ "$formula" == "dalo" ]]; then
      commit_message="Update Dalo to ${version}"
    else
      commit_message="Update verified ${formula} to ${version}"
    fi
    ;;
  rollback)
    if [[ "$formula" != "dalo" ]]; then
      echo "Rollback action is only supported for dalo" >&2
      exit 1
    fi
    commit_message="Rollback Dalo to ${version}"
    ;;
  *)
    echo "Unsupported update action: ${action}" >&2
    exit 1
    ;;
esac

formula_path="Formula/${formula}.rb"
test "${GITHUB_REPOSITORY:?}" = sebastian-software/homebrew-tap
workspace="${GITHUB_WORKSPACE:?}"
test "$(git -C "$workspace" rev-parse HEAD)" = "${GITHUB_SHA:?}"
test -z "$(git -C "$workspace" diff --cached --name-only)"

status_lines="$(git -C "$workspace" status --porcelain --untracked-files=all)"
case "$status_lines" in
  " M ${formula_path}"|"?? ${formula_path}") ;;
  *)
    echo "Expected only ${formula_path} to be modified or added; found:" >&2
    printf '%s\n' "$status_lines" >&2
    exit 1
    ;;
esac

# Explicit paths keep other formulae outside this candidate commit.
git -C "$workspace" add -- "$formula_path"
test "$(git -C "$workspace" diff --cached --name-only)" = "$formula_path"
git -C "$workspace" -c user.name='github-actions[bot]' \
  -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit -m "$commit_message" -- "$formula_path"

printf 'candidate_head=%s\n' "$(git -C "$workspace" rev-parse HEAD)" >> "${GITHUB_OUTPUT:?}"
printf 'formula_sha=%s\n' "$(shasum -a 256 "$workspace/$formula_path" | cut -d ' ' -f 1)" >> "$GITHUB_OUTPUT"
printf 'commit_message=%s\n' "$commit_message" >> "$GITHUB_OUTPUT"
