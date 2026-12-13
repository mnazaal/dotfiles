#!/usr/bin/env bash
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=SCRIPTDIR/lib.sh
source "$repo/tests/lib.sh"
mkdir -p "$tmp/bin" "$tmp/home"

mock_crontab "$tmp/bin"
cat >"$tmp/bin/notify-send" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$tmp/bin/notify-send"

export HOME="$tmp/home" PATH="$tmp/bin:$PATH" CRON_FILE="$tmp/cron"
export MOCK_LIVE="$tmp/live" MOCK_TRACE="$tmp/trace" MOCK_READ_ERROR="$tmp/read-error" MOCK_DENIED="$tmp/denied"
printf '* * * * * /bin/true\n' >"$CRON_FILE"

# First deployment has no crontab. It must install the tracked one. The mock
# rejects -n the way cronie does, so a dry-run call fails the test.
"$repo/.local/scripts/crontab-sync" >"$tmp/out" 2>"$tmp/err" || {
	printf 'crontab-sync failed on an empty account:\n' >&2
	cat "$tmp/err" >&2
	exit 1
}
cmp "$CRON_FILE" "$MOCK_LIVE"

# No change means no install, even if the live copy has comments.
printf '# cron header\n' >"$MOCK_LIVE"
cat "$CRON_FILE" >>"$MOCK_LIVE"
: >"$MOCK_TRACE"
"$repo/.local/scripts/crontab-sync" >"$tmp/out" 2>"$tmp/err"
[ "$(cat "$MOCK_TRACE")" = '-l' ]

# A changed schedule is installed.
printf '0 0 * * * /bin/false\n' >"$MOCK_LIVE"
: >"$MOCK_TRACE"
"$repo/.local/scripts/crontab-sync" >"$tmp/out" 2>"$tmp/err"
cmp "$CRON_FILE" "$MOCK_LIVE"
[ "$(cat "$MOCK_TRACE")" = "$(printf '%s\n' '-l' "$CRON_FILE")" ]

# A broken tracked file must leave the live schedule untouched.
printf 'INVALID\n' >"$CRON_FILE"
printf '0 0 * * * /bin/false\n' >"$MOCK_LIVE"
if "$repo/.local/scripts/crontab-sync" >"$tmp/out" 2>"$tmp/err"; then
	printf 'invalid tracked crontab was installed\n' >&2
	exit 1
fi
printf '0 0 * * * /bin/false\n' | cmp - "$MOCK_LIVE"

# A read failure is not the same as an account without a crontab.
rm "$MOCK_LIVE"
touch "$MOCK_READ_ERROR"
printf '* * * * * /bin/true\n' >"$CRON_FILE"
: >"$MOCK_TRACE"
if "$repo/.local/scripts/crontab-sync" >"$tmp/out" 2>"$tmp/err"; then
	printf 'crontab read failure was mistaken for an empty schedule\n' >&2
	exit 1
fi
[ "$(cat "$MOCK_TRACE")" = '-l' ]
[ ! -e "$MOCK_LIVE" ]

# A host that bars this user from cron (cron.allow, PAM) has no schedule to keep
# in step, like a host without crontab: skip with a note, install nothing.
rm "$MOCK_READ_ERROR"
touch "$MOCK_DENIED"
: >"$MOCK_TRACE"
"$repo/.local/scripts/crontab-sync" >"$tmp/out" 2>"$tmp/err" || {
	printf 'crontab-sync failed where cron is not permitted:\n' >&2
	cat "$tmp/err" >&2
	exit 1
}
grep -q 'skipped' "$tmp/err"
[ "$(cat "$MOCK_TRACE")" = '-l' ]
[ ! -e "$MOCK_LIVE" ]

# --check changes nothing: it names a tracked entry missing from the live
# crontab, counts a live-only one without printing it, and passes on agreement
# and on an empty account.
rm "$MOCK_DENIED"
printf '%s\n' '0 0 * * * /bin/echo live-secret' >"$MOCK_LIVE"
: >"$MOCK_TRACE"
if "$repo/.local/scripts/crontab-sync" --check >"$tmp/out" 2>"$tmp/err"; then
	printf 'crontab-sync --check accepted a drifted crontab\n' >&2
	exit 1
fi
grep -qF 'tracked but not live: * * * * * /bin/true' "$tmp/out"
grep -qF "1 live job(s) not in $CRON_FILE" "$tmp/out"
if grep -q live-secret "$tmp/out" "$tmp/err"; then
	printf 'crontab-sync --check printed a live-only job\n' >&2
	exit 1
fi
[ "$(cat "$MOCK_TRACE")" = '-l' ]
cp "$CRON_FILE" "$MOCK_LIVE"
"$repo/.local/scripts/crontab-sync" --check >"$tmp/out" 2>"$tmp/err"
[ ! -s "$tmp/out" ]
rm "$MOCK_LIVE"
"$repo/.local/scripts/crontab-sync" --check >"$tmp/out" 2>"$tmp/err"
grep -q 'no crontab loaded' "$tmp/out"
[ ! -e "$MOCK_LIVE" ]

printf 'crontab sync: first install, idempotence, invalid file, read errors, denied access and --check pass\n'
