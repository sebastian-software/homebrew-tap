#!/usr/bin/env bash
# Validate, install, test, and save the exact formula cloned from the local candidate commit.
set -euo pipefail

if [[ $# != 4 ]]; then
  echo 'Usage: verify_formula_candidate.sh <formula> <version> <expected_sha> <expected_head>' >&2
  exit 1
fi

formula="$1"
version="$2"
expected_sha="$3"
expected_head="$4"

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

formula_path="Formula/${formula}.rb"
workspace="${GITHUB_WORKSPACE:?}"
test "$(git -C "$workspace" rev-parse HEAD)" = "$expected_head"
test "$(shasum -a 256 "$workspace/$formula_path" | cut -d ' ' -f 1)" = "$expected_sha"

bash "$workspace/.github/scripts/trust_ci_formula.sh" "$formula"
tap_root="$(brew --repo sebastian-software/tap)"
brew style "$tap_root/$formula_path"
brew audit --strict --online "sebastian-software/tap/${formula}"
brew install "sebastian-software/tap/${formula}"
brew test "sebastian-software/tap/${formula}"

prefix="$(brew --prefix "sebastian-software/tap/${formula}")"
case "$formula" in
  dalo)
    test "$("${prefix}/bin/dalo" --version)" = "dalo ${version}"
    ;;
  mdtheme)
    test "$("${prefix}/bin/mdtheme" --version)" = "$version"
    ;;
  palamedes)
    test "$(PALAMEDES_UPDATE_CHECK=0 "${prefix}/bin/pmds" --version)" = "pmds ${version}"
    PALAMEDES_UPDATE_CHECK=0 PALAMEDES_UI_LOCALE=de "${prefix}/bin/pmds" --help | grep -Fq "Aufruf:"
    ;;
esac

# Detect changes made during validation before choosing the uploaded bytes.
test "$(git -C "$workspace" rev-parse HEAD)" = "$expected_head"
git -C "$workspace" diff --quiet HEAD -- "$formula_path"
cmp "$workspace/$formula_path" "$tap_root/$formula_path"
test "$(shasum -a 256 "$tap_root/$formula_path" | cut -d ' ' -f 1)" = "$expected_sha"

mkdir -p "$workspace/verified"
cp "$tap_root/$formula_path" "$workspace/verified/${formula}.rb"
