#!/usr/bin/env bash
# Validate and save the exact Dalo formula cloned from the local candidate commit.
set -euo pipefail
version="${1:-}"
expected_sha="${2:?}"
expected_head="${3:?}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
workspace="${GITHUB_WORKSPACE:?}"
test "$(git -C "$workspace" rev-parse HEAD)" = "$expected_head"
test "$(shasum -a 256 "$workspace/Formula/dalo.rb" | cut -d ' ' -f 1)" = "$expected_sha"
bash "$workspace/.github/scripts/trust_ci_formula.sh" dalo
tap_root="$(brew --repo sebastian-software/tap)"
brew style "$tap_root/Formula/dalo.rb"
brew audit --strict --online sebastian-software/tap/dalo
brew install sebastian-software/tap/dalo
brew test sebastian-software/tap/dalo
installed_bin="$(brew --prefix sebastian-software/tap/dalo)/bin/dalo"
test "$("$installed_bin" --version)" = "dalo ${version}"
# Detect changes made during validation before choosing the uploaded bytes.
test "$(git -C "$workspace" rev-parse HEAD)" = "$expected_head"
git -C "$workspace" diff --quiet HEAD -- Formula/dalo.rb
cmp "$workspace/Formula/dalo.rb" "$tap_root/Formula/dalo.rb"
test "$(shasum -a 256 "$tap_root/Formula/dalo.rb" | cut -d ' ' -f 1)" = "$expected_sha"
mkdir -p "$workspace/verified"
cp "$tap_root/Formula/dalo.rb" "$workspace/verified/dalo.rb"
