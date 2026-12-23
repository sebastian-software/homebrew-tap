#!/usr/bin/env bash
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$scripts/../.." && pwd)"
fixture_root="$(mktemp -d)"
trap 'rm -rf "$fixture_root"' EXIT

# Part 1: Verify workflow concurrency isolation, rollback gating, and
# interleaved dispatch scheduling (accounting for superseded pending runs).
ruby - "$repo_root" <<'RUBY'
require "yaml"

repo_root = ARGV.fetch(0)

def assert(condition, message)
  raise "Assertion failed: #{message}" unless condition
end

workflows = %w[update-dalo.yml update-mdtheme.yml update-palamedes.yml].each_with_object({}) do |name, acc|
  path = File.join(repo_root, ".github/workflows", name)
  acc[name] = YAML.safe_load(File.read(path))
end

# Every release workflow must avoid cancelling in-progress runs and must never
# share a concurrency group across formulas.
groups = workflows.transform_values do |wf|
  concurrency = wf.fetch("concurrency")
  assert concurrency["cancel-in-progress"] == false, "cancel-in-progress must be false"
  concurrency.fetch("group").to_s
end

assert groups.values.uniq.length == groups.length, "release workflows must not share concurrency groups: #{groups.inspect}"
assert !groups.values.include?("update-tap-formula"), "legacy shared update-tap-formula group must not remain"
assert groups["update-dalo.yml"].include?("tag_name"), "Dalo concurrency group must be scoped by tag_name"

# main accepts pull requests only. Those need a token that starts the required
# checks, so the job itself gets no write permission for GITHUB_TOKEN.
secret = "${{ secrets.RELEASE_PLEASE_TOKEN }}"
shared_name = "_update-release-formula.yml"
shared_wf = YAML.safe_load(File.read(File.join(repo_root, ".github/workflows", shared_name)))
publishers = { "update-dalo.yml" => workflows["update-dalo.yml"], shared_name => shared_wf }
publishers.each do |name, wf|
  publish = wf.fetch("jobs").fetch("publish")
  assert !publish.key?("permissions"), "#{name}: publish must keep the read-only GITHUB_TOKEN"
  checkout = publish.fetch("steps").find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
  assert checkout.fetch("with")["token"] == secret, "#{name}: publish must push with the release token"
  script = publish.fetch("steps").find { |s| s["run"].to_s.include?("publish_verified_formula.sh") }
  assert script.fetch("env")["GH_TOKEN"] == secret, "#{name}: publish must open pull requests with the release token"
end

# A reusable workflow only sees the secrets its callers hand over.
%w[update-mdtheme.yml update-palamedes.yml].each do |name|
  sync = workflows[name].fetch("jobs").fetch("sync")
  assert sync["uses"] == "./.github/workflows/#{shared_name}", "#{name}: must call the shared updater"
  assert sync.fetch("secrets")["RELEASE_PLEASE_TOKEN"] == secret, "#{name}: must pass the release token"
  assert !sync.key?("permissions"), "#{name}: must keep the read-only GITHUB_TOKEN"
end

# Explicit rollback input must exist only on workflow_dispatch, never repository_dispatch.
dalo_wf = workflows["update-dalo.yml"]
dalo_on = dalo_wf["on"] || dalo_wf.fetch(true)
rollback_input = dalo_on.fetch("workflow_dispatch").fetch("inputs").fetch("allow_downgrade")
assert rollback_input["type"] == "boolean" && rollback_input["default"] == false, "allow_downgrade must default to false"
dalo_update_step = dalo_wf.fetch("jobs").fetch("update").fetch("steps").find { |s| s["id"] == "update" }
allow_downgrade_expr = dalo_update_step.fetch("env").fetch("ALLOW_DOWNGRADE")
assert allow_downgrade_expr.include?("github.event_name == 'workflow_dispatch'"),
       "ALLOW_DOWNGRADE must require workflow_dispatch"
assert !allow_downgrade_expr.include?("client_payload"),
       "ALLOW_DOWNGRADE must never trust repository_dispatch client_payload"

# Evaluate a workflow's concurrency group expression for simulated events.
def resolve_group(template, event)
  if template.include?("client_payload.tag_name")
    tag = event[:tag_name] || "unknown"
    "update-dalo-formula-#{tag}"
  else
    template
  end
end

# Model GitHub Actions concurrency semantics: per group, at most 1 active run
# and 1 pending run; a new arrival while 1 is pending supersedes (cancels) the
# older pending run.
class ConcurrencyScheduler
  attr_reader :active, :pending, :completed, :superseded

  def initialize
    @active = {}
    @pending = {}
    @completed = []
    @superseded = []
  end

  def dispatch(group, run)
    if !@active.key?(group)
      @active[group] = run
    else
      if @pending.key?(group)
        @superseded << @pending[group]
      end
      @pending[group] = run
    end
  end

  def finish(group)
    finished = @active.delete(group)
    raise "No active run in group #{group}" unless finished

    @completed << finished
    if @pending.key?(group)
      @active[group] = @pending.delete(group)
    end
  end

  def drain_all!
    until @active.empty?
      @active.keys.sort.each { |g| finish(g) }
    end
  end
end

# Scenario A: Interleaved dispatches across mdtheme, dalo, and palamedes.
sched = ConcurrencyScheduler.new
mdtheme_group = resolve_group(groups["update-mdtheme.yml"], {})
palamedes_group = resolve_group(groups["update-palamedes.yml"], {})
dalo_220_group = resolve_group(groups["update-dalo.yml"], tag_name: "dalo-v2.2.0")

sched.dispatch(mdtheme_group, id: "mdtheme-1", formula: :mdtheme)
sched.dispatch(dalo_220_group, id: "dalo-2.2.0", formula: :dalo, tag: "dalo-v2.2.0")
sched.dispatch(mdtheme_group, id: "mdtheme-2", formula: :mdtheme)
sched.dispatch(mdtheme_group, id: "mdtheme-3", formula: :mdtheme) # supersedes mdtheme-2
sched.dispatch(palamedes_group, id: "palamedes-1", formula: :palamedes)
sched.dispatch(palamedes_group, id: "palamedes-2", formula: :palamedes)
sched.dispatch(palamedes_group, id: "palamedes-3", formula: :palamedes) # supersedes palamedes-2
sched.drain_all!

completed_ids = sched.completed.map { |r| r[:id] }
superseded_ids = sched.superseded.map { |r| r[:id] }

assert completed_ids.include?("dalo-2.2.0"), "Dalo dispatch must never be displaced by mdtheme/palamedes"
assert completed_ids.include?("mdtheme-3"), "Latest mdtheme run must execute after superseding mdtheme-2"
assert completed_ids.include?("palamedes-3"), "Latest palamedes run must execute after superseding palamedes-2"
assert superseded_ids.sort == %w[mdtheme-2 palamedes-2],
       "Only stateless poll runs for the same formula may be superseded; got #{superseded_ids.inspect}"

# Scenario B: Interleaved Dalo dispatches (active 2.2.0, newer 2.2.1, delayed 2.1.0, duplicate 2.2.1).
dalo_sched = ConcurrencyScheduler.new
dalo_221_group = resolve_group(groups["update-dalo.yml"], tag_name: "dalo-v2.2.1")
dalo_210_group = resolve_group(groups["update-dalo.yml"], tag_name: "dalo-v2.1.0")

dalo_sched.dispatch(dalo_220_group, id: "dalo-2.2.0-a", tag: "dalo-v2.2.0")
dalo_sched.dispatch(dalo_221_group, id: "dalo-2.2.1-a", tag: "dalo-v2.2.1")
dalo_sched.dispatch(dalo_210_group, id: "dalo-2.1.0-stale", tag: "dalo-v2.1.0")
dalo_sched.dispatch(dalo_221_group, id: "dalo-2.2.1-b", tag: "dalo-v2.2.1")
dalo_sched.dispatch(dalo_221_group, id: "dalo-2.2.1-c", tag: "dalo-v2.2.1") # supersedes duplicate 2.2.1-b
dalo_sched.drain_all!

dalo_completed = dalo_sched.completed.map { |r| r[:id] }
dalo_superseded = dalo_sched.superseded.map { |r| r[:id] }
assert dalo_completed.include?("dalo-2.2.1-a") && dalo_completed.include?("dalo-2.2.1-c"),
       "Newer Dalo release must never be displaced by a delayed stale tag"
assert dalo_superseded == ["dalo-2.2.1-b"],
       "Only duplicate pending dispatches for the exact same Dalo tag may be superseded; got #{dalo_superseded.inspect}"
RUBY

# Part 2: Real Git concurrent publish & push-race integration tests.
# The gh stand-in keeps one pull request per update branch next to the bare
# origin. Enabling auto-merge rebases the branch onto main right away, unless
# TEST_BLOCK_MERGE simulates a required check that never passes.
mkdir -p "$fixture_root/bin"
cat > "$fixture_root/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
origin="$(git -C "$GITHUB_WORKSPACE" remote get-url origin)"
prs="$(dirname "$origin")/prs"
mkdir -p "$prs"
command="$1 $2"
arg_after() {
  local wanted="$1" previous=""
  shift
  for arg in "$@"; do
    if [[ "$previous" == "$wanted" ]]; then printf '%s\n' "$arg"; return; fi
    previous="$arg"
  done
}
case "$command" in
  "pr list")
    head="$(arg_after --head "$@")"
    if [[ -f "$prs/$head" && "$(cat "$prs/$head")" == OPEN ]]; then echo "https://example.invalid/pull/$head"; fi
    ;;
  "pr create")
    head="$(arg_after --head "$@")"
    echo OPEN > "$prs/$head"
    echo "create $head $(arg_after --title "$@")" >> "$prs/log"
    echo "https://example.invalid/pull/$head"
    ;;
  "api --silent")
    echo "edit $*" >> "$prs/log"
    ;;
  "pr merge")
    [[ " $* " == *" --auto "* ]]
    head="${3##*/}"
    if [[ "${TEST_BLOCK_MERGE:-false}" == true ]]; then exit 0; fi
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    # Fetch only the refs this merge needs. Cloning would also read objects and
    # branches that other publishers are writing or deleting at the same time.
    git init -q "$work/repo"
    cd "$work/repo"
    git remote add origin "$origin"
    for _ in 1 2 3 4 5 6 7 8; do
      git fetch -q origin "+refs/heads/main:refs/remotes/origin/main" \
        "+refs/heads/$head:refs/remotes/origin/$head"
      git checkout -q -B main origin/main
      git -c core.hooksPath=/dev/null -c commit.gpgsign=false -c user.name=Merge \
        -c user.email=merge@example.invalid cherry-pick "origin/$head" > /dev/null
      if TEST_PR_MERGE=true git push -q origin main 2> /dev/null; then
        git push -q origin ":refs/heads/$head"
        echo MERGED > "$prs/$head"
        exit 0
      fi
    done
    exit 1
    ;;
  "pr view") cat "$prs/${3##*/}" ;;
  *) echo "Unexpected gh call: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$fixture_root/bin/gh"
export PATH="$fixture_root/bin:$PATH"
export PUBLISH_MERGE_ATTEMPTS=2 PUBLISH_MERGE_POLL_SECONDS=0

setup_remote() {
  local case_dir="$fixture_root/$1"
  mkdir -p "$case_dir"
  git init --bare -q -b main "$case_dir/origin.git"
  git clone -q "$case_dir/origin.git" "$case_dir/seed"
  mkdir -p "$case_dir/seed/Formula" "$case_dir/seed/.github/scripts"
  cp "$scripts/update_dalo_formula.rb" "$scripts/publish_verified_formula.sh" "$case_dir/seed/.github/scripts/"
  cat > "$case_dir/seed/Formula/dalo.rb" <<'RUBY'
class Dalo < Formula
  url "https://github.com/sebastian-software/dalo/releases/download/dalo-v2.1.0/dalo-2.1.0-aarch64-apple-darwin.tar.gz"
  sha256 "1111111111111111111111111111111111111111111111111111111111111111"
end
RUBY
  cat > "$case_dir/seed/Formula/mdtheme.rb" <<'RUBY'
class Mdtheme < Formula
  url "https://github.com/sebastian-software/mdtheme/releases/download/mdtheme-v0.4.1/mdtheme.tar.gz"
end
RUBY
  git -C "$case_dir/seed" add Formula .github/scripts
  git -C "$case_dir/seed" -c core.hooksPath=/dev/null -c commit.gpgsign=false \
    -c user.name=Seed -c user.email=seed@example.invalid commit -qm "Initial tap"
  git -C "$case_dir/seed" push -q origin main
  # Mirror the repository ruleset: only a pull request merge may update main.
  cat > "$case_dir/origin.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
while read -r _ _ ref; do
  if [[ "$ref" == refs/heads/main && "${TEST_PR_MERGE:-false}" != true ]]; then
    echo "Changes must be made through a pull request." >&2
    exit 1
  fi
done
HOOK
  chmod +x "$case_dir/origin.git/hooks/pre-receive"
  printf '%s\n' "$case_dir"
}

clone_work() {
  git clone -q "$1" "$2"
  git -C "$2" config commit.gpgsign false
  git -C "$2" config core.hooksPath /dev/null
}

# Test 2.1: Three concurrent publishers (dalo, mdtheme, palamedes) racing from the same base commit.
race_dir="$(setup_remote concurrent-push)"
clone_work "$race_dir/origin.git" "$race_dir/work-dalo"
clone_work "$race_dir/origin.git" "$race_dir/work-mdtheme"
clone_work "$race_dir/origin.git" "$race_dir/work-palamedes"

mkdir -p "$race_dir/artifacts"
cat > "$race_dir/artifacts/dalo.rb" <<'RUBY'
class Dalo < Formula
  url "https://github.com/sebastian-software/dalo/releases/download/dalo-v2.2.0/dalo-2.2.0-aarch64-apple-darwin.tar.gz"
  sha256 "2222222222222222222222222222222222222222222222222222222222222222"
end
RUBY
cat > "$race_dir/artifacts/mdtheme.rb" <<'RUBY'
class Mdtheme < Formula
  url "https://github.com/sebastian-software/mdtheme/releases/download/mdtheme-v0.5.0/mdtheme.tar.gz"
end
RUBY
cat > "$race_dir/artifacts/palamedes.rb" <<'RUBY'
class Palamedes < Formula
  url "https://github.com/sebastian-software/palamedes/releases/download/palamedes-v2.7.0/palamedes.tar.gz"
end
RUBY

dalo_sha="$(shasum -a 256 "$race_dir/artifacts/dalo.rb" | cut -d ' ' -f 1)"
mdtheme_sha="$(shasum -a 256 "$race_dir/artifacts/mdtheme.rb" | cut -d ' ' -f 1)"
palamedes_sha="$(shasum -a 256 "$race_dir/artifacts/palamedes.rb" | cut -d ' ' -f 1)"

(
  GITHUB_WORKSPACE="$race_dir/work-dalo" \
  DALO_TAG=dalo-v2.2.0 \
  PUBLISH_RETRY_BASE_SECONDS=0 \
  PUBLISH_MAX_ATTEMPTS=8 \
  bash "$scripts/publish_verified_formula.sh" dalo "$race_dir/artifacts/dalo.rb" "$dalo_sha" "Update Dalo to 2.2.0"
) &
pid_dalo=$!

(
  GITHUB_WORKSPACE="$race_dir/work-mdtheme" \
  PUBLISH_RETRY_BASE_SECONDS=0 \
  PUBLISH_MAX_ATTEMPTS=8 \
  bash "$scripts/publish_verified_formula.sh" mdtheme "$race_dir/artifacts/mdtheme.rb" "$mdtheme_sha" "Update verified mdtheme formula"
) &
pid_mdtheme=$!

(
  GITHUB_WORKSPACE="$race_dir/work-palamedes" \
  PUBLISH_RETRY_BASE_SECONDS=0 \
  PUBLISH_MAX_ATTEMPTS=8 \
  bash "$scripts/publish_verified_formula.sh" palamedes "$race_dir/artifacts/palamedes.rb" "$palamedes_sha" "Update verified palamedes formula"
) &
pid_palamedes=$!

wait "$pid_dalo"
wait "$pid_mdtheme"
wait "$pid_palamedes"

git clone -q "$race_dir/origin.git" "$race_dir/verify"
cmp "$race_dir/artifacts/dalo.rb" "$race_dir/verify/Formula/dalo.rb"
cmp "$race_dir/artifacts/mdtheme.rb" "$race_dir/verify/Formula/mdtheme.rb"
cmp "$race_dir/artifacts/palamedes.rb" "$race_dir/verify/Formula/palamedes.rb"
test "$(git -C "$race_dir/verify" rev-list --count HEAD)" = 4

# Test 2.2: Deterministic stale Dalo publish after a newer Dalo release already landed.
cat > "$race_dir/artifacts/dalo-221.rb" <<'RUBY'
class Dalo < Formula
  url "https://github.com/sebastian-software/dalo/releases/download/dalo-v2.2.1/dalo-2.2.1-aarch64-apple-darwin.tar.gz"
  sha256 "3333333333333333333333333333333333333333333333333333333333333333"
end
RUBY
dalo_221_sha="$(shasum -a 256 "$race_dir/artifacts/dalo-221.rb" | cut -d ' ' -f 1)"

GITHUB_WORKSPACE="$race_dir/work-dalo" \
DALO_TAG=dalo-v2.2.1 \
PUBLISH_RETRY_BASE_SECONDS=0 \
bash "$scripts/publish_verified_formula.sh" dalo "$race_dir/artifacts/dalo-221.rb" "$dalo_221_sha" "Update Dalo to 2.2.1"

head_at_221="$(git -C "$race_dir/origin.git" rev-parse refs/heads/main)"

# Now an older in-flight 2.2.0 publish arrives without ALLOW_DOWNGRADE; it must skip cleanly.
GITHUB_WORKSPACE="$race_dir/work-mdtheme" \
DALO_TAG=dalo-v2.2.0 \
ALLOW_DOWNGRADE=false \
PUBLISH_RETRY_BASE_SECONDS=0 \
bash "$scripts/publish_verified_formula.sh" dalo "$race_dir/artifacts/dalo.rb" "$dalo_sha" "Update Dalo to 2.2.0"

test "$(git -C "$race_dir/origin.git" rev-parse refs/heads/main)" = "$head_at_221"

# Test 2.3: Explicit maintainer rollback (ALLOW_DOWNGRADE=true) publishes cleanly.
GITHUB_WORKSPACE="$race_dir/work-mdtheme" \
DALO_TAG=dalo-v2.2.0 \
ALLOW_DOWNGRADE=true \
PUBLISH_RETRY_BASE_SECONDS=0 \
bash "$scripts/publish_verified_formula.sh" dalo "$race_dir/artifacts/dalo.rb" "$dalo_sha" "Rollback Dalo to 2.2.0"

git -C "$race_dir/verify" pull -q --ff-only origin main
cmp "$race_dir/artifacts/dalo.rb" "$race_dir/verify/Formula/dalo.rb"

# Test 2.4: Tampered artifact SHA mismatch is rejected before touching git.
if GITHUB_WORKSPACE="$race_dir/work-dalo" \
  DALO_TAG=dalo-v2.2.1 \
  bash "$scripts/publish_verified_formula.sh" dalo "$race_dir/artifacts/dalo-221.rb" "0000000000000000000000000000000000000000000000000000000000000000" "Update Dalo to 2.2.1" \
  2>"$race_dir/sha-mismatch.err"; then
  echo 'Tampered SHA unexpectedly published' >&2
  exit 1
fi

# Test 2.5: Non-race remote rejection fails fast instead of succeeding.
reject_dir="$(setup_remote non-race-rejection)"
cat > "$reject_dir/origin.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
echo "branch protection rejected push" >&2
exit 1
HOOK
chmod +x "$reject_dir/origin.git/hooks/pre-receive"
clone_work "$reject_dir/origin.git" "$reject_dir/work"
if GITHUB_WORKSPACE="$reject_dir/work" \
  PUBLISH_RETRY_BASE_SECONDS=0 \
  bash "$scripts/publish_verified_formula.sh" mdtheme "$race_dir/artifacts/mdtheme.rb" "$mdtheme_sha" "Update verified mdtheme formula" \
  2>"$reject_dir/hook.err"; then
  echo 'Rejected remote push unexpectedly succeeded' >&2
  exit 1
fi
grep -Fq 'branch protection rejected push' "$reject_dir/hook.err"

# Test 2.6: A blocked pull request fails the run, an older release never replaces
# the pending one, and a newer release takes over the same pull request.
pending_dir="$(setup_remote pending-pull-request)"
clone_work "$pending_dir/origin.git" "$pending_dir/work"
publish_dalo() {
  GITHUB_WORKSPACE="$pending_dir/work" DALO_TAG="dalo-v$1" PUBLISH_RETRY_BASE_SECONDS=0 \
    bash "$scripts/publish_verified_formula.sh" dalo "$2" "$3" "Update Dalo to $1"
}
pending_formula() { git -C "$pending_dir/origin.git" show "update-dalo-formula:Formula/dalo.rb"; }

if TEST_BLOCK_MERGE=true publish_dalo 2.2.1 "$race_dir/artifacts/dalo-221.rb" "$dalo_221_sha" \
  2>"$pending_dir/blocked.err"; then
  echo 'Unmerged pull request unexpectedly reported success' >&2
  exit 1
fi
grep -Fq 'was not merged in time' "$pending_dir/blocked.err"

publish_dalo 2.2.0 "$race_dir/artifacts/dalo.rb" "$dalo_sha"
pending_formula | cmp - "$race_dir/artifacts/dalo-221.rb"

sed 's/2\.2\.1/2.3.0/g' "$race_dir/artifacts/dalo-221.rb" > "$pending_dir/dalo-230.rb"
dalo_230_sha="$(shasum -a 256 "$pending_dir/dalo-230.rb" | cut -d ' ' -f 1)"
publish_dalo 2.3.0 "$pending_dir/dalo-230.rb" "$dalo_230_sha"
git -C "$pending_dir/origin.git" show main:Formula/dalo.rb | cmp - "$pending_dir/dalo-230.rb"
test "$(grep -c '^create' "$pending_dir/prs/log")" = 1
grep -Fq 'title=Update Dalo to 2.3.0' "$pending_dir/prs/log"

printf 'Release concurrency isolation, interleaved dispatch simulation, and concurrent Git publish checks passed.\n'
