#!/usr/bin/env bash
# Regression tests for fm-spawn's project worktree initialization entry.
#
# A project may commit an executable .firstmate/worktree-init.
# After the pooled worktree is freshened and before any worker launches, spawn
# runs it with the worktree as cwd.
# These tests drive the real spawn path with a fake terminal and prove that a
# succeeding entry runs once before the launch, a failing or timed-out entry
# refuses the spawn and keeps the worktree, a project without an entry spawns
# as before, and a non-executable or symlinked entry is never run.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-init)

# make_case <name> <id> [entry-mode] [entry-body]
# Builds a project whose origin tip carries .firstmate/worktree-init (mode and
# body as given), so the freshened pool slot contains the entry; entry-mode
# `none` commits no entry and `link` commits a symlink to a script.
make_case() {
  local name=$1 id=$2 mode=${3:-755} body=${4:-} case_dir home project origin pool publisher fakebin initial
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  project="$case_dir/project"
  origin="$case_dir/origin.git"
  pool="$case_dir/pool"
  publisher="$case_dir/publisher"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")

  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  touch "$home/state/.last-watcher-beat"

  git init --quiet -b main "$project"
  printf 'base\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git clone --quiet --bare "$project" "$origin"
  git -C "$project" remote add origin "file://$origin"
  initial=$(git -C "$project" rev-parse HEAD)
  git -C "$project" worktree add --quiet --detach "$pool" "$initial"

  git clone --quiet "file://$origin" "$publisher"
  case "$mode" in
    none)
      printf 'no entry\n' > "$publisher/marker.txt"
      git -C "$publisher" add marker.txt
      ;;
    link)
      mkdir -p "$publisher/.firstmate"
      # shellcheck disable=SC2016 # the entry body is script text, expanded when the entry runs
      printf '#!/bin/sh\necho linked >> "$FM_WORKTREE/init-ran"\n' > "$publisher/.firstmate/real-init"
      chmod 755 "$publisher/.firstmate/real-init"
      ln -s real-init "$publisher/.firstmate/worktree-init"
      git -C "$publisher" add .firstmate
      ;;
    *)
      mkdir -p "$publisher/.firstmate"
      printf '%s\n' "$body" > "$publisher/.firstmate/worktree-init"
      chmod "$mode" "$publisher/.firstmate/worktree-init"
      git -C "$publisher" add .firstmate
      ;;
  esac
  git -C "$publisher" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm entry
  git -C "$publisher" push --quiet origin main

  printf '%s\n' "$case_dir|$home|$project|$pool|$fakebin"
}

read_case_record() {
  IFS='|' read -r _ HOME_DIR PROJECT_DIR POOL_DIR FAKEBIN_DIR <<REC
$1
REC
}

run_spawn() {
  local id=$1
  shift
  fm_test_run_spawn "$HOME_DIR" "$POOL_DIR" "$FAKEBIN_DIR" \
    "$id" "$PROJECT_DIR" "$@"
}

# shellcheck disable=SC2016 # the entry body is script text, expanded when the entry runs
SUCCESS_BODY='#!/bin/sh
{
  echo "pwd=$(pwd -P)"
  echo "task=$FM_TASK_ID kind=$FM_TASK_KIND wt=$FM_WORKTREE project=$FM_PROJECT relaunch=$FM_WORKTREE_INIT_RELAUNCH"
} >> "$FM_WORKTREE/init-ran"
echo "init out"
echo "init err" >&2'

test_successful_entry_runs_once_in_the_worktree() {
  local rec id out status log
  id='wtinit-ok-r1'
  rec=$(make_case ok "$id" 755 "$SUCCESS_BODY")
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a succeeding entry should not stop the spawn"$'\n'"$out"
  assert_contains "$out" "spawned $id" "the spawn did not report success"
  [ "$(grep -c '^pwd=' "$POOL_DIR/init-ran")" = 1 ] || fail "the entry did not run exactly once"
  assert_grep "pwd=$(cd "$POOL_DIR" && pwd -P)" "$POOL_DIR/init-ran" "the entry did not run with the worktree as cwd"
  assert_grep "task=$id kind=ship wt=$POOL_DIR project=$PROJECT_DIR relaunch=0" "$POOL_DIR/init-ran" \
    "the entry did not receive the task environment"
  log="$HOME_DIR/data/$id/worktree-init.log"
  assert_grep 'init out' "$log" "stdout of the entry was not logged"
  assert_grep 'init err' "$log" "stderr of the entry was not logged"
  assert_grep '== exit 0' "$log" "the entry's exit status was not logged"
  [ -e "$HOME_DIR/state/$id.meta" ] || fail "a succeeded initialization should leave the task launched"
  pass "a succeeding entry runs once in the worktree and its output reaches the task record"
}

test_failing_entry_refuses_the_spawn_and_keeps_the_worktree() {
  local rec id out status log
  id='wtinit-fail-r1'
  # shellcheck disable=SC2016 # the entry body is script text, expanded when the entry runs
  rec=$(make_case fail "$id" 755 '#!/bin/sh
echo "partial work" > "$FM_WORKTREE/half-initialized"
echo "init exploded" >&2
exit 7')
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded although the entry failed"
  assert_contains "$out" "failed (exit 7)" "the refusal did not name the exit status"
  assert_contains "$out" "worktree-init.log" "the refusal did not name the log"
  assert_contains "$out" "init exploded" "the refusal did not show the entry's output"
  [ -d "$POOL_DIR" ] || fail "the worktree was deleted after a failed entry"
  assert_grep 'partial work' "$POOL_DIR/half-initialized" "the failed entry's worktree state was not kept"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a worker was recorded despite the failed entry"
  assert_not_contains "$out" "spawned $id" "the spawn reported success"
  log="$HOME_DIR/data/$id/worktree-init.log"
  assert_grep '== exit 7' "$log" "the failing exit status was not logged"
  pass "a failing entry refuses the spawn, keeps the worktree, and names the cause"
}

test_timed_out_entry_refuses_the_spawn() {
  local rec id out status
  id='wtinit-timeout-r1'
  rec=$(make_case timeout "$id" 755 '#!/bin/sh
sleep 30')
  read_case_record "$rec"

  out=$(FM_WORKTREE_INIT_TIMEOUT=1 run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded although the entry timed out"
  assert_contains "$out" "did not finish within 1s" "the refusal did not report the timeout"
  [ -d "$POOL_DIR" ] || fail "the worktree was deleted after a timed-out entry"
  pass "an entry that outlives its bound refuses the spawn"
}

test_project_without_an_entry_spawns_unchanged() {
  local rec id out status
  id='wtinit-none-r1'
  rec=$(make_case none "$id" none)
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a project with no entry should spawn"$'\n'"$out"
  assert_not_contains "$out" ".firstmate/worktree-init" "spawn mentioned an entry that does not exist"
  [ ! -e "$HOME_DIR/data/$id/worktree-init.log" ] || fail "spawn wrote an initialization log with no entry"
  pass "a project without an entry spawns exactly as before"
}

test_non_executable_entry_is_not_run() {
  local rec id out status
  id='wtinit-noexec-r1'
  # shellcheck disable=SC2016 # the entry body is script text, expanded when the entry runs
  rec=$(make_case noexec "$id" 644 '#!/bin/sh
echo ran >> "$FM_WORKTREE/init-ran"')
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a non-executable entry should not stop the spawn"$'\n'"$out"
  [ ! -e "$POOL_DIR/init-ran" ] || fail "a non-executable entry was run"
  assert_contains "$out" "not an executable regular file" "the skip was not reported"
  pass "a non-executable entry is reported and never run"
}

test_symlinked_entry_is_not_run() {
  local rec id out status
  id='wtinit-link-r1'
  rec=$(make_case link "$id" link)
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a symlinked entry should not stop the spawn"$'\n'"$out"
  [ ! -e "$POOL_DIR/init-ran" ] || fail "a symlinked entry was run"
  assert_contains "$out" "not an executable regular file" "the skip was not reported"
  pass "a symlinked entry is reported and never run"
}

test_scout_runs_the_entry_too() {
  local rec id out status
  id='wtinit-scout-r1'
  rec=$(make_case scout "$id" 755 "$SUCCESS_BODY")
  read_case_record "$rec"

  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" "a scout spawn with an entry should succeed"$'\n'"$out"
  assert_grep "task=$id kind=scout" "$POOL_DIR/init-ran" "the scout spawn did not run the entry"
  pass "a scout's worktree is initialized the same way"
}

test_successful_entry_runs_once_in_the_worktree
test_failing_entry_refuses_the_spawn_and_keeps_the_worktree
test_timed_out_entry_refuses_the_spawn
test_project_without_an_entry_spawns_unchanged
test_non_executable_entry_is_not_run
test_symlinked_entry_is_not_run
test_scout_runs_the_entry_too

echo "# all fm-spawn-worktree-init tests passed"
