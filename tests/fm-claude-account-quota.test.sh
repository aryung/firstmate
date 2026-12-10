#!/usr/bin/env bash
# Behavior tests for bin/fm-claude-account-quota.sh: each account declared in
# config/claude-accounts is measured under its own CLAUDE_CONFIG_DIR and its
# quota facts and uncertainty are printed, never a choice.
#
# A fake quota-axi answers from <root>/quota.json, the way the real
# --profile-only read answers from that root's own credential file, and logs
# the root and arguments of every read.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-account-quota)
TOOL="$ROOT/bin/fm-claude-account-quota.sh"

# new_case <name> -> sets CASE HOME_DIR FAKEBIN
new_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  FAKEBIN="$CASE/fakebin"
  mkdir -p "$HOME_DIR/config" "$FAKEBIN" "$CASE/user-home"
  cat > "$FAKEBIN/quota-axi" <<SH
#!/usr/bin/env bash
if [ -z "\${CLAUDE_CONFIG_DIR+x}" ]; then
  printf 'unset %s %s %s\n' "\${QUOTA_AXI_SNAPSHOT-unset}" "\${QUOTA_AXI_CLAUDE_PROFILES-unset}" "\$*" >> '$CASE/reads'
  [ -f '$CASE/shared.json' ] || exit 1
  cat '$CASE/shared.json'
  [ ! -f '$CASE/shared-exit-1' ] || exit 1
  exit 0
fi
printf '%s %s %s\n' "\${CLAUDE_CONFIG_DIR-unset}" "\${QUOTA_AXI_SNAPSHOT-unset}" "\$*" >> '$CASE/reads'
[ ! -f "\$CLAUDE_CONFIG_DIR/sleep" ] || sleep "\$(cat "\$CLAUDE_CONFIG_DIR/sleep")"
[ -f "\$CLAUDE_CONFIG_DIR/quota.json" ] || exit 1
cat "\$CLAUDE_CONFIG_DIR/quota.json"
[ ! -f "\$CLAUDE_CONFIG_DIR/exit-1" ] || exit 1
SH
  chmod +x "$FAKEBIN/quota-axi"
}

# account <dir> <all_models-percent> <all_models-spendPriority> [runway] [model-scope-spendPriority] [usableRunwaySeconds]
# A Claude root whose profile-only read reports these numbers.
account() {
  local dir=$1 pct=$2 sp=$3 runway=${4:-through_reset} model_sp=${5:-} seconds=${6:-}
  mkdir -p "$dir"
  jq -n --argjson pct "$pct" --argjson sp "$sp" --arg runway "$runway" --arg model_sp "$model_sp" --arg seconds "$seconds" '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      quotaSemantics: {
        status: "known",
        effectiveAvailability: ([
          {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
           runway: ({status: $runway} + (if $seconds == "" then {} else {usableRunwaySeconds: ($seconds | tonumber), projectionConfidence: "established"} end)),
           selection: {spendPriority: $sp}}
        ] + (if $model_sp == "" then [] else [
          {scope: "model:opus", status: "known", effectivePercentRemaining: 50,
           runway: {status: "through_reset"}, selection: {spendPriority: ($model_sp | tonumber)}}
        ] end))
      }
    }]
  }' > "$dir/quota.json"
}

# rate_limited_account <dir>: a root whose read the vendor rate-limits, which
# quota-axi reports with exit 1 and a snapshot naming that state.
rate_limited_account() {
  mkdir -p "$1"
  jq -n '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      state: {status: "rate_limited", error: "Claude quota endpoint rate limited"},
      quotaSemantics: {status: "unknown", effectiveAvailability: []}
    }]
  }' > "$1/quota.json"
  : > "$1/exit-1"
}

# RUN_ENV holds extra space-separated NAME=value pairs for the tool's environment.
run_tool() {
  # shellcheck disable=SC2086  # RUN_ENV is split into separate assignments.
  env -i HOME="$CASE/user-home" PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" \
    QUOTA_AXI_SNAPSHOT="$CASE/shared-fixture.json" ${RUN_ENV:-} "$TOOL" "$@" 2>&1
}

assert_no_choice() {
  assert_not_contains "$1" "--account" "the tool must not print a chosen account"
  assert_not_contains "$1" "status: " "the tool must not print a verdict status"
  assert_not_contains "$1" "eligible" "the tool must not judge eligibility"
}

test_two_accounts_print_their_own_rows() {
  local out rc
  new_case two
  account "$CASE/a" 70 0.2
  account "$CASE/b" 60 0.5
  printf '%s\n%s\n' "$CASE/a" "$CASE/b" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "measuring two declared accounts should succeed: $out"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=70%  spendPriority=0.2  runway=through_reset" "account a's own row should be shown"
  assert_contains "$out" "row: $CASE/b  root=$CASE/b  scope=all_models  status=known  remaining=60%  spendPriority=0.5  runway=through_reset" "account b's own row should be shown"
  assert_no_choice "$out"
  assert_grep "$CASE/a unset --provider claude --profile-only --json" "$CASE/reads" "account a should be read in isolation under its own root"
  assert_grep "$CASE/b unset --provider claude --profile-only --json" "$CASE/reads" "account b should be read in isolation under its own root"
  pass "each declared account prints its own quota row, read under its own root"
}

test_the_model_scope_is_printed() {
  local out
  new_case model
  account "$CASE/a" 70 0.2 through_reset 0.9
  printf '%s\n' "$CASE/a" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool --model opus)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=70%  spendPriority=0.2" "the all_models scope applies to the model"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=model:opus  status=known  remaining=50%  spendPriority=0.9" "the model scope should be printed"
  out=$(run_tool)
  assert_not_contains "$out" "scope=model:opus" "a model scope does not apply without --model"
  assert_no_choice "$out"
  pass "a model-specific scope is printed only for that model"
}

test_exhausted_and_unreadable_accounts_print_facts() {
  local out
  new_case gates
  account "$CASE/spent" 0 0.9
  account "$CASE/dry" 40 0.8 exhausted_now
  mkdir -p "$CASE/unread"
  printf '%s\n' "$CASE/spent" "$CASE/dry" "$CASE/unread" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/spent  root=$CASE/spent  scope=all_models  status=known  remaining=0%  spendPriority=0.9  runway=through_reset" "a 0% account prints its facts"
  assert_contains "$out" "row: $CASE/dry  root=$CASE/dry  scope=all_models  status=known  remaining=40%  spendPriority=0.8  runway=exhausted_now" "an exhausted account prints its runway"
  assert_contains "$out" "row: $CASE/unread  root=$CASE/unread  uncertainty: quota-axi could not read this account" "an unreadable account is disclosed uncertainty"
  assert_no_choice "$out"
  pass "exhausted, 0%, and unreadable accounts print facts and uncertainty without a verdict"
}

test_the_claude_read_timeout_is_honored() {
  local out
  new_case timeout
  account "$CASE/slow" 70 0.2
  printf '3\n' > "$CASE/slow/sleep"
  printf '%s\n' "$CASE/slow" > "$HOME_DIR/config/claude-accounts"
  out=$(RUN_ENV="FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=1" run_tool)
  assert_contains "$out" "row: $CASE/slow  root=$CASE/slow  uncertainty: quota-axi could not read this account" \
    "a read slower than FM_CLAUDE_ACCOUNT_QUOTA_SECONDS should be cut off as unreadable"
  out=$(RUN_ENV="FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=1 FM_ACCOUNT_QUOTA_SECONDS=10" run_tool)
  assert_contains "$out" "row: $CASE/slow  root=$CASE/slow  scope=all_models  status=known  remaining=70%" \
    "FM_ACCOUNT_QUOTA_SECONDS should take precedence over FM_CLAUDE_ACCOUNT_QUOTA_SECONDS"
  pass "FM_CLAUDE_ACCOUNT_QUOTA_SECONDS bounds a Claude read unless FM_ACCOUNT_QUOTA_SECONDS overrides it"
}

test_projected_runway_prints_its_seconds() {
  local out
  new_case runway
  account "$CASE/long" 80 0.4 projected_exhaustion "" 241920
  account "$CASE/short" 30 0.9 projected_exhaustion "" 2700
  account "$CASE/unknown" 50 0.5 projected_exhaustion
  printf '%s\n' "$CASE/long" "$CASE/short" "$CASE/unknown" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/long  root=$CASE/long  scope=all_models  status=known  remaining=80%  spendPriority=0.4  runway=projected_exhaustion  usableRunwaySeconds=241920  confidence=established" \
    "a projected exhaustion should carry its runway seconds"
  assert_contains "$out" "row: $CASE/short  root=$CASE/short  scope=all_models  status=known  remaining=30%  spendPriority=0.9  runway=projected_exhaustion  usableRunwaySeconds=2700  confidence=established" \
    "each account should carry its own runway seconds"
  assert_contains "$out" "row: $CASE/unknown  root=$CASE/unknown  scope=all_models  status=known  remaining=50%  spendPriority=0.5  runway=projected_exhaustion  usableRunwaySeconds=-" \
    "a projection without seconds should show that it is missing"
  assert_not_contains "$out" "runway=through_reset  usableRunwaySeconds" "through_reset carries no runway seconds"
  assert_no_choice "$out"
  pass "a projected exhaustion prints each account's own runway seconds and confidence without a verdict"
}

test_a_rate_limited_account_names_the_vendor_reason() {
  local out
  new_case rate-limited
  rate_limited_account "$CASE/limited"
  printf '%s\n' "$CASE/limited" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/limited  root=$CASE/limited  uncertainty: quota unknown (rate_limited: Claude quota endpoint rate limited)" \
    "a rate-limited read should keep quota-axi's own reason, not report an unreadable account"
  assert_not_contains "$out" "could not read" "a rate-limited snapshot is not an unreadable root"
  assert_no_choice "$out"
  pass "a rate-limited account names the vendor's reason"
}

test_ordinary_is_measured_from_the_default_root() {
  local out
  new_case ordinary
  account "$CASE/user-home/.claude" 50 0.3
  printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=50%  spendPriority=0.3" "the ordinary account should be measurable"
  assert_no_choice "$out"
  assert_grep "$CASE/user-home/.claude unset" "$CASE/reads" "ordinary should be read from ~/.claude"
  pass "ordinary is measured from the default ~/.claude root"
}

test_absent_or_malformed_lists_refuse() {
  local out rc
  new_case refuse
  out=$(run_tool); rc=$?
  expect_code 2 "$rc" "an absent list must refuse"
  assert_contains "$out" "declares no config/claude-accounts" "the refusal should name the missing list"
  printf 'relative\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 2 "$rc" "a malformed list must refuse"
  assert_contains "$out" "config/claude-accounts must hold one account per line" "the refusal should name the format"
  assert_absent "$CASE/reads" "a refused list must not read any quota"
  pass "an absent or malformed list refuses before any quota read"
}

# not_set_up_account <dir>: a root whose profile-only read finds no credential file.
not_set_up_account() {
  mkdir -p "$1"
  jq -n '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      notSetUp: true,
      state: {status: "unavailable", error: "Claude profile credentials missing"},
      quotaSemantics: {status: "unknown", effectiveAvailability: []}
    }]
  }' > "$1/quota.json"
  : > "$1/exit-1"
}

# keychain_lane <account-key> <path> <keychain-service> <pct> <sp> [stale]
keychain_lane() {
  local key=$1 path=$2 svc=$3 pct=$4 sp=$5 stale=${6:-false}
  jq -n --arg key "$key" --arg path "$path" --arg svc "$svc" \
    --argjson pct "$pct" --argjson sp "$sp" --argjson stale "$stale" '{
    provider: "claude",
    accountKey: $key,
    accountLocator: {kind: "config-dir", path: $path, keychainService: $svc},
    state: ({status: (if $stale then "stale" else "fresh" end), stale: $stale}),
    quotaSemantics: {
      status: "known",
      effectiveAvailability: [{
        scope: "all_models", status: "known", effectivePercentRemaining: $pct,
        runway: {status: "through_reset"}, selection: {spendPriority: $sp}
      }]
    }
  }'
}

test_keychain_accounts_bind_by_account_locator() {
  local out rc
  new_case keychain-bind
  not_set_up_account "$CASE/user-home/.claude"
  not_set_up_account "$CASE/work"
  account "$CASE/file-acct" 88 0.9
  jq -s '{schemaVersion: 6, providers: .}' \
    <(keychain_lane "profile:ord" "$CASE/user-home/.claude" "Claude Code-credentials" 40 0.2) \
    <(keychain_lane "profile:work" "$CASE/work" "Claude Code-credentials-1234abcd" 75 0.6) \
    > "$CASE/shared.json"
  printf 'ordinary\n%s\n%s\n' "$CASE/work" "$CASE/file-acct" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "Keychain-aware bind should succeed: $out"
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=40%  spendPriority=0.2" \
    "ordinary should bind to the unsuffixed default Keychain item"
  assert_contains "$out" "row: $CASE/work  root=$CASE/work  scope=all_models  status=known  remaining=75%  spendPriority=0.6" \
    "a directory entry should bind to its matching accountLocator lane"
  assert_contains "$out" "row: $CASE/file-acct  root=$CASE/file-acct  scope=all_models  status=known  remaining=88%  spendPriority=0.9" \
    "an account already measured by --profile-only should keep its own reading"
  assert_grep "unset unset $CASE/work:$CASE/file-acct --provider claude --full --json --no-credential-refresh" "$CASE/reads" \
    "shared read should list non-colon directories with --no-credential-refresh"
  assert_no_choice "$out"
  pass "Keychain-held Claude accounts bind unambiguously by accountLocator"
}

test_ordinary_only_keychain_uses_default_read() {
  local out rc
  new_case keychain-ordinary
  not_set_up_account "$CASE/user-home/.claude"
  jq -s '{schemaVersion: 5, providers: .}' \
    <(keychain_lane "profile:ord" "$CASE/user-home/.claude" "Claude Code-credentials" 65 0.4) \
    > "$CASE/shared.json"
  printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "ordinary-only Keychain read should succeed: $out"
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=65%  spendPriority=0.4" \
    "ordinary-only list should bind to the default profile read"
  assert_grep "unset unset unset --provider claude --json --no-credential-refresh" "$CASE/reads" \
    "ordinary-only list should not set QUOTA_AXI_CLAUDE_PROFILES or pass --full"
  pass "an ordinary-only Keychain list measures via the default profile read"
}

test_keychain_isolation_and_uncertainty() {
  local out rc
  new_case keychain-iso
  not_set_up_account "$CASE/unclaimed"
  not_set_up_account "$CASE/ambiguous"
  not_set_up_account "$CASE/stale"
  not_set_up_account "$CASE/odd:dir"
  jq -s '{schemaVersion: 6, providers: .}' \
    <(keychain_lane "profile:amb1" "$CASE/ambiguous" "Claude Code-credentials-1111" 90 0.9) \
    <(keychain_lane "profile:amb2" "$CASE/ambiguous" "Claude Code-credentials-2222" 10 0.1) \
    <(keychain_lane "profile:stale" "$CASE/stale" "Claude Code-credentials-3333" 55 0.5 true) \
    > "$CASE/shared.json"
  printf '%s\n%s\n%s\n%s\n' "$CASE/unclaimed" "$CASE/ambiguous" "$CASE/stale" "$CASE/odd:dir" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "isolation cases should still exit 0: $out"
  assert_contains "$out" "row: $CASE/unclaimed  root=$CASE/unclaimed  uncertainty: no Keychain-aware lane is located at this account" \
    "an unclaimed account must stay unmeasured"
  assert_contains "$out" "row: $CASE/ambiguous  root=$CASE/ambiguous  uncertainty: 2 Keychain-aware lanes claim this account, so none is used" \
    "an ambiguously claimed account must stay unmeasured"
  assert_contains "$out" "row: $CASE/stale  root=$CASE/stale  uncertainty: stale reading served from the quota-axi cache" \
    "a stale bound lane must disclose uncertainty"
  assert_not_contains "$out" "remaining=55%" "a stale lane's cached numbers must not be reported as quota"
  assert_contains "$out" "row: $CASE/odd:dir  root=$CASE/odd:dir  uncertainty: a path containing : cannot be named in QUOTA_AXI_CLAUDE_PROFILES" \
    "a colon path must report that it cannot be listed"

  # A failed shared read reports the shared-read failure while keeping the colon reason.
  rm -f "$CASE/shared.json"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "failed shared read should still exit 0: $out"
  assert_contains "$out" "row: $CASE/unclaimed  root=$CASE/unclaimed  uncertainty: the Keychain-aware quota-axi read returned no valid snapshot" \
    "a failed shared read should report the shared read error"
  assert_contains "$out" "row: $CASE/odd:dir  root=$CASE/odd:dir  uncertainty: a path containing : cannot be named in QUOTA_AXI_CLAUDE_PROFILES" \
    "a colon path keeps its own reason even when the shared read fails"
  pass "Keychain isolation, ambiguity, colon paths, stale lanes, and shared failures are handled"
}

# unusable_file_account <dir> <state-json>: a root whose credential file is
# present but whose token quota-axi cannot use.
unusable_file_account() {
  mkdir -p "$1"
  jq -n --argjson state "$2" '{
    schemaVersion: 5,
    providers: [{provider: "claude", state: $state, quotaSemantics: {status: "unknown", effectiveAvailability: []}}]
  }' > "$1/quota.json"
  : > "$1/exit-1"
}

test_a_stale_credential_file_is_measured_from_the_keychain() {
  local out rc
  new_case keychain-expired
  unusable_file_account "$CASE/user-home/.claude" \
    '{"status":"unavailable","error":"Claude access token expired","authStatus":"expired_refreshable"}'
  unusable_file_account "$CASE/work" '{"status":"auth_required","error":"Claude sign-in required"}'
  jq -s '{schemaVersion: 6, providers: .}' \
    <(keychain_lane "profile:ord" "$CASE/user-home/.claude" "Claude Code-credentials" 40 0.2) \
    <(keychain_lane "profile:work" "$CASE/work" "Claude Code-credentials-1234abcd" 75 0.6) \
    > "$CASE/shared.json"
  printf 'ordinary\n%s\n' "$CASE/work" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "stale credential files should still measure: $out"
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=40%" \
    "an expired file token should be measured from the Keychain lane"
  assert_contains "$out" "row: $CASE/work  root=$CASE/work  scope=all_models  status=known  remaining=75%" \
    "a rejected file token should be measured from the Keychain lane"
  pass "a stale credential file does not hide a live Keychain login"
}

test_ordinary_binds_by_path_without_a_keychain_service() {
  local out
  new_case path-bind
  not_set_up_account "$CASE/user-home/.claude"
  account "$CASE/work" 88 0.9
  jq -s '{schemaVersion: 6, providers: .}' \
    <(keychain_lane "profile:ord" "$CASE/user-home/.claude" "" 33 0.2 | jq 'del(.accountLocator.keychainService)') \
    > "$CASE/shared.json"
  printf 'ordinary\n%s\n' "$CASE/work" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=33%" \
    "without Keychain services, ordinary binds to the lane at ~/.claude"
  pass "ordinary binds by path where quota-axi reports no Keychain service"
}

test_two_accounts_print_their_own_rows
test_the_model_scope_is_printed
test_exhausted_and_unreadable_accounts_print_facts
test_the_claude_read_timeout_is_honored
test_projected_runway_prints_its_seconds
test_a_rate_limited_account_names_the_vendor_reason
test_ordinary_is_measured_from_the_default_root
test_absent_or_malformed_lists_refuse
test_keychain_accounts_bind_by_account_locator
test_ordinary_only_keychain_uses_default_read
test_keychain_isolation_and_uncertainty
test_a_stale_credential_file_is_measured_from_the_keychain
test_ordinary_binds_by_path_without_a_keychain_service

echo "# all fm-claude-account-quota tests passed"
