#!/usr/bin/env bash
# Validate and save the exact formula cloned from the local candidate commit.
set -euo pipefail
[[ ${1:-} =~ ^palamedes-v[0-9]+\.[0-9]+\.[0-9]+$ ]]
expected_sha="${2:?}"
expected_head="${3:?}"
workspace="${GITHUB_WORKSPACE:?}"
test "$(git -C "$workspace" rev-parse HEAD)" = "$expected_head"
test "$(shasum -a 256 "$workspace/Formula/palamedes.rb" | cut -d ' ' -f 1)" = "$expected_sha"
bash "$workspace/.github/scripts/trust_ci_formula.sh" palamedes
tap_root="$(brew --repo sebastian-software/tap)"
brew style "$tap_root/Formula/palamedes.rb"
brew audit --strict --online sebastian-software/tap/palamedes
brew install sebastian-software/tap/palamedes
brew test sebastian-software/tap/palamedes
installed_bin="$(brew --prefix sebastian-software/tap/palamedes)/bin/pmds"
test "$(PALAMEDES_UPDATE_CHECK=0 "$installed_bin" --version)" = "pmds ${1#palamedes-v}"
PALAMEDES_UPDATE_CHECK=0 PALAMEDES_UI_LOCALE=de "$installed_bin" --help | grep -Fq "Aufruf:"
# Detect changes made during validation before choosing the uploaded bytes.
test "$(git -C "$workspace" rev-parse HEAD)" = "$expected_head"
git -C "$workspace" diff --quiet HEAD -- Formula/palamedes.rb
cmp "$workspace/Formula/palamedes.rb" "$tap_root/Formula/palamedes.rb"
test "$(shasum -a 256 "$tap_root/Formula/palamedes.rb" | cut -d ' ' -f 1)" = "$expected_sha"
mkdir -p "$workspace/verified"
cp "$tap_root/Formula/palamedes.rb" "$workspace/verified/palamedes.rb"
