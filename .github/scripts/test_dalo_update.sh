#!/usr/bin/env bash
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
fixture_root="$(mktemp -d)"
trap 'rm -rf "$fixture_root"' EXIT

# Part 1: Version comparison, stale/equal no-op, upgrade, and rollback logic.
ruby - "$scripts/update_dalo_formula.rb" "$fixture_root" <<'RUBY'
require "fileutils"
require "stringio"

script_path = ARGV.fetch(0)
fixture_root = ARGV.fetch(1)
load script_path

def assert(condition, message)
  raise "Assertion failed: #{message}" unless condition
end

def assert_raises(message)
  raised = false
  begin
    yield
  rescue StandardError
    raised = true
  end
  raise "Expected error: #{message}" unless raised
end

# SemVer 2.0.0 comparison checks.
assert DaloFormulaUpdater.compare_versions("2.2.0", "2.1.0") > 0, "2.2.0 > 2.1.0"
assert DaloFormulaUpdater.compare_versions("2.10.0", "2.2.0") > 0, "2.10.0 > 2.2.0"
assert DaloFormulaUpdater.compare_versions("2.1.0", "2.1.0") == 0, "2.1.0 == 2.1.0"
assert DaloFormulaUpdater.compare_versions("2.0.9", "2.1.0") < 0, "2.0.9 < 2.1.0"
assert DaloFormulaUpdater.compare_versions("2.1.0", "2.1.0-rc.1") > 0, "stable > prerelease"
assert DaloFormulaUpdater.compare_versions("2.1.0-rc.1", "2.1.0") < 0, "prerelease < stable"
assert DaloFormulaUpdater.compare_versions("2.1.0-rc.2", "2.1.0-rc.10") < 0, "numeric prerelease order"
assert DaloFormulaUpdater.compare_versions("2.1.0-1", "2.1.0-alpha") < 0, "numeric < alphanumeric prerelease"
assert DaloFormulaUpdater.compare_versions("2.1.0-alpha", "2.1.0-alpha.1") < 0, "shorter < longer prerelease"

fake_sha_new = "a" * 64
fake_sha_old = "b" * 64
fake_sha_rollback = "c" * 64

initial_formula = DaloFormulaUpdater.render_formula(
  tag: "dalo-v2.1.0",
  version: "2.1.0",
  checksum: fake_sha_old
)

# 1. Stale older release leaves formula untouched without network calls.
stale_dir = File.join(fixture_root, "ruby-stale")
FileUtils.mkdir_p(stale_dir)
stale_formula = File.join(stale_dir, "dalo.rb")
stale_out = File.join(stale_dir, "out")
File.write(stale_formula, initial_formula)
fetches = 0
result = DaloFormulaUpdater.run(
  tag: "dalo-v2.0.0",
  formula_path: stale_formula,
  github_output: stale_out,
  fetcher: ->(_uri) { fetches += 1; raise "Unexpected fetch" },
  stdout: StringIO.new
)
assert result["changed"] == "false", "stale release must not change formula"
assert result["action"] == "stale", "stale release action must be stale"
assert fetches == 0, "stale release must not fetch checksums"
assert File.read(stale_formula) == initial_formula, "stale release must leave formula unchanged"
assert File.read(stale_out).include?("changed=false\n"), "stale release output changed=false"

# 2. Stale prerelease for current stable version leaves formula untouched.
pre_result = DaloFormulaUpdater.run(
  tag: "dalo-v2.1.0-rc.1",
  formula_path: stale_formula,
  github_output: nil,
  fetcher: ->(_uri) { raise "Unexpected fetch" },
  stdout: StringIO.new
)
assert pre_result["changed"] == "false" && pre_result["action"] == "stale", "prerelease of current version is stale"
assert File.read(stale_formula) == initial_formula, "prerelease must leave formula unchanged"

# 3. Equal version is a no-op (even with allow_downgrade=true).
equal_result = DaloFormulaUpdater.run(
  tag: "v2.1.0",
  formula_path: stale_formula,
  allow_downgrade: true,
  github_output: nil,
  fetcher: ->(_uri) { raise "Unexpected fetch" },
  stdout: StringIO.new
)
assert equal_result["changed"] == "false" && equal_result["action"] == "current", "equal version is a no-op"
assert File.read(stale_formula) == initial_formula, "equal version must leave formula unchanged"

# 4. Newer stable release fetches checksum and writes updated formula.
upgrade_dir = File.join(fixture_root, "ruby-upgrade")
FileUtils.mkdir_p(upgrade_dir)
upgrade_formula = File.join(upgrade_dir, "dalo.rb")
upgrade_out = File.join(upgrade_dir, "out")
File.write(upgrade_formula, initial_formula)
fetched_uri = nil
upgrade_result = DaloFormulaUpdater.run(
  tag: "dalo-v2.2.0",
  formula_path: upgrade_formula,
  github_output: upgrade_out,
  fetcher: lambda { |uri|
    fetched_uri = uri.to_s
    "#{fake_sha_new}  dalo-2.2.0-aarch64-apple-darwin.tar.gz\n"
  },
  stdout: StringIO.new
)
assert upgrade_result["changed"] == "true", "upgrade must mark changed=true"
assert upgrade_result["action"] == "upgrade", "upgrade action must be upgrade"
assert upgrade_result["commit_message"] == "Update Dalo to 2.2.0", "upgrade commit message"
assert fetched_uri == "https://github.com/sebastian-software/dalo/releases/download/dalo-v2.2.0/dalo-2.2.0-aarch64-apple-darwin.tar.gz.sha256", "fetched exact checksum URL"
assert File.read(upgrade_formula).include?("dalo-v2.2.0/dalo-2.2.0-aarch64-apple-darwin.tar.gz"), "updated formula URL"
assert File.read(upgrade_formula).include?(fake_sha_new), "updated formula sha256"

# 5. Explicit allow_downgrade permits intentional rollback.
rollback_result = DaloFormulaUpdater.run(
  tag: "dalo-v2.0.0",
  formula_path: upgrade_formula,
  allow_downgrade: true,
  github_output: nil,
  fetcher: ->(_uri) { "#{fake_sha_rollback}  dalo-2.0.0-aarch64-apple-darwin.tar.gz\n" },
  stdout: StringIO.new
)
assert rollback_result["changed"] == "true", "explicit rollback must mark changed=true"
assert rollback_result["action"] == "rollback", "explicit rollback action"
assert rollback_result["commit_message"] == "Rollback Dalo to 2.0.0", "rollback commit message"
assert File.read(upgrade_formula).include?("dalo-v2.0.0/dalo-2.0.0-aarch64-apple-darwin.tar.gz"), "rolled back URL"
assert File.read(upgrade_formula).include?(fake_sha_rollback), "rolled back sha256"

# 6. Bootstrap when Formula/dalo.rb does not exist yet.
bootstrap_formula = File.join(fixture_root, "ruby-bootstrap", "dalo.rb")
FileUtils.mkdir_p(File.dirname(bootstrap_formula))
bootstrap_result = DaloFormulaUpdater.run(
  tag: "dalo-v2.1.0",
  formula_path: bootstrap_formula,
  github_output: nil,
  fetcher: ->(_uri) { "#{fake_sha_old}  dalo-2.1.0-aarch64-apple-darwin.tar.gz\n" },
  stdout: StringIO.new
)
assert bootstrap_result["changed"] == "true" && bootstrap_result["action"] == "bootstrap", "bootstrap creates formula"
assert File.exist?(bootstrap_formula), "bootstrap wrote formula"

# 7. Unparseable existing formula and invalid tags fail closed.
broken_formula = File.join(fixture_root, "ruby-broken.rb")
File.write(broken_formula, "class Dalo < Formula\nend\n")
assert_raises("unparseable formula") do
  DaloFormulaUpdater.run(
    tag: "dalo-v2.2.0",
    formula_path: broken_formula,
    fetcher: ->(_uri) { raise "Unexpected fetch" },
    stdout: StringIO.new
  )
end

assert_raises("invalid tag") do
  DaloFormulaUpdater.parse_tag("dalo-v2.1")
end
assert_raises("trailing dash tag") do
  DaloFormulaUpdater.parse_tag("dalo-v2.1.0-")
end
RUBY

# Part 2: CLI --check-only and no-op verification without network access.
cli_dir="$fixture_root/cli"
mkdir -p "$cli_dir"
cp "$scripts/../../Formula/dalo.rb" "$cli_dir/dalo.rb"
before_sha="$(shasum -a 256 "$cli_dir/dalo.rb" | cut -d ' ' -f 1)"

ruby "$scripts/update_dalo_formula.rb" --formula "$cli_dir/dalo.rb" --github-output "$cli_dir/stale.out" dalo-v1.0.0
grep -Fx 'changed=false' "$cli_dir/stale.out"
grep -Fx 'action=stale' "$cli_dir/stale.out"
test "$(shasum -a 256 "$cli_dir/dalo.rb" | cut -d ' ' -f 1)" = "$before_sha"

ruby "$scripts/update_dalo_formula.rb" --check-only --formula "$cli_dir/dalo.rb" --github-output "$cli_dir/upgrade.out" dalo-v99.0.0
grep -Fx 'changed=true' "$cli_dir/upgrade.out"
grep -Fx 'action=upgrade' "$cli_dir/upgrade.out"
test "$(shasum -a 256 "$cli_dir/dalo.rb" | cut -d ' ' -f 1)" = "$before_sha"

ruby "$scripts/update_dalo_formula.rb" --check-only --allow-downgrade --formula "$cli_dir/dalo.rb" --github-output "$cli_dir/rollback.out" dalo-v1.0.0
grep -Fx 'changed=true' "$cli_dir/rollback.out"
grep -Fx 'action=rollback' "$cli_dir/rollback.out"

# Part 3: Candidate prepare & verify flow (install test before publication).
new_fixture() {
  case_root="$fixture_root/$1"
  mkdir -p "$case_root/source/Formula" "$case_root/source/.github/scripts" "$case_root/bin" "$case_root/prefix/bin"
  cp "$scripts/prepare_dalo_candidate.sh" "$scripts/verify_dalo_candidate.sh" "$scripts/trust_ci_formula.sh" "$case_root/source/.github/scripts/"
  printf 'old dalo formula\n' > "$case_root/source/Formula/dalo.rb"
  git -C "$case_root/source" init -q
  git -C "$case_root/source" config commit.gpgsign false
  git -C "$case_root/source" config core.hooksPath /dev/null
  git -C "$case_root/source" add -- Formula/dalo.rb .github/scripts
  git -C "$case_root/source" -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm old
  export GITHUB_REPOSITORY=sebastian-software/homebrew-tap GITHUB_WORKSPACE="$case_root/source"
  GITHUB_SHA="$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD)"
  export GITHUB_SHA
  export GITHUB_OUTPUT="$case_root/output"
  export TEST_TAP_ROOT="$case_root/tap" TEST_BREW_LOG="$case_root/brew.log" TEST_PREFIX="$case_root/prefix"
  printf 'new dalo candidate\n' > "$case_root/candidate"
  cp "$case_root/candidate" "$GITHUB_WORKSPACE/Formula/dalo.rb"
  cat > "$case_root/bin/brew" <<'BREW'
#!/usr/bin/env bash
set -eu
case "$1" in
  --repo) printf '%s\n' "$TEST_TAP_ROOT" ;;
  --prefix) printf '%s\n' "$TEST_PREFIX" ;;
  trust|style|audit|install|test)
    cmp "$GITHUB_WORKSPACE/Formula/dalo.rb" "$TEST_TAP_ROOT/Formula/dalo.rb"
    printf '%s\n' "$*" >> "$TEST_BREW_LOG" ;;
  *) exit 2 ;;
esac
BREW
  cat > "$TEST_PREFIX/bin/dalo" <<'DALO'
#!/bin/sh
printf 'dalo %s\n' "${TEST_VERSION:-2.2.0}"
DALO
  chmod +x "$case_root/bin/brew" "$TEST_PREFIX/bin/dalo"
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
  local tag="${1:-dalo-v2.2.0}"
  local version="${2:-2.2.0}"
  local action="${3:-upgrade}"
  bash "$scripts/prepare_dalo_candidate.sh" "$tag" "$version" "$action"
  read_outputs
  git clone -q "file://$GITHUB_WORKSPACE" "$TEST_TAP_ROOT"
}

verify() {
  local version="${1:-2.2.0}"
  PATH="$case_root/bin:$PATH" bash "$scripts/verify_dalo_candidate.sh" "$version" "$formula_sha" "$candidate_head"
}

new_fixture upgrade-candidate
prepare dalo-v2.2.0 2.2.0 upgrade
verify 2.2.0
cmp "$case_root/candidate" "$TEST_TAP_ROOT/Formula/dalo.rb"
cmp "$case_root/candidate" "$GITHUB_WORKSPACE/verified/dalo.rb"
test "$commit_message" = "Update Dalo to 2.2.0"
test "$(head -1 "$TEST_BREW_LOG")" = 'trust --formula sebastian-software/tap/dalo'
grep -Fx 'audit --strict --online sebastian-software/tap/dalo' "$TEST_BREW_LOG"
grep -Fx 'install sebastian-software/tap/dalo' "$TEST_BREW_LOG"
grep -Fx 'test sebastian-software/tap/dalo' "$TEST_BREW_LOG"

new_fixture rollback-candidate
prepare dalo-v2.0.0 2.0.0 rollback
TEST_VERSION=2.0.0 verify 2.0.0
test "$commit_message" = "Rollback Dalo to 2.0.0"
cmp "$case_root/candidate" "$GITHUB_WORKSPACE/verified/dalo.rb"

new_fixture old-installed-version
prepare dalo-v2.2.0 2.2.0 upgrade
if TEST_VERSION=2.1.0 verify 2.2.0; then echo 'Wrong Dalo binary version unexpectedly passed' >&2; exit 1; fi
test ! -e "$GITHUB_WORKSPACE/verified/dalo.rb"

new_fixture old-clone
git clone -q "file://$GITHUB_WORKSPACE" "$TEST_TAP_ROOT"
bash "$scripts/prepare_dalo_candidate.sh" dalo-v2.2.0 2.2.0 upgrade
read_outputs
if verify 2.2.0; then echo 'Old clone unexpectedly passed' >&2; exit 1; fi
test ! -e "$TEST_BREW_LOG"

new_fixture foreign-stage
printf 'foreign\n' > "$GITHUB_WORKSPACE/Formula/other.rb"
git -C "$GITHUB_WORKSPACE" add -- Formula/other.rb
if bash "$scripts/prepare_dalo_candidate.sh" dalo-v2.2.0 2.2.0 upgrade; then echo 'Foreign staged file unexpectedly committed' >&2; exit 1; fi
test "$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD)" = "$GITHUB_SHA"

printf 'Dalo downgrade guard, rollback gate, and candidate verification checks passed.\n'
