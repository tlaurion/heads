#!/usr/bin/env bash
#
# compare-update-zip.sh - inspect and compare Heads update ZIPs
#
# hashes.txt is a build-system manifest (commit-derived header plus per-member
# hashes) carried inside the ZIP; with deterministic packaging the ZIP should
# be bit-identical for a given commit. When two ZIPs are compared and
# host-built ifdtool/cbfstool are discoverable in the checkout's local build/
# tree, ROM structure (IFD/CBFS) is diffed automatically.
#
# Exit: 0 identical/ok, 1 different or inspection incomplete, 2 unusable
# input. Every run prints exactly one result: line. See
# doc/zip-reproducibility.md.

set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)

# Every unusable-input exit funnels through this one path so each run prints
# exactly one result: line (the doc/zip-reproducibility.md contract).
fail_input() {
	echo "result: FAILED - $*"
	exit 2
}

usage() {
	cat >&2 <<'EOF'
Usage: compare-update-zip.sh [--ifd-platform <platform>] <zip> [zip2]

Inspect a Heads update ZIP, or compare two ZIPs for same-commit reproducibility.
hashes.txt is the primary manifest signal; the summary reports ZIP identity,
member counts, and hashes.txt header/commit status.

  <zip>         Inspect ZIP; exit 0 on success
  <zip> [zip2]  Compare two ZIPs; exit 0 if identical, 1 if different or inspection incomplete

  --ifd-platform <platform>
                IFD platform passed to ifdtool when neither ZIP yields an
                inferred platform (e.g. copied NV4x Alder Lake packages);
                an inferred platform wins whenever one is discoverable, and
                legacy ROMs stay platform-free without it.

Exit 2 marks unusable input rather than a difference: usage error, ZIP not found,
unreadable or corrupt archive that cannot be extracted or inspected, workspace
creation or ownership check failure, refusal of symlink members, or member
names not representable unambiguously in the extraction tree.

Members are extracted to a temporary workspace under ${TMPDIR:-/tmp} and removed
on exit. When two ZIPs are compared and host-built ifdtool/cbfstool are found in
the checkout's local build/ outputs, ROM structure (IFD/CBFS) is diffed
automatically. These tools are never looked up in a build/ tree derived from a
ZIP path.
EOF
	fail_input "usage error (see usage above)"
}

# Escape line breaks for display-only strings — ZIP-path labels and member
# names echoed to stdout (the contract is exactly one result: line per run);
# file operations always use the raw path.
display_esc() { printf '%s' "$1" | sed -z 's/\n/\\n/g; s/\r/\\r/g'; }

# --ifd-platform: explicit IFD platform for copied packages whose ZIP paths
# name no board; an inferred platform wins whenever one is discoverable.
ifd_platform_arg=
while [ "${1:-}" = --ifd-platform ]; do
	[ $# -ge 2 ] || usage
	ifd_platform_arg=$2
	shift 2
done
[ $# -ge 1 ] && [ $# -le 2 ] || usage
zip1=$1
zip2=${2:-}
# A supplied-but-empty second operand (e.g. an unset wrapper variable) is a
# usage error, not an omitted operand: never degrade a requested comparison
# into single-ZIP inspection with a success exit.
if [ $# -eq 2 ] && [ -z "$zip2" ]; then
	usage
fi
# Display-only labels (escaped); the raw $zip1/$zip2 stay the file operands.
zip1_label=$(display_esc "$zip1")
zip2_label=$(display_esc "$zip2")
[ -f "$zip1" ] || { echo "not found: $zip1_label" >&2; fail_input "$zip1_label: not found"; }
if [ -n "$zip2" ] && [ ! -f "$zip2" ]; then
	echo "not found: $zip2_label" >&2
	fail_input "$zip2_label: not found"
fi

# Resolve the workspace PARENT to an absolute physical path before creating
# the workspace: a relative or symlinked TMPDIR is adopted up front, so the
# EXIT trap's cleanup target is never re-resolved through a TMPDIR entry
# another user could replace between creation and use.
# Escape the caller-controlled TMPDIR in these failure messages: a raw
# newline in it could forge a second result: line (display-only; the cd and
# mktemp operands keep the raw value).
tmp_parent=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) || fail_input "cannot resolve workspace parent: $(display_esc "${TMPDIR:-/tmp}")"
tmp=$(mktemp -d "$tmp_parent/cmp-update-zip.XXXXXX") || fail_input "cannot create workspace under $(display_esc "${TMPDIR:-/tmp}")"
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# TMPDIR is caller-controlled; write only into a real, self-owned dir
# (mktemp can't vouch for a poisoned TMPDIR).
[ -d "$tmp" ] && [ ! -L "$tmp" ] && [ "$(stat -c '%u' "$tmp")" = "$(id -u)" ] || { echo "workspace ownership check failed: $tmp" >&2; fail_input "workspace ownership check: $tmp"; }
extract_abs=$tmp

# Stage inputs under fixed names so the unzip/cmp operands are plain absolute
# paths under our control (cp -- accepts a leading-dash name; unzip/cmp then
# open the staged bytes literally). cp propagates the source mode (masked by
# umask), so a source readable only through group permissions would stage a
# copy the caller cannot read; grant owner read on each staged copy.
cp -- "$zip1" "$tmp/input1.zip" && chmod u+r "$tmp/input1.zip" || { echo "result: FAILED - $zip1_label: unreadable (cp/chmod error)"; exit 2; }
if [ -n "$zip2" ]; then
	cp -- "$zip2" "$tmp/input2.zip" && chmod u+r "$tmp/input2.zip" || { echo "result: FAILED - $zip2_label: unreadable (cp/chmod error)"; exit 2; }
fi

# Locate a host-built coreboot utility in the checkout's local build/ tree,
# anchored to the repository root, never a ZIP-derived path. Candidates under
# the physical extraction root are rejected so a crafted archive can never
# supply an executable that is run here.
trusted_tool_file() {
	local f=$1 d
	[ -f "$f" ] && [ ! -L "$f" ] || return 1
	d=$(dirname -- "$f")
	while [ "$d" != / ] && [ "$d" != . ]; do
		[ ! -L "$d" ] || return 1
		case "$d" in "$extract_abs"/*) return 1 ;; esac
		d=$(dirname -- "$d")
	done
	return 0
}

# Exec-smoke one candidate: rc 126/127 (broken ELF interpreter, missing
# loader) means unusable and is recorded for the summary; any other exit
# (including a usage error) proves the binary executed and is accepted.
try_tool_candidate() {
	local f=$1 name=$2 rc=0
	trusted_tool_file "$f" && [ -x "$f" ] || return 1
	"$f" >/dev/null 2>&1 </dev/null || rc=$?
	case "$rc" in
		126|127)
			: > "$tmp/unusable-$name"
			return 1
			;;
	esac
	echo "$f"
	return 0
}

# Try one board's output for $name (tools are built flat in the board output
# directory or under its util/ subdirectory), within the given arch's
# directory preference. Sets coreboot_dirs in the caller's scope.
try_board_tools() { # <arch> <board>
	local c f
	[ -n "$2" ] || return 1
	list_coreboot_dirs "$1"
	for c in "${coreboot_dirs[@]+"${coreboot_dirs[@]}"}"; do
		[ -d "$c/$2" ] && [ ! -L "$c/$2" ] || continue
		for f in "$c/$2/$name" "$c/$2/util/$name/$name"; do
			try_tool_candidate "$f" "$name" && return 0
		done
	done
	return 1
}

# Parse arch and board from a ZIP path under build/<arch>/<board>/. Sets
# zip_arch, zip_board (empty when not discoverable from the path).
zip_build_context() {
	local z=$1
	zip_arch="" zip_board=""
	case "$z" in
		*/build/*/*/*|build/*/*/*) zip_board=$(echo "$z" | sed -n 's#.*build/[^/]*/\([^/]*\)/.*#\1#p') ;;
	esac
	case "$z" in
		*/build/*/*|build/*/*) zip_arch=$(echo "$z" | sed -n 's#.*build/\([^/]*\)/.*#\1#p') ;;
	esac
}

# Populate coreboot_dirs (caller's scope) with the trusted coreboot-* build
# directories under known arch dirs, the given arch first. Direct children
# only, no recursive wildcard search: an extraction tree retained under
# build/ must never be able to supply an executable.
list_coreboot_dirs() {
	local arch=$1 d c build_root
	local -a roots
	build_root="$REPO_ROOT/build"
	[ -d "$build_root" ] && [ ! -L "$build_root" ] || return 0
	if [ "$arch" = ppc64 ]; then
		roots=("$build_root/ppc64" "$build_root/x86")
	else
		roots=("$build_root/x86" "$build_root/ppc64")
	fi
	coreboot_dirs=()
	for d in "${roots[@]}"; do
		[ -d "$d" ] && [ ! -L "$d" ] || continue
		for c in "$d"/coreboot-*; do
			[ -d "$c" ] && [ ! -L "$c" ] || continue
			coreboot_dirs+=("$c")
		done
	done
}

find_tool() {
	local name=$1 z=$2 z2=${3:-} c b f
	local zip_arch zip_board side1_arch side1_board side2_arch side2_board build_root
	local -a coreboot_dirs
	# Both ZIPs' board hints drive the search: a hintless first ZIP must not
	# select another board's tool while the second ZIP names the board that
	# built it, so both hints run before any unrelated board output.
	zip_build_context "$z"
	side1_arch=$zip_arch side1_board=$zip_board
	zip_build_context "$z2"
	side2_arch=$zip_arch side2_board=$zip_board
	build_root="$REPO_ROOT/build"
	[ -d "$build_root" ] && [ ! -L "$build_root" ] || return 1
	# Pass 1: executables matching either ZIP's board hint, each within its
	# own arch preference; generic fallbacks stay deferred to pass 3.
	if try_board_tools "$side1_arch" "$side1_board" || try_board_tools "$side2_arch" "$side2_board"; then
		return 0
	fi
	# Pass 2: any board's output executables, only after both ZIPs' hints.
	# Probe the direct (non-symlink) board-output children of each coreboot
	# build, never extraction trees.
	list_coreboot_dirs "$side1_arch"
	for c in "${coreboot_dirs[@]+"${coreboot_dirs[@]}"}"; do
		for b in "$c"/*; do
			[ -d "$b" ] && [ ! -L "$b" ] || continue
			[ "$(basename "$b")" = util ] && continue
			case "$b" in "$extract_abs"/*) continue ;; esac
			for f in "$b/$name" "$b/util/$name/$name"; do
				try_tool_candidate "$f" "$name" && return 0
			done
		done
	done
	# Pass 3: generic fallbacks only when no board-output tool exists.
	for c in "${coreboot_dirs[@]+"${coreboot_dirs[@]}"}"; do
		for f in "$c/$name" "$c/util/$name/$name" "$c/util/$name"; do
			try_tool_candidate "$f" "$name" && return 0
		done
	done
	return 1
}

# Add a config to cfgs (caller's scope) only when it is a real, non-symlink
# file.
add_cfg() { [ -f "$1" ] && [ ! -L "$1" ] && cfgs+=("$1"); return 0; }

# Best-effort per-ROM IFD platform inference. Returns an ifdtool platform name
# (e.g. "adl", "ifd2") or empty when no platform hint is discoverable. Trust
# boundary: configs come only from checkout paths anchored to the repo root,
# never from a build/ tree derived from the ZIP path.
infer_ifd_platform() {
	local z=$1 cfg platform="" board_cfg_ref
	local zip_arch zip_board build_root
	local -a cfgs
	zip_build_context "$z"
	build_root="$REPO_ROOT/build"
	# Board-local configs first, then the board's generated build configs,
	# then the coreboot config the board config declares
	# (CONFIG_COREBOOT_CONFIG=<file> within the checkout: a last-resort hint
	# that survives a pruned build/ tree which still holds the tools).
	cfgs=()
	if [ -n "$zip_board" ]; then
		add_cfg "$REPO_ROOT/boards/$zip_board/$zip_board.config"
		if [ -n "$zip_arch" ] && [ -d "$build_root/$zip_arch" ] && [ ! -L "$build_root/$zip_arch" ]; then
			for cfg in "$build_root/$zip_arch/coreboot-"*/"$zip_board"/.config "$build_root/$zip_arch/$zip_board"/.config "$build_root/$zip_arch/$zip_board"/config/.config; do
				add_cfg "$cfg"
			done
		fi
		# A missing or unreadable board config (board not present in this
		# checkout) yields an empty reference, not a run-ending failure: the
		# explicit success keeps pipefail from killing the run through this
		# assignment when a caller environment inherits errexit.
		board_cfg_ref=$(sed -n 's/^CONFIG_COREBOOT_CONFIG=//p' "$REPO_ROOT/boards/$zip_board/$zip_board.config" 2>/dev/null | head -n 1) || board_cfg_ref=""
		board_cfg_ref=${board_cfg_ref%\"}
		board_cfg_ref=${board_cfg_ref#\"}
		case "$board_cfg_ref" in
			""|/*|*..*) ;;
			*) add_cfg "$REPO_ROOT/$board_cfg_ref" ;;
		esac
	fi
	for cfg in "${cfgs[@]+"${cfgs[@]}"}"; do
		# A no-match is a valid empty hint, not a failure: the explicit
		# success keeps pipefail from killing the run through this
		# assignment when a caller environment inherits errexit.
		platform=$(grep '^CONFIG_IFD_CHIPSET=' "$cfg" 2>/dev/null | cut -d'"' -f2) || true
		[ -n "$platform" ] && { echo "$platform"; return 0; }
	done
	# No explicit platform: leave it empty so ifdtool runs without -p; its
	# no-platform warning is identical on both sides and cancels in the diff.
	return 0
}

# Replace a literal path in tool output without interpreting it as a regex or
# sed program (member names come from an untrusted archive).
normalize_rom_path() {
	local path=$1 line
	while IFS= read -r line || [ -n "$line" ]; do
		printf '%s\n' "${line//"$path"/<rom>}"
	done
}

# Pick the single *.rom member in one extracted tree, whatever the
# board-specific filename. Exit: 0 one ROM printed or none found, 1 several
# ROMs, 2 the traversal itself failed — distinct from "no ROM" so the caller
# marks the deep-dive incomplete instead of silently skipping it as if no
# ROM existed. The NUL-delimited listing is staged through the caller's
# file: command substitution drops NUL bytes, and a process substitution
# would hide find's exit status.
select_rom() { # <dir> <list-file>
	local dir=$1 list=$2 f n=0 out="" find_rc=0 read_rc=0 open_rc=0
	find "$dir" -type f -name '*.rom' -print0 2>/dev/null >"$list" || find_rc=$?
	if [ "$find_rc" -ne 0 ]; then
		echo "ROM selection: find traversal failed under $(display_esc "$dir") (rc=$find_rc)" >&2
		return 2
	fi
	# read exits nonzero at end of file and on a failed read alike, and the
	# usual while-read shape discards which occurred: a failed read of the
	# staged list would end with the records counted so far and masquerade
	# as "no ROM" (or select a single ROM from a partially read list).
	# Capture the code instead: 1 is end of file — an empty record means
	# the NUL-terminated listing ended cleanly; a non-empty one is a final
	# unterminated record and still counts — anything else is a read error
	# and must reach the caller as a failed traversal (exit 2), never as an
	# absent ROM. A list that cannot be opened at all is caught by the
	# guard after the loop for the same reason.
	while :; do
		IFS= read -r -d '' f || read_rc=$?
		if [ "$read_rc" -eq 0 ]; then
			n=$((n + 1))
			out=$f
			continue
		fi
		if [ "$read_rc" -eq 1 ] && [ -n "$f" ]; then
			n=$((n + 1))
			out=$f
		fi
		break
	done <"$list" || {
		open_rc=$?
		echo "ROM selection: cannot open ROM list under $(display_esc "$dir") (rc=$open_rc)" >&2
		return 2
	}
	if [ "$read_rc" -gt 1 ]; then
		echo "ROM selection: reading ROM list failed under $(display_esc "$dir") (rc=$read_rc)" >&2
		return 2
	fi
	[ "$n" -le 1 ] || { echo "multiple ROMs in $dir; skipping ROM deep-dive" >&2; return 1; }
	[ "$n" -eq 1 ] && printf '%s' "$out"
	return 0
}

# Print one tool's discovery status for the ROM deep-dive header; a
# present-but-unrunnable tool marks the inspection incomplete.
report_tool() { # <name> <path-or-empty>
	if [ -n "$2" ]; then
		echo "$1: $2"
	elif [ -e "$tmp/unusable-$1" ]; then
		echo "$1: present in local coreboot build outputs but not runnable"
		inspection_failed=1
		rom_tool_failed=1
	else
		echo "$1: not found in local coreboot build outputs"
	fi
}

# NUL-separated sorted file-member list of an extracted tree.
member_list() { CDPATH= cd -- "$1" && find . -type f -print0 | LC_ALL=C sort -z; }

# Print archive details and checksums/modes/mtimes for every member, then
# extract members into the given directory for byte-level comparison
# (modes/mtimes are reported for triage; comparison covers content only).
inspect() {
	local z=$1 out=$2 label=$3 unzip_rc h inventory_rc listed listed_files extracted_files count_rc digest
	# Route creation failure through the one result: path so a workspace
	# failure exits 2 with a verdict instead of dying silently under set -e.
	mkdir -p "$out" || fail_input "$label: cannot create extraction directory"
	echo "== archive: $label"
	# A failed archive read inside a command substitution would leave
	# printf succeeding with an empty digest under a passing verdict; the
	# separate assignment keeps the pipeline's (pipefail) status so it
	# routes through the one result: path. Hash through stdin: the
	# filename form prefixes its whole output line with a backslash when
	# the path contains a newline or backslash (a caller-controlled
	# TMPDIR can put the workspace under such a path), which cut would
	# keep in the digest field; stdin has no filename to escape.
	digest=$(sha256sum < "$z" | cut -d' ' -f1) || fail_input "$label: cannot hash archive (sha256sum error, rc=$?)"
	printf '%s  %s\n' "$digest" "$label"
	echo "-- listing --"
	# Clear Info-ZIP's default-option env vars so caller options can't
	# alter listing/extraction. Indent every line: member names are
	# archive-controlled, so an embedded line break in one must never be
	# able to forge a line-initial result: (or other summary token).
	{ env UNZIP= UNZIPOPT= unzip -lv "$z" || env UNZIP= UNZIPOPT= unzip -l "$z"; } 2>/dev/null | grep -v '^Archive:' | sed 's/^/  /' || true
	echo "-- members --"
	unzip_rc=0
	env UNZIP= UNZIPOPT= unzip -q -o "$z" -d "$out" || unzip_rc=$?
	if [ "$unzip_rc" -ne 0 ]; then
		# Half-failed extraction may already carry restrictive dir modes;
		# best-effort the same fix below so the exit trap can still clean.
		find "$out" -type d -exec chmod u+rwx {} \; 2>/dev/null || true
		echo "result: FAILED - $label: unzip error (rc=$unzip_rc)"
		exit 2
	fi
	# ZIP dir members may store restrictive modes (e.g. 000), which Info-ZIP
	# applies only after extracting the contents; chmod each directory as
	# find reaches it (\; fixes a dir before find descends into it) so the
	# finds below and the exit trap can traverse the whole tree. File members
	# keep their extracted modes, which are reported for triage.
	if ! find "$out" -type d -exec chmod u+rwx {} \;; then
		echo "result: FAILED - $label: extracted directories not traversable"
		exit 2
	fi
	# find -type f would silently skip symlink members (and a link can
	# point outside $out), so refuse instead of under-reporting.
	if [ -n "$(find "$out" -type l -print -quit 2>/dev/null)" ]; then
		echo "refusing symlink members in $z" >&2
		echo "result: FAILED - $label: refusing symlink members"
		exit 2
	fi
	# Refuse archives whose member names cannot be extracted unambiguously:
	# Info-ZIP can sanitize a member name into another member's extracted
	# path, and -o then silently overwrites it, hiding a member from listing
	# and comparison; a file-member count mismatch exposes both.
	# -Z1 is zipinfo mode, which reads ZIPINFO/ZIPINFOOPT as well as
	# UNZIP/UNZIPOPT: clear all four so inherited defaults cannot make the
	# mandatory listing reject a readable archive.
	listed=$(env UNZIP= UNZIPOPT= ZIPINFO= ZIPINFOOPT= unzip -Z1 "$z" 2>/dev/null) || { echo "result: FAILED - $label: cannot list members (unzip -Z1 error)"; exit 2; }
	listed_files=$(printf '%s' "$listed" | awk '$0 !~ /\/$/ {n++} END {print n+0}')
	# A find/wc failure must report unusable input through the one result:
	# path; unguarded, set -e would end the run with no verdict at all.
	# One fixed byte per regular file, not newline-delimited paths: an
	# embedded newline in the workspace path would make wc -l count one file
	# as two, failing valid input or masking a member-name collision that
	# extracts to fewer files than listed.
	# -printf x, not -exec printf x \;: find exits 0 even when an exec
	# launch fails, so an undercount here would be misreported below as a
	# member-name collision; -printf formats in-process and leaves find's
	# status about the traversal itself.
	count_rc=0
	extracted_files=$(find "$out" -type f -printf x | wc -c) || count_rc=$?
	if [ "$count_rc" -ne 0 ]; then
		fail_input "$label: cannot count members (find/wc error, rc=$count_rc)"
	fi
	if [ "$listed_files" != "$extracted_files" ]; then
		echo "refusing $label: member names not representable unambiguously in the extraction tree (collision or sanitized name)" >&2
		fail_input "$label: member names not representable unambiguously in the extraction tree"
	fi
	# Sorted so listings are stable regardless of extraction order; a
	# find/sort failure must report unusable input through the one result: path.
	# Every line is indented: extracted member names are archive-controlled,
	# so an embedded line break in one must never forge a line-initial result:.
	inventory_rc=0
	( CDPATH= cd -- "$out" && find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
		# A mode-000 member is unreadable here: note it, keep it as-extracted,
		# never abort mid-listing under set -e.
		if ! sha256sum "$f"; then
			echo "note: unreadable member $f (kept as-extracted)"
			# The marker gates the inspection-incomplete verdict, and
			# set -e is suspended in this || context: a marker that
			# cannot be recorded (e.g. resource exhaustion) would leave
			# the listing silently continuing without it. Exit nonzero
			# so the handler below reports unusable input; on success
			# keep listing and report incomplete inspection as before.
			if ! : > "$tmp/unreadable-member"; then
				exit 3
			fi
		fi
		# The loop's pipeline runs in an || context, which suspends set -e
		# inside it: an unguarded failed stat would be masked by the next
		# member's success, leaving the inventory silently incomplete under
		# a passing verdict. Exit explicitly, like the marker failure above,
		# so the handler below reports unusable input.
		stat -c '%a %Y %n' "$f" || exit 4
	done ) | sed 's/^/  /' || inventory_rc=$?
	if [ "$inventory_rc" -ne 0 ]; then
		fail_input "$label: member inventory failed (find/sort/stat/marker error, rc=$inventory_rc)"
	fi
	# The tree is symlink-free here (refused above), so -f suffices.
	if [ -f "$out/hashes.txt" ]; then
		echo "-- hashes.txt header --"
		# An unreadable hashes.txt (stored mode 000) must not kill the run
		# under set -e: the listing above already flagged it as an unreadable
		# member, so report the header as unavailable.
		if h=$(head -n 1 "$out/hashes.txt" 2>/dev/null); then
			# Prefix the archive-controlled line so it can never forge
			# the script's single result: verdict line. The if block (not
			# a [ -n ] && chain) keeps an empty readable header from
			# failing the statement under set -e before the verdict.
			if [ -n "$h" ]; then
				printf 'hashes.txt header: %s\n' "$h"
			fi
		else
			echo "(unavailable: unreadable)"
		fi
	fi
}

inspect "$tmp/input1.zip" "$tmp/a" "$zip1_label"

if [ -z "$zip2" ]; then
	echo
	# An unreadable member makes the inspection incomplete: report it and
	# exit 1 instead of claiming success without having read every member.
	if [ -e "$tmp/unreadable-member" ]; then
		echo "result: inspection incomplete: $zip1_label (unreadable member(s); see diagnostics above)"
		exit 1
	fi
	echo "result: inspection ok: $zip1_label"
	exit 0
fi

echo
inspect "$tmp/input2.zip" "$tmp/b" "$zip2_label"

echo
echo "== comparison: $zip1_label vs $zip2_label =="
member_sets_differ=0
cmp -s <(member_list "$tmp/a") <(member_list "$tmp/b") || member_sets_differ=1

cmp_rc=0
cmp -s "$tmp/input1.zip" "$tmp/input2.zip" || cmp_rc=$?
if [ "$cmp_rc" -eq 0 ]; then
	echo "zip: identical"
	rc=0
	zip_identical=yes
elif [ "$cmp_rc" -eq 1 ]; then
	echo "zip: different"
	zip_identical=no
	if [ "$member_sets_differ" -ne 0 ]; then
		echo "note: zip byte offsets are low-signal when member sets differ; see member comparison below"
	else
		# diff/cmp exit 1 on difference (expected under set -e); head
		# bounds output.
		cmp -l "$tmp/input1.zip" "$tmp/input2.zip" | head -20 || true
	fi
	rc=1
else
	echo "zip: comparison error (cmp exit $cmp_rc)" >&2
	# cmp could not read a staged ZIP: an unreadable archive byte comparison is an unknown state, not a confirmed difference.
	zip_identical=error
	rc=1
fi

# Compare every member present in either archive. For manifest files, also
# compare the sorted hash-entry lines so an empty sorted diff reveals an
# ordering-only difference in otherwise identical content.
members_identical=0
members_different=0
members_only_first=0
members_only_second=0
members_cmp_error=0
while IFS= read -r -d '' m; do
	ma="$tmp/a/$m"; mb="$tmp/b/$m"
	# Display-only escaped name; comparisons and file access use the raw $m.
	m_show=$(display_esc "$m")
	if [ ! -f "$ma" ]; then
		echo "member only in second: $m_show"
		members_only_second=$((members_only_second + 1))
		rc=1
		continue
	fi
	if [ ! -f "$mb" ]; then
		echo "member only in first: $m_show"
		members_only_first=$((members_only_first + 1))
		rc=1
		continue
	fi
	member_cmp_rc=0
	cmp -s "$ma" "$mb" || member_cmp_rc=$?
	if [ "$member_cmp_rc" -eq 0 ]; then
		echo "member identical: $m_show"
		members_identical=$((members_identical + 1))
	elif [ "$member_cmp_rc" -eq 1 ]; then
		echo "member different: $m_show"
		members_different=$((members_different + 1))
		diff -u -L "$zip1_label:$m_show" -L "$zip2_label:$m_show" "$ma" "$mb" | head -80 || true
		entry=
		case "$(basename "$m")" in
			sizes.txt) entry='^[[:space:]]*[0-9][0-9]*:' ;;
			hashes.txt)
				# sha256sum prefixes '\' to lines whose filename needs
				# escaping; accept both forms.
				entry='^[\\]\?[0-9a-f]\{64\}  ' ;;
		esac
		if [ -n "$entry" ]; then
			entries_a=$(grep "$entry" "$ma" | LC_ALL=C sort || true)
			entries_b=$(grep "$entry" "$mb" | LC_ALL=C sort || true)
			if [ -z "$entries_a" ] && [ -z "$entries_b" ]; then
				echo "note: no parsable $(basename "$m_show") entries (unexpected format)"
			else
				echo "-- sorted entry diff (header/order-only differences excluded) --"
				diff -u \
					-L "$zip1_label:$m_show (sorted entries)" \
					-L "$zip2_label:$m_show (sorted entries)" \
					<(printf '%s\n' "$entries_a") \
					<(printf '%s\n' "$entries_b") | head -80 || true
			fi
		fi
		rc=1
	else
		# cmp could not read a member (e.g. mode 000 on both sides): an
		# incomplete comparison, not a confirmed difference — counted
		# separately so the verdict below can tell them apart.
		echo "member comparison error (cmp exit $member_cmp_rc): $m_show" >&2
		members_cmp_error=$((members_cmp_error + 1))
		rc=1
	fi
done < <( { member_list "$tmp/a"; member_list "$tmp/b"; } 2>/dev/null | LC_ALL=C sort -zu )

# Automatically diff ROM structure with host-built coreboot tools when two
# ROMs are compared and the tools are discoverable in local build outputs.
# ifdtool prints exactly this line when its FD-signature scan finds no Intel
# flash descriptor and the -d dump then exits non-zero (descriptor-less ROMs,
# e.g. QEMU images).
IFD_NO_DESCRIPTOR='No Flash Descriptor found in this image'
inspection_failed=0
# ROM-tool failure marker, kept separate from inspection_failed: an
# unreadable member also sets inspection_failed, so only this flag lets the
# verdict name a ROM tool failure without misnaming member-only cases.
rom_tool_failed=0
# Unreadable file member(s) noted while listing (stored mode 000): same
# inspection-incomplete class as non-runnable ROM tools, and the member
# check is incomplete as well — the verdict below names a member-level
# incompleteness only through members_cmp_error, so record it here too
# (guarded, so a per-member count from the comparison loop is preserved)
# or the verdict would blame a ROM check that passed for the unreadable
# member.
if [ -e "$tmp/unreadable-member" ]; then
	inspection_failed=1
	if [ "$members_cmp_error" -eq 0 ]; then
		members_cmp_error=1
	fi
fi
# A failed traversal is a failed ROM inspection, not an absent ROM: mark
# the deep-dive incomplete exactly like the present-but-unrunnable tool
# case below, never silently reporting it as "no ROM".
rom_select_failed=0
rom_a=$(select_rom "$tmp/a" "$tmp/rom-list-a") || { case $? in 2) rom_select_failed=1 ;; esac; rom_a=""; }
rom_b=$(select_rom "$tmp/b" "$tmp/rom-list-b") || { case $? in 2) rom_select_failed=1 ;; esac; rom_b=""; }
if [ "$rom_select_failed" -ne 0 ]; then
	echo
	echo "note: ROM deep-dive incomplete: extraction tree not traversable for ROM selection"
	inspection_failed=1
	rom_tool_failed=1
fi
if [ -n "$rom_a" ] && [ -n "$rom_b" ]; then
	ifd=$(find_tool ifdtool "$zip1" "$zip2" || true)
	cbf=$(find_tool cbfstool "$zip1" "$zip2" || true)
	if [ -z "$ifd" ] && [ -z "$cbf" ]; then
		echo
		if [ -e "$tmp/unusable-ifdtool" ] || [ -e "$tmp/unusable-cbfstool" ]; then
			echo "note: ROM deep-dive incomplete: ifdtool/cbfstool present in local coreboot build outputs but not runnable"
			inspection_failed=1
			rom_tool_failed=1
		else
			echo "note: ROM deep-dive skipped: ifdtool/cbfstool not found in local coreboot build outputs"
		fi
	else
		echo
		echo "== ROM tools =="
		report_tool ifdtool "$ifd"
		report_tool cbfstool "$cbf"
		if [ -n "$ifd" ]; then
			echo "-- ifdtool -d (diff) --"
			ifd_platform_a=$(infer_ifd_platform "$zip1")
			ifd_platform_b=$(infer_ifd_platform "$zip2")
			# Same board on both sides: share whichever side's config
			# yielded a platform so -p is comparable. --ifd-platform
			# covers hintless copied packages; a discovered platform wins.
			if [ -n "$ifd_platform_a" ] && [ -z "$ifd_platform_b" ]; then
				ifd_platform_b=$ifd_platform_a
			elif [ -z "$ifd_platform_a" ] && [ -n "$ifd_platform_b" ]; then
				ifd_platform_a=$ifd_platform_b
			elif [ -n "$ifd_platform_arg" ] && [ -z "$ifd_platform_a" ]; then
				ifd_platform_a=$ifd_platform_arg ifd_platform_b=$ifd_platform_arg
			fi
			ifd_args_a=(-d); ifd_args_b=(-d)
			[ -n "$ifd_platform_a" ] && ifd_args_a=(-p "$ifd_platform_a" -d)
			[ -n "$ifd_platform_b" ] && ifd_args_b=(-p "$ifd_platform_b" -d)
			ifd_rc_a=0; ifd_rc_b=0
			ifd_a=$("$ifd" "${ifd_args_a[@]}" "$rom_a" 2>&1) || ifd_rc_a=$?
			ifd_b=$("$ifd" "${ifd_args_b[@]}" "$rom_b" 2>&1) || ifd_rc_b=$?
			# A descriptor missing from BOTH ROMs leaves no IFD to diff:
			# not applicable, not a failure. A descriptor in only one ROM
			# (or any other ifdtool failure) keeps the failed path below.
			ifd_nodesc_a=0; ifd_nodesc_b=0
			[ "$ifd_rc_a" -ne 0 ] && case "$ifd_a" in *"$IFD_NO_DESCRIPTOR"*) ifd_nodesc_a=1 ;; esac
			[ "$ifd_rc_b" -ne 0 ] && case "$ifd_b" in *"$IFD_NO_DESCRIPTOR"*) ifd_nodesc_b=1 ;; esac
			if [ "$ifd_nodesc_a" -eq 1 ] && [ "$ifd_nodesc_b" -eq 1 ]; then
				echo "note: no Intel flash descriptor in either ROM; IFD layout diff not applicable"
			elif [ "$ifd_rc_a" -ne 0 ] || [ "$ifd_rc_b" -ne 0 ]; then
				echo "ifdtool inspection failed (a=$ifd_rc_a, b=$ifd_rc_b)"
				[ "$ifd_rc_a" -ne 0 ] && printf 'ifdtool (a):\n%s\n' "$ifd_a" || true
				[ "$ifd_rc_b" -ne 0 ] && printf 'ifdtool (b):\n%s\n' "$ifd_b" || true
				inspection_failed=1
				rom_tool_failed=1
			else
				diff -u \
					<(printf '%s\n' "$ifd_a" | normalize_rom_path "$rom_a") \
					<(printf '%s\n' "$ifd_b" | normalize_rom_path "$rom_b") | head -120 || true
			fi
		fi
		if [ -n "$cbf" ]; then
			echo "-- cbfstool print (diff) --"
			cbf_rc_a=0; cbf_rc_b=0
			cbf_a=$("$cbf" "$rom_a" print 2>&1) || cbf_rc_a=$?
			cbf_b=$("$cbf" "$rom_b" print 2>&1) || cbf_rc_b=$?
			if [ "$cbf_rc_a" -ne 0 ] || [ "$cbf_rc_b" -ne 0 ]; then
				echo "cbfstool inspection failed (a=$cbf_rc_a, b=$cbf_rc_b)"
				[ "$cbf_rc_a" -ne 0 ] && printf 'cbfstool (a):\n%s\n' "$cbf_a" || true
				[ "$cbf_rc_b" -ne 0 ] && printf 'cbfstool (b):\n%s\n' "$cbf_b" || true
				inspection_failed=1
				rom_tool_failed=1
			else
				# cbfstool print echoes the ROM path on line 1; rewrite the
				# path and its basename to <rom> so they don't show as a diff.
				# A failed normalization pipeline must not exit under set -e
				# with no verdict at all: treat it like a failed cbfstool
				# call — mark the deep-dive incomplete and keep going to the
				# summary, per the doc/zip-reproducibility.md contract.
				cbf_norm_rc=0
				cbf_a_norm=$(printf '%s\n' "$cbf_a" | normalize_rom_path "$rom_a" | awk -v b="$(basename -- "$rom_a")" 'NR==1{while((i=index($0,b))>0){$0=substr($0,1,i-1)"<rom>"substr($0,i+length(b))}} {print}') || cbf_norm_rc=$?
				cbf_b_norm=$(printf '%s\n' "$cbf_b" | normalize_rom_path "$rom_b" | awk -v b="$(basename -- "$rom_b")" 'NR==1{while((i=index($0,b))>0){$0=substr($0,1,i-1)"<rom>"substr($0,i+length(b))}} {print}') || cbf_norm_rc=$?
				if [ "$cbf_norm_rc" -ne 0 ]; then
					echo "cbfstool output normalization failed (rc=$cbf_norm_rc)" >&2
					inspection_failed=1
					rom_tool_failed=1
				else
					diff -u \
						<(printf '%s\n' "$cbf_a_norm") \
						<(printf '%s\n' "$cbf_b_norm") | head -120 || true
				fi
			fi
		fi
	fi
fi

# Compact summary for grep-friendly comparison triage.
echo
echo "== summary =="
echo "zip identical: ${zip_identical:-unknown}"
echo "members: identical=$members_identical different=$members_different only_in_first=$members_only_first only_in_second=$members_only_second cmp_error=$members_cmp_error"
hashes_header_status="n/a"
hashes_commit_status=""
# Both trees are symlink-free (refused during extraction), so -f suffices.
# An unreadable hashes.txt must not kill the run under set -e: report the
# header as unavailable; the unreadable-member marker noted during listing
# carries the incomplete status to the verdict.
if [ -f "$tmp/a/hashes.txt" ] && [ -f "$tmp/b/hashes.txt" ]; then
	hashes_header_unreadable=0
	h1=$(head -n 1 "$tmp/a/hashes.txt" 2>/dev/null) || { h1=""; hashes_header_unreadable=1; }
	h2=$(head -n 1 "$tmp/b/hashes.txt" 2>/dev/null) || { h2=""; hashes_header_unreadable=1; }
	if [ "$hashes_header_unreadable" -ne 0 ]; then
		hashes_header_status="unavailable (unreadable)"
	elif [ "$h1" = "$h2" ]; then
		hashes_header_status="same ($h1)"
		# Parse "timestamp commit clean|dirty..." form when present.
		h_commit=$(printf '%s\n' "$h1" | awk '{print $3}')
		h_clean=$(printf '%s\n' "$h1" | awk '{print $4}')
		if [ -n "$h_commit" ] && [ -n "$h_clean" ]; then
			hashes_commit_status="$h_commit $h_clean"
		fi
	else
		hashes_header_status="different"
	fi
elif [ -f "$tmp/a/hashes.txt" ] || [ -f "$tmp/b/hashes.txt" ]; then
	hashes_header_status="missing-in-one"
fi
echo "hashes.txt header: $hashes_header_status"
if [ -n "$hashes_commit_status" ]; then
	echo "hashes.txt commit: $hashes_commit_status"
fi

# A member or archive-byte comparison error is an incomplete comparison, not a
# confirmed difference: say NOT identical only when one was actually confirmed.
contents_confirmed_differ=0
if [ "$zip_identical" = no ] || [ "$members_different" -ne 0 ] || [ "$members_only_first" -ne 0 ] || [ "$members_only_second" -ne 0 ]; then
	contents_confirmed_differ=1
fi
# diff_rc keeps the content verdict; rc=1 also covers an incomplete ROM
# deep-dive and an incomplete member comparison.
diff_rc=$rc
if [ "$inspection_failed" -ne 0 ]; then
	rc=1
fi
# Exactly one result line per run, stating both facts when they combine.
if [ "$zip_identical" = yes ] && [ "$contents_confirmed_differ" -eq 0 ] && [ "$members_cmp_error" -ne 0 ] && [ "$rom_tool_failed" -ne 0 ]; then
	# No confirmed difference, but member bytes were not comparable
	# (byte-identical archives can hold the same unreadable member) and a
	# ROM tool failed as well: state both incomplete checks.
	echo "result: ZIP identical; member comparison incomplete; ROM inspection incomplete (see diagnostics above)"
elif [ "$zip_identical" = yes ] && [ "$contents_confirmed_differ" -eq 0 ] && [ "$members_cmp_error" -ne 0 ]; then
	# No confirmed difference, but member bytes were not comparable
	# (byte-identical archives can hold the same unreadable member).
	echo "result: ZIP identical; member comparison incomplete (see diagnostics above)"
elif [ "$diff_rc" -eq 0 ] && [ "$inspection_failed" -ne 0 ]; then
	if [ "$rom_tool_failed" -ne 0 ]; then
		echo "result: ZIP/member contents identical; ROM inspection incomplete (see diagnostics above)"
	else
		# Unreadable member(s) with the ROM check passed or not run: name
		# the check that was actually incomplete, not a ROM failure that
		# did not happen.
		echo "result: ZIP/member contents identical; member comparison incomplete (see diagnostics above)"
	fi
elif [ "$contents_confirmed_differ" -ne 0 ] && [ "$inspection_failed" -ne 0 ]; then
	if [ "$members_cmp_error" -ne 0 ] && [ "$rom_tool_failed" -ne 0 ]; then
		echo "result: NOT identical; member comparison and ROM inspection incomplete (see differences and diagnostics above)"
	elif [ "$members_cmp_error" -ne 0 ]; then
		# Unreadable member(s) with the ROM check passed or not run: name
		# the member check only.
		echo "result: NOT identical; member comparison incomplete (see differences and diagnostics above)"
	else
		echo "result: NOT identical; ROM inspection incomplete (see differences and diagnostics above)"
	fi
elif [ "$contents_confirmed_differ" -ne 0 ] && [ "$members_cmp_error" -ne 0 ]; then
	echo "result: NOT identical; member comparison incomplete (see differences and diagnostics above)"
elif [ "$zip_identical" = error ] && [ "$inspection_failed" -ne 0 ]; then
	# cmp could not read a staged ZIP and the ROM deep-dive also failed:
	# state both incompletes; the verdict must never claim identity. Name
	# the member error too when it is also incomplete: hiding it behind the
	# archive error would report a more complete run than it was.
	if [ "$members_cmp_error" -ne 0 ]; then
		echo "result: archive comparison incomplete: zip and member comparison errors with no confirmed member difference; ROM inspection incomplete (see diagnostics above)"
	else
		echo "result: archive comparison incomplete: zip comparison error with no confirmed member difference; ROM inspection incomplete (see diagnostics above)"
	fi
elif [ "$zip_identical" = error ] && [ "$contents_confirmed_differ" -eq 0 ]; then
	# cmp could not read a staged ZIP: incomplete unless a member comparison
	# independently confirmed a difference. The member check is itself
	# incomplete when its cmp failed: say so rather than let the archive
	# error stand for the whole run.
	if [ "$members_cmp_error" -ne 0 ]; then
		echo "result: archive comparison incomplete: zip and member comparison errors with no confirmed member difference (see diagnostics above)"
	else
		echo "result: archive comparison incomplete: zip comparison error with no confirmed member difference (see diagnostics above)"
	fi
elif [ "$rc" -eq 0 ]; then
	echo "result: reproducible for compared ZIP contents"
else
	echo "result: NOT identical (see differences above)"
fi
exit $rc
