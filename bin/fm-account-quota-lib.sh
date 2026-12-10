#!/usr/bin/env bash
# fm-account-quota-lib.sh - the single owner of measuring each account a home
# declares in a runner's account list (config/claude-accounts or
# config/codex-accounts), in isolation, and printing each one's quota facts.
# Sourced by bin/fm-claude-account-quota.sh and bin/fm-codex-account-quota.sh,
# which own only their argument parsing.
#
# fm_account_quota_measure <harness> <config-dir>
# The one read of every declared entry, in file order, that both the report
# below and bin/fm-dispatch-resolve.sh consume, so no second measurement path
# exists. Prints one JSON object per line, {account, root, snapshot} for a read
# that returned a valid snapshot or {account, root, error} for one that did not;
# a row the Keychain-aware read below could not answer, or answered only from
# cache, also carries `unbound`, the reason.
# Returns 0 on success, 3 (nothing printed) when quota-axi is not installed,
# and 2, with one error, for a missing jq, an absent list, or a list that
# bin/fm-worker-account-lib.sh refuses.
#
# fm_account_quota_report <harness> <config-dir> <model>
# For every declared entry, in file order, runs
#   <VAR>=<root> quota-axi --provider <harness> --profile-only --json
# where <VAR> is CLAUDE_CONFIG_DIR or CODEX_HOME and <root> is the entry's own
# directory, or ~/.claude or ~/.codex for `ordinary`. --profile-only reads only
# that root's credential file (no Keychain, refresh, fallback, or cache), so
# each row is that account's own quota and never the ambient account's; a root
# quota-axi cannot read there is reported unmeasured, except as the Claude
# Keychain paragraph below describes. QUOTA_AXI_SNAPSHOT is removed from
# each read so a fixture for one account cannot answer for all. quota-axi exits
# nonzero when it cannot measure a provider, for example when the vendor
# rate-limits the quota endpoint, yet still prints a valid snapshot naming that
# state; such a snapshot is kept, so the account is reported unmeasured with the
# vendor's own reason rather than as an unreadable root.
#
# A Claude login kept in the macOS Keychain has no credential file, or leaves a
# stale one behind, so its --profile-only row is marked notSetUp, names an
# expired access token (authStatus expired_refreshable), or is auth_required.
# When harness is claude and at least one bindable entry's row is one of those,
# fm_account_quota_measure makes one more read for every declared directory at
# once:
#   env -u CLAUDE_CONFIG_DIR -u CLAUDE_SECURESTORAGE_CONFIG_DIR \
#     -u CLAUDE_CODE_OAUTH_TOKEN -u QUOTA_AXI_CLAUDE_SWAP -u QUOTA_AXI_SNAPSHOT \
#     QUOTA_AXI_CLAUDE_PROFILES=<declared directories joined by ':'> \
#     quota-axi --provider claude --full --json --no-credential-refresh
# quota-axi reports one lane per profile there (the default profile, which is
# `ordinary`, plus each listed directory), each read only from its own store,
# and --full names each lane's accountLocator. Such an entry takes the one
# lane whose locator selects it: for `ordinary`, the lane whose keychainService
# is the unsuffixed `Claude Code-credentials` item (or, where quota-axi reports
# no keychainService, the lane at ~/.claude); for a directory, the lane whose
# path equals the entry and whose keychainService is not that default item.
# When no declared directory can be listed, such as a list holding only
# `ordinary`, the read drops QUOTA_AXI_CLAUDE_PROFILES and --full instead: with
# every profile selector and token unset, the one profile quota-axi reads is the
# default one, which is how `ordinary` launches, so `ordinary` takes that read's
# single claude row. An entry that no lane, or more than one lane, claims keeps
# its --profile-only row plus an uncertainty line saying why, and is never answered
# from another lane or the ambient account. A directory containing ':' cannot
# be listed and stays unmeasured with that reason. Entries --profile-only
# already measured keep that reading. The read never passes
# --allow-keychain-prompt, so it opens a Keychain item only under the grant
# quota-axi recorded when the operator once approved that item with
# `quota-axi --allow-keychain-prompt`; an item without that grant reports
# quota-axi's own keychain-access reason instead of prompting. A lane served
# stale from quota-axi's cache binds with no scopes and unknown quota, plus an
# uncertainty line saying so, so its cached numbers never gate or rank.
#
# Each entry binds to its own snapshot's <harness> row and to the scopes that
# bound <model>: all_models/all_products plus model:<id> and product:<id> for
# the bare id. This prints facts only; it never judges eligibility or picks an
# account. bin/fm-dispatch-resolve.sh applies its gates and spendPriority
# ranking to the measurement and names the --account to pass; without the typed
# resolver, the quota-array-dispatch skill applies them to these rows.
#
# Output (stdout, TOON-style block), one or more lines per declared entry in
# file order:
#   <harness>-account-quota:
#     row: <entry>  root=<dir>  scope=<scope>  status=..  remaining=..%  spendPriority=..  runway=..  usableRunwaySeconds=..  confidence=..
#     row: <entry>  root=<dir>  uncertainty: <why this account is not fully measured>
#   usableRunwaySeconds is that scope's own runway time from the same snapshot,
#   printed whenever quota-axi reports it and always for projected_exhaustion,
#   where `-` means the snapshot gave no finite time. confidence is the
#   runway's projectionConfidence, the default TOON's confidence column.
#   Uncertainty names a failed or invalid read, quota-axi's own unknown or
#   rate-limited state and reason, a missing <harness> row, no applicable
#   scope, or why the Keychain-aware read left the entry unbound. A missing quota-axi prints `error: quota-axi not installed` in the
#   block. Readings return 0. Returns 2, with one error, for a missing jq, an
#   absent list, or a list that bin/fm-worker-account-lib.sh refuses, which is
#   actionable, never selected around.
#
# Data only: this never launches a runner, checks a sign-in, writes a
# credential, or changes any home or account file. bin/fm-spawn.sh runs the
# sign-in check for the account a launch names.
#
# FM_ACCOUNT_QUOTA_SECONDS bounds each read (default 60); for Claude, the older
# FM_CLAUDE_ACCOUNT_QUOTA_SECONDS is honored when FM_ACCOUNT_QUOTA_SECONDS is unset.

# shellcheck source=bin/fm-worker-account-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-quota-axi-lib.sh"

fm_account_quota_measure() {
  local harness=$1 config=$2 file var listed work entry root error rc=0 seconds=60
  [ "$harness" != claude ] || seconds=${FM_CLAUDE_ACCOUNT_QUOTA_SECONDS:-60}
  seconds=${FM_ACCOUNT_QUOTA_SECONDS:-$seconds}
  file=$(fm_worker_account_list_file "$harness") || {
    printf 'error: %s has no declared account list\n' "$harness" >&2
    return 2
  }
  var=$(fm_worker_account_root_var "$harness")
  command -v jq >/dev/null 2>&1 || { printf 'error: jq is required\n' >&2; return 2; }
  listed=$(fm_worker_account_list "$harness" "$config") || return 2
  [ -n "$listed" ] || {
    printf 'error: this home declares no config/%s; there is nothing to measure\n' "$file" >&2
    return 2
  }
  command -v quota-axi >/dev/null 2>&1 || return 3

  work=$(mktemp -d "${TMPDIR:-/tmp}/fm-$harness-account-quota.XXXXXX") || {
    printf 'error: cannot create a scratch directory\n' >&2
    return 2
  }

  # Every entry becomes {account, root, snapshot} or {account, root, error}.
  : > "$work/accounts.jsonl"
  while IFS= read -r entry; do
    root=$entry
    [ "$entry" != ordinary ] || root="${HOME:?HOME is required to measure the ordinary account}/.$harness"
    error=
    if fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT "$var=$root" \
        quota-axi --provider "$harness" --profile-only --json > "$work/snapshot.json" 2>/dev/null </dev/null; then
      fm_quota_json_valid < "$work/snapshot.json" || error="quota-axi returned an invalid snapshot"
    elif ! fm_quota_json_valid < "$work/snapshot.json"; then
      error="quota-axi could not read this account"
    fi
    if [ -n "$error" ]; then
      jq -cn --arg account "$entry" --arg root "$root" --arg error "$error" '{account: $account, root: $root, error: $error}'
    else
      jq -c --arg account "$entry" --arg root "$root" '{account: $account, root: $root, snapshot: .}' "$work/snapshot.json"
    fi >> "$work/accounts.jsonl" || {
      printf 'error: cannot record the quota reading for %s\n' "$entry" >&2
      rc=2
      break
    }
  done <<< "$listed"

  # A Claude entry whose credential file is absent or stale may still be signed
  # in through the macOS Keychain, which --profile-only never opens.
  if [ "$rc" -eq 0 ] && [ "$harness" = claude ]; then
    local jq_file_unusable profiles mode shared_error
    local -a read_args
    jq_file_unusable='def file_unusable:
      .snapshot and ([.snapshot.providers[]? | select(.provider == "claude")] | first |
        .notSetUp == true or .state.authStatus == "expired_refreshable" or .state.status == "auth_required");'
    if [ -n "$(jq -r "$jq_file_unusable"' select(file_unusable and (.account == "ordinary" or ((.account | contains(":")) | not))) | .account' "$work/accounts.jsonl")" ]; then
      profiles=
      while IFS= read -r entry; do
        case "$entry" in
          /*:*) ;;
          /*) profiles="${profiles:+$profiles:}$entry" ;;
        esac
      done <<< "$listed"
      if [ -n "$profiles" ]; then
        mode=profiles
        read_args=(env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_SWAP \
          -u CLAUDE_CONFIG_DIR -u CLAUDE_SECURESTORAGE_CONFIG_DIR -u CLAUDE_CODE_OAUTH_TOKEN \
          QUOTA_AXI_CLAUDE_PROFILES="$profiles" \
          quota-axi --provider claude --full --json --no-credential-refresh)
      else
        mode=default
        read_args=(env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_SWAP \
          -u QUOTA_AXI_CLAUDE_PROFILES -u CLAUDE_CONFIG_DIR -u CLAUDE_SECURESTORAGE_CONFIG_DIR -u CLAUDE_CODE_OAUTH_TOKEN \
          quota-axi --provider claude --json --no-credential-refresh)
      fi
      shared_error=
      fm_run_timed "$seconds" "${read_args[@]}" > "$work/shared.json" 2>/dev/null </dev/null || true
      if ! fm_quota_json_valid < "$work/shared.json"; then
        shared_error="the Keychain-aware quota-axi read returned no valid snapshot"
        printf '{"providers": []}\n' > "$work/shared.json"
      fi
      if jq -c --slurpfile shared "$work/shared.json" --arg error "$shared_error" --arg mode "$mode" \
        --arg home "${HOME:-}" "$jq_file_unusable"'
        [$shared[0].providers[]? | select(.provider == "claude")] as $rows |
        [$rows[] | select((.accountLocator | type) == "object" and .accountLocator.kind == "config-dir")] as $lanes |
        ([$lanes[].accountLocator.keychainService | strings] | length > 0) as $keychains |
        def claimed($e):
          if $mode == "default" then (if $e == "ordinary" then $rows else [] end)
          elif $e == "ordinary" then
            [$lanes[] | select(if $keychains then .accountLocator.keychainService == "Claude Code-credentials"
              else .accountLocator.path == ($home + "/.claude") end)]
          else [$lanes[] | select(.accountLocator.path == $e and .accountLocator.keychainService != "Claude Code-credentials")] end;
        if file_unusable then
          .account as $e | claimed($e) as $claimed |
          if ($e | startswith("/")) and ($e | contains(":")) then
            .unbound = "a path containing : cannot be named in QUOTA_AXI_CLAUDE_PROFILES"
          elif $error != "" then .unbound = $error
          elif ($claimed | length) == 1 then
            if $claimed[0].state.stale == true then
              .snapshot = {providers: [$claimed[0] | .quotaSemantics = {status: "unknown", effectiveAvailability: []}]} |
              .unbound = "stale reading served from the quota-axi cache"
            else .snapshot = {providers: $claimed} end
          elif ($claimed | length) > 1 then .unbound = "\($claimed | length) Keychain-aware lanes claim this account, so none is used"
          else .unbound = "no Keychain-aware lane is located at this account" end
        else . end
      ' "$work/accounts.jsonl" > "$work/bound.jsonl" && mv "$work/bound.jsonl" "$work/accounts.jsonl"; then
        :
      else
        printf 'error: cannot bind the Keychain-aware quota reading\n' >&2
        rc=2
      fi
    fi
  fi

  [ "$rc" -ne 0 ] || cat "$work/accounts.jsonl"
  rm -rf "$work"
  return "$rc"
}

fm_account_quota_report() {
  local harness=$1 config=$2 model=$3 work rc=0
  work=$(mktemp "${TMPDIR:-/tmp}/fm-$harness-account-quota.XXXXXX") || {
    printf 'error: cannot create a scratch directory\n' >&2
    return 2
  }
  fm_account_quota_measure "$harness" "$config" > "$work"; rc=$?
  case "$rc" in
    0) ;;
    3)
      rm -f "$work"
      printf '%s-account-quota:\n  error: quota-axi not installed\n' "$harness"
      return 0
      ;;
    *) rm -f "$work"; return "$rc" ;;
  esac

  jq -rs --arg model "$model" --arg provider "$harness" '
    def flat: tostring | gsub("[\t\r\n]"; " ");
    def show($value): ($value // "-") | flat;
    def bare($m): ($m | split("/") | last);
    def applicable($row):
      bare($model) as $b |
      [$row.quotaSemantics.effectiveAvailability[]? | select(
        .scope == "all_models" or .scope == "all_products" or
        ($model != "" and (.scope == ("model:" + $b) or .scope == ("product:" + $b)))
      )];
    "\($provider)-account-quota:",
    (.[] | "  row: \(.account | flat)  root=\(.root | flat)" as $head |
      if .error then "\($head)  uncertainty: \(.error | flat)"
      else
        ([.snapshot.providers[]? | select(.provider == $provider)] | first) as $row |
        if $row == null then "\($head)  uncertainty: no \($provider) quota row"
        else
          applicable($row) as $rows |
          (if (["known", "partial"] | index($row.quotaSemantics.status)) == null then
            "\($head)  uncertainty: quota \(show($row.quotaSemantics.status))\(if $row.state.status then " (\($row.state.status | flat): \(show($row.state.error)))" else "" end)"
           else empty end),
          (if ($rows | length) == 0 then "\($head)  uncertainty: no applicable quota scope" else empty end),
          ($rows[] | "\($head)  scope=\(.scope | flat)  status=\(show(.status))  remaining=\(show(.effectivePercentRemaining))%  spendPriority=\(show(.selection.spendPriority))  runway=\(show(.runway.status))"
            + (if .runway.usableRunwaySeconds != null or .runway.status == "projected_exhaustion"
               then "  usableRunwaySeconds=\(show(.runway.usableRunwaySeconds))" else "" end)
            + ((.runway.projectionConfidence // .confidence) as $c | if $c then "  confidence=\($c | flat)" else "" end))
        end
      end,
      (if .unbound then "\($head)  uncertainty: \(.unbound | flat)" else empty end))
  ' "$work" || {
    printf 'error: cannot format the quota readings\n' >&2
    rc=2
  }
  rm -f "$work"
  return "$rc"
}
