#!/usr/bin/env bash
# tests/fm-parent-channel-append-lock.test.sh - the parent channel's append lock
# (fm_parent_channel_guarded_append_file in bin/fm-parent-channel-lib.sh) must
# not outlive a holder that died after taking it. Before the fix the lock was a
# bare mkdir released only on the function's own return paths, so a holder
# killed in between left state/parent-replies.status.append-lock behind and
# every later append waited 2 seconds and returned 1 (the watcher then exited
# non-zero each cycle and merge outcomes never reached the parent channel).
#
# Each case drives the real library in a real process: an empty directory left
# by the older writer, a holder killed with SIGKILL, a live holder that must
# not be taken, a recorded start time that no longer names the live pid (pid
# reuse), and the unchanged append-only prefix rewrite detection.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-parent-channel-append-lock)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
HOLDERS=()

cleanup() {
  local pid
  for pid in ${HOLDERS[@]+"${HOLDERS[@]}"}; do kill -9 "$pid" 2>/dev/null || true; done
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

# Run one guarded append of <line> onto <channel> in a fresh bash process.
append_line() {  # <channel> <line>
  local add
  add=$(mktemp "$TMP_ROOT/add.XXXXXX") || return 1
  printf '%s\n' "$2" > "$add"
  bash -c '
    . "$1/bin/fm-parent-channel-lib.sh"
    fm_parent_channel_guarded_append_file "$2" "$3"
  ' _ "$ROOT" "$1" "$add"
  local rc=$?
  rm -f -- "$add"
  return "$rc"
}

# Start a process that takes <channel>'s append lock through the library and
# then idles, holding it. Sets HOLDER_PID once the lock is visibly held.
start_holder() {  # <channel>
  local ready=$TMP_ROOT/ready.$RANDOM$RANDOM i=0
  bash -c '
    . "$1/bin/fm-parent-channel-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2.append-lock" || exit 1
    : > "$3"
    exec sleep 300
  ' _ "$ROOT" "$1" "$ready" &
  HOLDER_PID=$!
  HOLDERS+=("$HOLDER_PID")
  while [ ! -e "$ready" ]; do
    i=$((i + 1))
    [ "$i" -le 500 ] || fail "the holder never took the append lock"
    sleep 0.02
  done
}

new_channel() {  # <name>
  local dir=$TMP_ROOT/$1
  mkdir -p "$dir"
  printf '%s\n' "$dir/parent-replies.status"
}

test_normal_append_and_prefix_rewrite_detection() {
  local ch rc=0
  ch=$(new_channel normal)
  append_line "$ch" "first" || fail "a first append must succeed"
  append_line "$ch" "second" || fail "a second append must succeed"
  [ "$(cat "$ch")" = "$(printf 'first\nsecond')" ] || fail "appended lines are wrong: $(cat "$ch")"
  [ ! -e "$ch.append-lock" ] && [ ! -L "$ch.append-lock" ] || fail "the lock must be released after an append"
  printf 'X' | dd of="$ch" bs=1 seek=0 conv=notrunc 2>/dev/null
  append_line "$ch" "third" 2>/dev/null || rc=$?
  [ "$rc" -eq 2 ] || fail "a rewritten prefix must return 2, got $rc"
  [ ! -e "$ch.append-lock" ] && [ ! -L "$ch.append-lock" ] || fail "the lock must be released after a rejected append"
  pass "append and prefix-rewrite detection are unchanged and always release the lock"
}

test_empty_lock_directory_from_an_older_writer_is_reclaimed() {
  local ch
  ch=$(new_channel empty)
  : > "$ch"
  mkdir "$ch.append-lock"
  touch -t 202001010000 "$ch.append-lock"
  append_line "$ch" "after-orphan" || fail "an orphaned empty lock directory must be reclaimed"
  [ "$(cat "$ch")" = after-orphan ] || fail "the line was not appended: $(cat "$ch")"
  [ ! -e "$ch.append-lock" ] && [ ! -L "$ch.append-lock" ] || fail "the reclaimed lock must be released"
  pass "an orphaned empty lock directory no longer blocks every later append"
}

test_killed_holder_lock_is_reclaimed() {
  local ch
  ch=$(new_channel killed)
  start_holder "$ch"
  [ -e "$ch.append-lock" ] || fail "the holder must hold the lock"
  kill -9 "$HOLDER_PID"
  wait "$HOLDER_PID" 2>/dev/null || true
  append_line "$ch" "after-kill" || fail "a lock whose holder was killed must be reclaimed"
  [ "$(cat "$ch")" = after-kill ] || fail "the line was not appended: $(cat "$ch")"
  [ ! -e "$ch.append-lock" ] && [ ! -L "$ch.append-lock" ] || fail "the reclaimed lock must be released"
  pass "a lock orphaned by a killed holder is reclaimed by the next append"
}

test_live_holder_is_not_taken() {
  local ch rc=0 start end
  ch=$(new_channel live)
  : > "$ch"
  start_holder "$ch"
  start=$SECONDS
  append_line "$ch" "must-not-land" || rc=$?
  end=$SECONDS
  [ "$rc" -eq 1 ] || fail "an append against a live holder must return 1, got $rc"
  [ "$((end - start))" -le 10 ] || fail "the wait against a live holder must stay bounded"
  [ ! -s "$ch" ] || fail "nothing may be appended while a live holder owns the lock: $(cat "$ch")"
  kill -0 "$HOLDER_PID" 2>/dev/null || fail "the live holder must still be running"
  [ -e "$ch.append-lock" ] || fail "the live holder's lock must be left in place"
  kill -9 "$HOLDER_PID"
  wait "$HOLDER_PID" 2>/dev/null || true
  pass "a live holder keeps its lock and the waiting append fails after a bounded wait"
}

test_reused_pid_is_not_mistaken_for_the_holder() {
  local ch owner
  ch=$(new_channel reuse)
  start_holder "$ch"
  owner=$(readlink "$ch.append-lock") || fail "the held lock must name its owner record"
  [ -f "$owner/pid-start" ] || fail "the holder must record its process start time"
  # The recorded pid is alive, but its recorded start time no longer matches:
  # exactly what a reused pid looks like to the next appender.
  printf '%s\n' 'proc-starttime=1 recorded-before-this-process-existed' > "$owner/pid-start"
  append_line "$ch" "after-reuse" || fail "a recorded start time that no longer matches the live pid must not hold the lock"
  [ "$(cat "$ch")" = after-reuse ] || fail "the line was not appended: $(cat "$ch")"
  kill -9 "$HOLDER_PID"
  wait "$HOLDER_PID" 2>/dev/null || true
  pass "a live pid whose start time differs from the record is reclaimed, not trusted"
}

fm_test_run \
  test_normal_append_and_prefix_rewrite_detection \
  test_empty_lock_directory_from_an_older_writer_is_reclaimed \
  test_killed_holder_lock_is_reclaimed \
  test_live_holder_is_not_taken \
  test_reused_pid_is_not_mistaken_for_the_holder
