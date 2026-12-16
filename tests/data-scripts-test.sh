#!/usr/bin/env bash
# The scripts that delete or rewrite the user's data: pdf-recompress,
# archive-runs and notmuch-cron. Every case failed on the code before
# 2026-12-16.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
scripts="$repo/.local/scripts"
tmp=$(mktemp -d)
trap 'chmod -R u+rw "$tmp"; rm -rf "$tmp"' EXIT
failed=0
fail() {
	printf 'data-scripts: %s\n' "$*" >&2
	failed=1
}
export HOME="$tmp/home"
unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_CACHE_HOME
unset NOTMUCH_CONFIG NOTMUCH_PROFILE NOTMUCH_DATABASE MAILDIR
bin="$tmp/bin"
mkdir -p "$bin" "$HOME"

# --- pdf-recompress: stand-in PDF tools that halve a file and find no fault.
cat >"$bin/qpdf" <<'SH'
#!/bin/sh
case "$1" in
--is-encrypted) exit 1 ;;
--check) exit 0 ;;
esac
for out; do in=$prev prev=$out; done
head -c "$(($(wc -c <"$in") / 2))" "$in" >"$out"
SH
printf '#!/bin/sh\necho "Pages: 1"\n' >"$bin/pdfinfo"
printf '#!/bin/sh\necho text\n' >"$bin/pdftotext"
chmod +x "$bin"/*
# The script puts ~/.local/bin first unless PATH already has it.
pdf_recompress() { PATH="$bin:$HOME/.local/bin:$PATH" "$scripts/pdf-recompress" "$@"; }
export PDF_RECOMPRESS_ROOT="$tmp/pdfs" PDF_RECOMPRESS_STATE="$tmp/state" PDF_RECOMPRESS_ONEDRIVE_LOCK="$tmp/lock"
pdf="$tmp/pdfs/sub/a.pdf"
kept() { find "$tmp/state/originals" -type f -exec cat {} + 2>/dev/null | grep -c "$1" || true; }
mkdir -p "$tmp/pdfs/sub"
pdf_recompress init >/dev/null
for version in first second; do
	printf '%s\n%0200d\n' "$version" 0 >"$pdf"
	touch -d 2020-01-01 "$pdf"
	pdf_recompress >"$tmp/out"
	grep -q '^REPLACED 1$' "$tmp/out" || fail "pdf-recompress did not replace the $version version: $(cat "$tmp/out")"
done
[ "$(kept first)$(kept second)" = 11 ] || fail "a PDF that changed again did not keep both originals"
pdf_recompress prune 14
[ "$(kept first)" = 1 ] || fail "prune 14 deleted today's backup of a PDF dated 2020"
pdf_recompress prune -1
[ "$(kept .)" = 0 ] || fail "prune keeps backups past their age"

# --- archive-runs: every folder that cannot be packed is reported and kept,
# and never stops the ones after it.
runs="$tmp/runs"
for d in a1 b-file b-list b-remove b-stale c1; do
	mkdir -p "$runs/$d/s"
	printf 'x\n' >"$runs/$d/f"
	printf 'x\n' >"$runs/$d/s/f"
done
chmod 000 "$runs/b-file/f"              # tar fails
chmod 000 "$runs/b-list/s"              # find fails
chmod 555 "$runs/b-remove/s"            # rm fails, once archived
printf 'partial\n' >"$runs/b-stale.tar" # left by the script as it was
if [ -r "$runs/b-file/f" ]; then
	echo 'skip: archive-runs failure cases (running as root)'
else
	archive_runs() { "$scripts/archive-runs" --days 0 --min 1 "$@" "$runs" >"$tmp/out" 2>&1; }
	if archive_runs; then fail "archive-runs: the dry run exited 0 though folders cannot be packed"; fi
	grep -q '^would pack c1 ' "$tmp/out" || fail "archive-runs: the dry run stopped at a bad folder"
	if archive_runs --apply; then fail "archive-runs exited 0 though folders failed"; fi
	for d in b-file b-list b-remove b-stale; do
		grep -q "^FAIL $d: " "$tmp/out" || fail "archive-runs did not report $d"
	done
	for d in a1 c1; do
		[ "$(tar tf "$runs/$d.tar" | wc -l)" = 4 ] && [ ! -e "$runs/$d" ] || fail "archive-runs did not pack $d"
	done
	chmod 600 "$runs/b-file/f"
	chmod 700 "$runs/b-list/s"
	for d in b-file b-list b-stale; do
		[ -f "$runs/$d/f" ] && [ -f "$runs/$d/s/f" ] || fail "archive-runs touched $d, which it could not pack"
	done
	[ "$(tar tf "$runs/b-remove.tar" | wc -l)" = 4 ] || fail "archive-runs: b-remove lost its archive"
	[ -z "$(find "$runs" -maxdepth 1 \( -name '*b-file.tar*' -o -name '*b-list.tar*' \))" ] || fail "archive-runs left a partial archive"
	archive_runs --apply || true
	for d in b-file b-list; do
		[ "$(tar tf "$runs/$d.tar" | wc -l)" = 4 ] && [ ! -e "$runs/$d" ] || fail "a rerun did not pack $d"
	done
fi

# --- notmuch-cron: a plain notmuch call, as Emacs makes, sees the address.
if command -v notmuch >/dev/null 2>&1; then
	config="$HOME/.config/notmuch/default/config"
	mkdir -p "$(dirname "$config")" "$tmp/md/cur" "$tmp/md/new" "$tmp/md/tmp"
	printf '[database]\npath=%s\n\n[user]\nname=Fixture\n' "$tmp/md" >"$config"
	cp "$config" "$tmp/config.before"
	for address in old@example.org new@example.org; do
		printf '#!/bin/sh\necho %s\n' "$address" >"$bin/pass"
		chmod +x "$bin/pass"
		PATH="$bin:$PATH" "$scripts/notmuch-cron" new >"$tmp/out" 2>&1 || fail "notmuch-cron failed: $(cat "$tmp/out")"
		[ "$(notmuch config get user.primary_email)" = "$address" ] || fail "notmuch does not report the address in pass"
	done
	cmp -s "$tmp/config.before" "$config" || fail "notmuch-cron wrote the address into the tracked config"
else
	echo 'skip: notmuch-cron (notmuch not installed)'
fi

[ "$failed" = 0 ] || exit 1
echo 'data-scripts: ok'
