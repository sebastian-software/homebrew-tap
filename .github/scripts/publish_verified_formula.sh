#!/usr/bin/env bash
# Safely publish one verified formula through a pull request, because the target
# branch accepts no direct pushes. Each formula has one update branch, so a newer
# release replaces a pending older one. Needs an authenticated gh, with a token
# whose pushes trigger workflows (GITHUB_TOKEN does not start required checks).
set -euo pipefail

if [[ $# != 4 ]]; then
  echo 'Usage: publish_verified_formula.sh <dalo|mdtheme|palamedes> <verified_file> <expected_sha> <commit_message>' >&2
  exit 1
fi

formula="$1"
verified_file="$2"
expected_sha="$3"
commit_message="$4"

case "$formula" in
  dalo|mdtheme|palamedes) ;;
  *)
    echo "Unsupported formula for publication: ${formula}" >&2
    exit 1
    ;;
esac

test -n "$commit_message"
test -f "$verified_file"

workspace="${GITHUB_WORKSPACE:-$(pwd)}"
remote="${PUBLISH_REMOTE:-origin}"
branch="${PUBLISH_BRANCH:-main}"
max_attempts="${PUBLISH_MAX_ATTEMPTS:-5}"
retry_base_seconds="${PUBLISH_RETRY_BASE_SECONDS:-1}"
merge_attempts="${PUBLISH_MERGE_ATTEMPTS:-60}"
merge_poll_seconds="${PUBLISH_MERGE_POLL_SECONDS:-10}"
allow_downgrade="${ALLOW_DOWNGRADE:-false}"
update_branch="update-${formula}-formula"

if [[ "$formula" == dalo && -z "${DALO_TAG:-}" ]]; then
  echo 'DALO_TAG must be set when publishing the dalo formula.' >&2
  exit 1
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

staged_formula="${tmp_dir}/${formula}.rb"
cp "$verified_file" "$staged_formula"
actual_sha="$(shasum -a 256 "$staged_formula" | cut -d ' ' -f 1)"
if [[ "$actual_sha" != "$expected_sha" ]]; then
  echo "Verified formula SHA mismatch for ${formula}: expected ${expected_sha}, got ${actual_sha}" >&2
  exit 1
fi

push_err="${tmp_dir}/push.err"

update_branch_head() {
  git -C "$workspace" ls-remote "$remote" "refs/heads/${update_branch}" | awk 'NR==1 { print $1 }'
}

# Prints upgrade, current, stale, rollback or bootstrap for DALO_TAG compared
# with the given formula file.
dalo_action() {
  local check_output
  check_output="$(mktemp "${tmp_dir}/dalo-check.XXXXXX")"
  local check_args=(--check-only --formula "$1" --github-output "$check_output")
  if [[ "$allow_downgrade" == true ]]; then
    check_args+=(--allow-downgrade)
  fi
  ruby "${workspace}/.github/scripts/update_dalo_formula.rb" "${check_args[@]}" "$DALO_TAG" >&2 || return 1
  awk -F= '$1 == "action" { print $2 }' "$check_output" | tail -n 1
}

open_pull_request() {
  gh pr list --head "$update_branch" --base "$branch" --state open --json url --jq '.[0].url // empty'
}

# Opens or updates the pull request, then waits for its merge so that a blocked
# update fails this run instead of leaving the formula silently outdated.
merge_through_pull_request() {
  local url state
  url="$(open_pull_request)"
  if [[ -z "$url" ]]; then
    url="$(gh pr create --head "$update_branch" --base "$branch" --title "$commit_message" \
      --body "Automated formula update. The workflow run installed and tested this exact file before opening the pull request.")"
  else
    gh api --silent --method PATCH "repos/{owner}/{repo}/pulls/${url##*/}" -f "title=${commit_message}"
  fi
  echo "Publishing through ${url}"
  gh pr merge "$url" --auto --rebase

  for (( poll = 1; poll <= merge_attempts; poll++ )); do
    state="$(gh pr view "$url" --json state --jq .state)"
    case "$state" in
      MERGED) return 0 ;;
      CLOSED)
        echo "${url} was closed without merging." >&2
        return 1
        ;;
    esac
    sleep "$merge_poll_seconds"
  done
  echo "${url} was not merged in time; check its required checks and review threads." >&2
  return 1
}

for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
  git -C "$workspace" fetch -q "$remote" "$branch"
  git -C "$workspace" checkout -q -f -B "$branch" FETCH_HEAD
  pending_head="$(update_branch_head)"

  if [[ "$formula" == dalo ]]; then
    action="$(dalo_action "${workspace}/Formula/dalo.rb")"
    if [[ "$action" == current || "$action" == stale ]]; then
      echo "Skipping publish for ${DALO_TAG}: ${remote}/${branch} already satisfies Formula/dalo.rb (action=${action})."
      exit 0
    fi
    if [[ -n "$pending_head" ]]; then
      git -C "$workspace" fetch -q "$remote" "$pending_head"
      git -C "$workspace" show "${pending_head}:Formula/dalo.rb" > "${tmp_dir}/pending.rb"
      action="$(dalo_action "${tmp_dir}/pending.rb")"
      if [[ "$action" == stale ]]; then
        echo "Skipping publish for ${DALO_TAG}: ${remote}/${update_branch} already holds a newer release."
        exit 0
      fi
    fi
  fi

  cp "$staged_formula" "${workspace}/Formula/${formula}.rb"
  test "$(shasum -a 256 "${workspace}/Formula/${formula}.rb" | cut -d ' ' -f 1)" = "$expected_sha"

  git -C "$workspace" add -- "Formula/${formula}.rb"
  if git -C "$workspace" diff --cached --quiet; then
    echo "Formula/${formula}.rb is already up to date on ${remote}/${branch}."
    exit 0
  fi
  test "$(git -C "$workspace" diff --cached --name-only)" = "Formula/${formula}.rb"

  git -C "$workspace" \
    -c user.name='github-actions[bot]' \
    -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -m "$commit_message" -- "Formula/${formula}.rb"

  # The lease rejects the push if another run changed the update branch meanwhile.
  if git -C "$workspace" push --force-with-lease="refs/heads/${update_branch}:${pending_head}" \
    "$remote" "HEAD:refs/heads/${update_branch}" 2>"$push_err"; then
    merge_through_pull_request
    exit 0
  fi

  is_push_race=false
  if [[ "$(update_branch_head)" != "$pending_head" ]]; then
    is_push_race=true
  elif grep -Eiq 'stale info|cannot lock ref|reference already exists' "$push_err"; then
    is_push_race=true
  fi

  if [[ "$is_push_race" == true && attempt -lt max_attempts ]]; then
    echo "Concurrent push detected on ${remote}/${update_branch}; retrying (attempt ${attempt}/${max_attempts})..." >&2
    sleep_secs=$(( attempt * retry_base_seconds ))
    if (( sleep_secs > 0 )); then
      sleep "$sleep_secs"
    fi
    continue
  fi

  cat "$push_err" >&2
  exit 1
done

exit 1
