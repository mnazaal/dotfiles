# shellcheck shell=bash
# Sourced by the tests that need a crontab.

# A crontab on PATH whose live schedule is the file $MOCK_LIVE. Touch
# $MOCK_READ_ERROR or $MOCK_DENIED to make -l fail that way; each argument is
# appended to $MOCK_TRACE when it is set. It rejects -n the way cronie does,
# and refuses to install a file containing INVALID.
mock_crontab() { # bin-dir
	mkdir -p "$1"
	cat >"$1/crontab" <<'SH'
#!/bin/sh
set -eu
[ -z "${MOCK_TRACE:-}" ] || printf '%s\n' "$1" >>"$MOCK_TRACE"
case "$1" in
-l)
	if [ -f "${MOCK_DENIED:-/nonexistent}" ]; then
		printf 'You (fixture) are not allowed to access to (crontab) because of pam configuration.\n' >&2
		exit 1
	fi
	if [ -f "${MOCK_READ_ERROR:-/nonexistent}" ]; then
		printf 'crontab: permission denied\n' >&2
		exit 1
	fi
	[ -f "$MOCK_LIVE" ] || { printf 'no crontab for fixture\n' >&2; exit 1; }
	cat "$MOCK_LIVE"
	;;
-r)
	[ -f "$MOCK_LIVE" ] || { printf 'no crontab for fixture\n' >&2; exit 1; }
	rm "$MOCK_LIVE"
	;;
-n)
	printf 'must be privileged to set host with -n\n' >&2
	exit 1
	;;
*)
	if grep -q INVALID "$1"; then
		printf 'errors in crontab file, can'"'"'t install.\n' >&2
		exit 1
	fi
	cp "$1" "$MOCK_LIVE"
	;;
esac
SH
	chmod +x "$1/crontab"
}
