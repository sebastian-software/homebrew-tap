#!/usr/bin/env bash
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
fixture_root="$(mktemp -d)"
trap 'rm -rf "$fixture_root"' EXIT

new_fixture() {
  local name="$1"
  local formula="$2"
  local mode="${3:-tracked}"
  case_root="$fixture_root/${formula}-${name}"
  mkdir -p "$case_root/source/Formula" "$case_root/source/.github/scripts" "$case_root/bin" "$case_root/prefix/bin"
  cp "$scripts/prepare_formula_candidate.sh" "$scripts/verify_formula_candidate.sh" "$scripts/trust_ci_formula.sh" "$case_root/source/.github/scripts/"
  if [[ "$mode" == tracked ]]; then
    printf 'old committed formula\n' > "$case_root/source/Formula/${formula}.rb"
  fi
  git -C "$case_root/source" init -q
  git -C "$case_root/source" config commit.gpgsign false
  git -C "$case_root/source" config core.hooksPath /dev/null
  git -C "$case_root/source" add -- .github/scripts
  if [[ -f "$case_root/source/Formula/${formula}.rb" ]]; then
    git -C "$case_root/source" add -- "Formula/${formula}.rb"
  fi
  git -C "$case_root/source" -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm old
  export GITHUB_REPOSITORY=sebastian-software/homebrew-tap GITHUB_WORKSPACE="$case_root/source"
  GITHUB_SHA="$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD)"
  export GITHUB_SHA GITHUB_OUTPUT="$case_root/output"
  export TEST_TAP_ROOT="$case_root/tap" TEST_BREW_LOG="$case_root/brew.log" TEST_PREFIX="$case_root/prefix" TEST_FORMULA="$formula"
  printf 'new release candidate\n' > "$case_root/candidate"
  cp "$case_root/candidate" "$GITHUB_WORKSPACE/Formula/${formula}.rb"

  cat > "$case_root/bin/brew" <<'BREW'
#!/usr/bin/env bash
set -eu
case "$1" in
  --repo) printf '%s\n' "$TEST_TAP_ROOT" ;;
  --prefix) printf '%s\n' "$TEST_PREFIX" ;;
  trust|style|audit|install|test)
    cmp "$GITHUB_WORKSPACE/Formula/${TEST_FORMULA}.rb" "$TEST_TAP_ROOT/Formula/${TEST_FORMULA}.rb"
    printf '%s\n' "$*" >> "$TEST_BREW_LOG" ;;
  *) exit 2 ;;
esac
BREW
  cat > "$TEST_PREFIX/bin/mdtheme" <<'MDTHEME'
#!/bin/sh
printf '%s\n' "${TEST_VERSION:-0.5.0}"
MDTHEME
  cat > "$TEST_PREFIX/bin/pmds" <<'PMDS'
#!/bin/sh
if [ "$1" = "--version" ]; then
  printf 'pmds %s\n' "${TEST_VERSION:-2.7.0}"
elif [ "$1" = "--help" ] && [ "${PALAMEDES_UI_LOCALE:-}" = "de" ]; then
  printf 'Aufruf: pmds\n'
else
  exit 1
fi
PMDS
  chmod +x "$case_root/bin/brew" "$TEST_PREFIX/bin/mdtheme" "$TEST_PREFIX/bin/pmds"
}

read_outputs() {
  while IFS='=' read -r key value; do
    case "$key" in
      candidate_head) candidate_head="$value" ;;
      formula_sha) formula_sha="$value" ;;
      commit_message) commit_message="$value" ;;
    esac
  done < "$GITHUB_OUTPUT"
}

prepare() {
  bash "$scripts/prepare_formula_candidate.sh" "$1" "$2"
  read_outputs
  git clone -q "file://$GITHUB_WORKSPACE" "$TEST_TAP_ROOT"
}

verify() {
  PATH="$case_root/bin:$PATH" bash "$scripts/verify_formula_candidate.sh" "$1" "$2" "$formula_sha" "$candidate_head"
}

for spec in "mdtheme:0.5.0:0.4.0" "palamedes:2.7.0:2.6.0"; do
  IFS=':' read -r formula version stale_version <<< "$spec"

  new_fixture initial-untracked "$formula" untracked
  prepare "$formula" "$version"
  verify "$formula" "$version"
  cmp "$case_root/candidate" "$TEST_TAP_ROOT/Formula/${formula}.rb"
  cmp "$case_root/candidate" "$GITHUB_WORKSPACE/verified/${formula}.rb"
  test "$(head -1 "$TEST_BREW_LOG")" = "trust --formula sebastian-software/tap/${formula}"
  grep -Fx "audit --strict --online sebastian-software/tap/${formula}" "$TEST_BREW_LOG"
  grep -Fx "install sebastian-software/tap/${formula}" "$TEST_BREW_LOG"
  grep -Fx "test sebastian-software/tap/${formula}" "$TEST_BREW_LOG"

  new_fixture candidate "$formula" tracked
  prepare "$formula" "$version"
  verify "$formula" "$version"
  cmp "$case_root/candidate" "$GITHUB_WORKSPACE/verified/${formula}.rb"
  git -C "$GITHUB_WORKSPACE" diff --quiet -- "Formula/${formula}.rb"

  new_fixture old-clone "$formula" tracked
  git clone -q "file://$GITHUB_WORKSPACE" "$TEST_TAP_ROOT"
  bash "$scripts/prepare_formula_candidate.sh" "$formula" "$version"
  read_outputs
  if verify "$formula" "$version"; then echo "Old clone unexpectedly passed for ${formula}" >&2; exit 1; fi
  test ! -e "$TEST_BREW_LOG"
  test ! -e "$GITHUB_WORKSPACE/verified/${formula}.rb"

  new_fixture changed-bytes "$formula" tracked
  prepare "$formula" "$version"
  printf 'changed after commit\n' >> "$TEST_TAP_ROOT/Formula/${formula}.rb"
  if verify "$formula" "$version"; then echo "Modified tap unexpectedly passed for ${formula}" >&2; exit 1; fi
  test ! -e "$TEST_BREW_LOG"
  test ! -e "$GITHUB_WORKSPACE/verified/${formula}.rb"

  new_fixture old-installed-version "$formula" tracked
  prepare "$formula" "$version"
  if TEST_VERSION="$stale_version" verify "$formula" "$version"; then echo "Old version unexpectedly passed for ${formula}" >&2; exit 1; fi
  test ! -e "$GITHUB_WORKSPACE/verified/${formula}.rb"

  new_fixture foreign-stage "$formula" tracked
  printf 'foreign\n' > "$GITHUB_WORKSPACE/Formula/other.rb"
  git -C "$GITHUB_WORKSPACE" add -- Formula/other.rb
  if bash "$scripts/prepare_formula_candidate.sh" "$formula" "$version"; then echo "Foreign staged file unexpectedly committed for ${formula}" >&2; exit 1; fi
  test "$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD)" = "$GITHUB_SHA"
done

printf 'Shared formula candidate identity, bootstrap, validation, upload bytes, and rejection checks passed.\n'
