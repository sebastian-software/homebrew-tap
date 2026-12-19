#!/usr/bin/env bash
# Safely publish one verified formula commit onto the target branch even when
# other formula workflows push concurrently.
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
allow_downgrade="${ALLOW_DOWNGRADE:-false}"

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

for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
  git -C "$workspace" fetch -q "$remote" "$branch"
  git -C "$workspace" checkout -q -f -B "$branch" FETCH_HEAD
  base_head="$(git -C "$workspace" rev-parse HEAD)"

  if [[ "$formula" == dalo ]]; then
    check_output="${tmp_dir}/dalo-check-${attempt}.out"
    check_args=(--check-only --formula "${workspace}/Formula/dalo.rb" --github-output "$check_output")
    if [[ "$allow_downgrade" == true ]]; then
      check_args+=(--allow-downgrade)
    fi
    ruby "${workspace}/.github/scripts/update_dalo_formula.rb" "${check_args[@]}" "$DALO_TAG"

    check_changed="$(awk -F= '$1 == "changed" { print $2 }' "$check_output" | tail -n 1)"
    check_action="$(awk -F= '$1 == "action" { print $2 }' "$check_output" | tail -n 1)"
    if [[ "$check_changed" != true ]]; then
      echo "Skipping publish for ${DALO_TAG}: ${remote}/${branch} already satisfies Formula/dalo.rb (action=${check_action})."
      exit 0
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

  if git -C "$workspace" push "$remote" "HEAD:refs/heads/${branch}" 2>"$push_err"; then
    exit 0
  fi

  remote_head="$(git -C "$workspace" ls-remote "$remote" "refs/heads/${branch}" | awk 'NR==1 { print $1 }')"
  is_push_race=false
  if [[ -n "$remote_head" && "$remote_head" != "$base_head" ]]; then
    is_push_race=true
  elif grep -Eiq 'non-fast-forward|fetch first|cannot lock ref|reference already exists' "$push_err"; then
    is_push_race=true
  fi

  if [[ "$is_push_race" == true && attempt -lt max_attempts ]]; then
    echo "Concurrent push detected on ${remote}/${branch}; retrying (attempt ${attempt}/${max_attempts})..." >&2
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
