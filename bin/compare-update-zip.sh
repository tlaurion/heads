#!/usr/bin/env bash
#
# compare-update-zip.sh - inspect and compare Heads update ZIPs
#
# A Heads x86 update ZIP (produced by the Makefile update-package rule) packs
# the ROM, sha256sum.txt, and hashes.txt. hashes.txt is a build-system manifest
# (commit-derived header plus per-artifact and per-cpio-member hashes) carried
# inside the ZIP. With deterministic packaging, the ZIP should be bit-identical
# for a given commit when its packaged contents match.
#
# This script inspects ZIP/member metadata and contents, compares two ZIPs, and
# prints a compact summary to attribute differences: whole-archive/byte identity,
# per-member diffs with normalized diff labels, and for hashes.txt/sizes.txt a
# sorted entry diff that distinguishes member-order differences from content
# differences. When two ZIPs are compared, it automatically runs host-built
# coreboot utilities (ifdtool/cbfstool) from the checkout's local build/ tree to diff
# IFD/CBFS layout when those tools are discoverable.

set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)

usage() {
	cat >&2 <<'EOF'
Usage: compare-update-zip.sh <zip> [zip2]

Inspect a Heads update ZIP, or compare two ZIPs for same-commit reproducibility.
hashes.txt is the primary manifest signal; the summary reports ZIP identity,
member counts, and hashes.txt header/commit status.

  <zip>         Inspect ZIP and exit 0
  <zip> [zip2]  Compare two ZIPs; exit 0 if identical, 1 if different or ROM inspection incomplete

Exit 2 marks unusable input rather than a difference: usage error, ZIP not found,
unreadable or corrupt archive that cannot be extracted, workspace ownership
check failure, or refused symlink members.

Members are extracted to a temporary workspace under ${TMPDIR:-/tmp} and removed
on exit. When two ZIPs are compared and host-built ifdtool/cbfstool are found in
the checkout's local build/ outputs, ROM structure (IFD/CBFS) is diffed
automatically. These tools are never looked up in a build/ tree derived from a
ZIP path.
EOF
	exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || usage
zip1=$1
zip2=${2:-}
[ -f "$zip1" ] || { echo "not found: $zip1" >&2; exit 2; }
if [ -n "$zip2" ] && [ ! -f "$zip2" ]; then
	echo "not found: $zip2" >&2
	exit 2
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cmp-update-zip.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
[ -d "$tmp" ] && [ ! -L "$tmp" ] && [ "$(stat -c '%u' "$tmp")" = "$(id -u)" ] || { echo "workspace ownership check failed: $tmp" >&2; exit 2; }
extract_abs=$tmp

# Stage inputs under fixed names so the unzip/cmp operands are plain paths
# under our control: a user-supplied name beginning with '-' is misparsed by
# unzip as options (bracket characters, by contrast, are opened literally),
# and the byte comparison below uses these staged copies so the inspected
# bytes are the compared ones.
if ! cp -- "$zip1" "$tmp/input1.zip"; then
	echo "result: FAILED - $zip1: unreadable (cp error)"
	exit 2
fi
if [ -n "$zip2" ]; then
	if ! cp -- "$zip2" "$tmp/input2.zip"; then
		echo "result: FAILED - $zip2: unreadable (cp error)"
		exit 2
	fi
fi

# Locate a host-built coreboot utility (ifdtool/cbfstool) in the checkout's
# local build/ tree, anchored to the repository root (not caller CWD). Arch and
# board are parsed from the compared ZIP paths only to narrow the search, and
# each compared ZIP's board hint is tried before unrelated board outputs;
# tools are never looked up in or executed from a ZIP-derived build/ tree.
# Only coreboot build outputs are trusted: candidates under the physical
# extraction root are filtered out so a crafted archive can never supply an
# executable that is run here.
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

# Exec-smoke one candidate: a trusted executable must also be runnable.
# rc 126/127 (broken ELF interpreter, missing loader) means unusable: record
# it and fall through to the next candidate. Any other exit (including a
# usage error) proves the binary executed and is accepted.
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

# Parse arch and board from a ZIP path under build/<arch>/<board>/. Sets
# z_arch, z_board (empty when not discoverable from the path).
zip_build_context() {
	local z=$1
	z_arch="" z_board=""
	case "$z" in
		*/build/*/*/*|build/*/*/*) z_board=$(echo "$z" | sed -n 's#.*build/[^/]*/\([^/]*\)/.*#\1#p') ;;
	esac
	case "$z" in
		*/build/*/*|build/*/*) z_arch=$(echo "$z" | sed -n 's#.*build/\([^/]*\)/.*#\1#p') ;;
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
	local name=$1 z=$2 z2=${3:-} c b f side arch board
	local z_arch z_board z1_arch z1_board z2_arch z2_board build_root
	local -a boards coreboot_dirs
	# Resolve the board context of every compared ZIP before searching: a
	# board hint from either side must be tried before unrelated board
	# outputs, so a hintless first ZIP cannot select another board's tool
	# while the second ZIP names the board that built it.
	zip_build_context "$z"
	z1_arch=$z_arch z1_board=$z_board
	if [ -n "$z2" ]; then
		zip_build_context "$z2"
		z2_arch=$z_arch z2_board=$z_board
	else
		z2_arch="" z2_board=""
	fi
	# Trust boundary: only look up tools in the checkout's local build/
	# directory, anchored to the repo root. Never execute binaries from a
	# build/ tree derived from the ZIP path, which may come from an untrusted or
	# arbitrary location.
	build_root="$REPO_ROOT/build"
	[ -d "$build_root" ] && [ ! -L "$build_root" ] || return 1
	# Pass 1: executables matching either ZIP's board hint, each within its
	# own arch preference. Both hints are tried before any unrelated board
	# output so the board that built the tool wins even when only the
	# second ZIP names it; generic fallbacks stay deferred to pass 3.
	for side in 1 2; do
		if [ "$side" = 1 ]; then
			arch=$z1_arch board=$z1_board
		else
			arch=$z2_arch board=$z2_board
		fi
		[ -n "$board" ] || continue
		list_coreboot_dirs "$arch"
		for c in "${coreboot_dirs[@]+"${coreboot_dirs[@]}"}"; do
			[ -d "$c/$board" ] && [ ! -L "$c/$board" ] || continue
			# Some tools are built in the board output directory,
			# flat or under its util/ subdirectory.
			for f in "$c/$board/$name" "$c/$board/util/$name/$name"; do
				try_tool_candidate "$f" "$name" && return 0
			done
		done
	done
	# Pass 2: any board's output executables, only after both ZIPs' hints.
	# Probe the direct (non-symlink) board-output children of each coreboot
	# build, never extraction trees.
	list_coreboot_dirs "$z1_arch"
	for c in "${coreboot_dirs[@]+"${coreboot_dirs[@]}"}"; do
		boards=()
		for b in "$c"/*; do
			[ -d "$b" ] && [ ! -L "$b" ] || continue
			[ "$(basename "$b")" = util ] && continue
			case "$b" in "$extract_abs"/*) continue ;; esac
			boards+=("$(basename "$b")")
		done
		for b in "${boards[@]}"; do
			[ -d "$c/$b" ] && [ ! -L "$c/$b" ] || continue
			# Some tools are built in the board output directory,
			# flat or under its util/ subdirectory.
			for f in "$c/$b/$name" "$c/$b/util/$name/$name"; do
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

# Best-effort per-ROM IFD platform inference. Returns an ifdtool platform name
# (e.g. "adl", "ifd2") or empty when no platform hint is discoverable. Configs
# are read only from the checkout repo root, never from ZIP-derived paths.
infer_ifd_platform() {
	local z=$1 cfg platform=""
	local z_arch z_board build_root
	local -a cfgs
	zip_build_context "$z"
	# Trust boundary: configs come only from checkout paths anchored to the
	# repo root. Never read configs from a build/ tree derived from the ZIP path.
	build_root="$REPO_ROOT/build"
	# Check board-local configs first, then coreboot build configs for the board.
	cfgs=()
	if [ -n "$z_board" ]; then
		[ -f "$REPO_ROOT/boards/$z_board/$z_board.config" ] && [ ! -L "$REPO_ROOT/boards/$z_board/$z_board.config" ] && cfgs+=("$REPO_ROOT/boards/$z_board/$z_board.config")
		if [ -n "$z_arch" ] && [ -d "$build_root/$z_arch" ] && [ ! -L "$build_root/$z_arch" ]; then
			for cfg in "$build_root/$z_arch/coreboot-"*/"$z_board"/.config "$build_root/$z_arch/$z_board"/.config "$build_root/$z_arch/$z_board"/config/.config; do
				[ -f "$cfg" ] && [ ! -L "$cfg" ] && cfgs+=("$cfg")
			done
		fi
	fi
	for cfg in "${cfgs[@]+"${cfgs[@]}"}"; do
		platform=$(grep '^CONFIG_IFD_CHIPSET=' "$cfg" 2>/dev/null | cut -d'"' -f2 || true)
		[ -n "$platform" ] && { echo "$platform"; return 0; }
	done
	# No explicit CONFIG_IFD_CHIPSET hint: leave platform empty so ifdtool
	# runs without -p, which is correct for IFDv1 boards (Lynx/Wildcat Point).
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

# Pick the single ROM in one extracted tree, independent of member names.
select_rom() {
	local dir=$1 f n=0 out=""
	while IFS= read -r -d '' f; do
		n=$((n + 1))
		out=$f
	done < <(find "$dir" -type f -name '*.rom' -print0 2>/dev/null)
	[ "$n" -le 1 ] || { echo "multiple ROMs in $dir; skipping ROM deep-dive" >&2; return 1; }
	[ "$n" -eq 1 ] && printf '%s' "$out"
	return 0
}

# Print archive details and checksums/modes/mtimes for every member, then
# extract members into the given directory for byte-level comparison.
inspect() {
	local z=$1 out=$2 label=$3 unzip_rc
	mkdir -p "$out"
	echo "== archive: $label"
	printf '%s  %s\n' "$(sha256sum "$z" | cut -d' ' -f1)" "$label"
	echo "-- listing --"
	{ env UNZIP= UNZIPOPT= unzip -lv "$z" || env UNZIP= UNZIPOPT= unzip -l "$z"; } 2>/dev/null | grep -v '^Archive:' || true
	echo "-- members --"
	unzip_rc=0
	env UNZIP= UNZIPOPT= unzip -q -o "$z" -d "$out" || unzip_rc=$?
	if [ "$unzip_rc" -ne 0 ]; then
		echo "result: FAILED - $label: unzip error (rc=$unzip_rc)"
		exit 2
	fi
	if [ -n "$(find "$out" -type l -print -quit 2>/dev/null)" ]; then
		echo "refusing symlink members in $z" >&2
		echo "result: FAILED - $label: refusing symlink members"
		exit 2
	fi
	( CDPATH= cd -- "$out" && find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
		sha256sum "$f"
		stat -c '%a %Y %n' "$f"
	done )
	if [ -f "$out/hashes.txt" ] && [ ! -L "$out/hashes.txt" ]; then
		echo "-- hashes.txt header --"
		head -n 1 "$out/hashes.txt"
	fi
}

inspect "$tmp/input1.zip" "$tmp/a" "$zip1"

if [ -z "$zip2" ]; then
	echo
	echo "result: inspection ok: $zip1"
	exit 0
fi

echo
inspect "$tmp/input2.zip" "$tmp/b" "$zip2"

echo
echo "== comparison: $zip1 vs $zip2 =="
member_sets_differ=0
cmp -s \
	<(CDPATH= cd -- "$tmp/a" && find . -type f -print0 | LC_ALL=C sort -z) \
	<(CDPATH= cd -- "$tmp/b" && find . -type f -print0 | LC_ALL=C sort -z) \
	|| member_sets_differ=1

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
		cmp -l "$tmp/input1.zip" "$tmp/input2.zip" | head -20 || true
	fi
	rc=1
else
	echo "zip: comparison error (cmp exit $cmp_rc)" >&2
	zip_identical=no
	rc=1
fi

# Compare every member present in either archive. For manifest files, also
# compare the sorted hash-entry lines so an empty sorted diff reveals an
# ordering-only difference in otherwise identical content.
members_identical=0
members_different=0
members_only_first=0
members_only_second=0
while IFS= read -r -d '' m; do
	ma="$tmp/a/$m"; mb="$tmp/b/$m"
	if [ ! -f "$ma" ]; then
		echo "member only in second: $m"
		members_only_second=$((members_only_second + 1))
		rc=1
		continue
	fi
	if [ ! -f "$mb" ]; then
		echo "member only in first: $m"
		members_only_first=$((members_only_first + 1))
		rc=1
		continue
	fi
	member_cmp_rc=0
	cmp -s "$ma" "$mb" || member_cmp_rc=$?
	if [ "$member_cmp_rc" -eq 0 ]; then
		echo "member identical: $m"
		members_identical=$((members_identical + 1))
	elif [ "$member_cmp_rc" -eq 1 ]; then
		echo "member different: $m"
		members_different=$((members_different + 1))
		diff -u -L "$zip1:$m" -L "$zip2:$m" "$ma" "$mb" | head -80 || true
		case "$(basename "$m")" in
			hashes.txt|sizes.txt)
				if [ "$(basename "$m")" = sizes.txt ]; then
					entry='^[[:space:]]*[0-9][0-9]*:'
				else
					entry='^[\\]\?[0-9a-f]\{64\}  '
				fi
				entries_a=$(grep "$entry" "$ma" | LC_ALL=C sort || true)
				entries_b=$(grep "$entry" "$mb" | LC_ALL=C sort || true)
				if [ -z "$entries_a" ] && [ -z "$entries_b" ]; then
					echo "note: no parsable $(basename "$m") entries (unexpected format)"
				else
					echo "-- sorted entry diff (header/order-only differences excluded) --"
					diff -u \
						-L "$zip1:$m (sorted entries)" \
						-L "$zip2:$m (sorted entries)" \
						<(printf '%s\n' "$entries_a") \
						<(printf '%s\n' "$entries_b") | head -80 || true
				fi
				;;
		esac
		rc=1
	else
		echo "member comparison error (cmp exit $member_cmp_rc): $m" >&2
		rc=1
	fi
done < <( { (CDPATH= cd -- "$tmp/a" && find . -type f -print0); (CDPATH= cd -- "$tmp/b" && find . -type f -print0); } 2>/dev/null | LC_ALL=C sort -zu )

# Automatically diff ROM structure with host-built coreboot tools when two
# ROMs are compared and the tools are discoverable in local build outputs.
# ifdtool's find_fd() (coreboot util/ifdtool/ifdtool.c) prints exactly this
# line when its FLVALSIG 0x0FF0A55A scan finds no Intel flash descriptor, and
# the -d dump then exits non-zero: descriptor-less ROMs (e.g. QEMU images).
IFD_NO_DESCRIPTOR='No Flash Descriptor found in this image'
inspection_failed=0
rom_a=$(select_rom "$tmp/a") || rom_a=""
rom_b=$(select_rom "$tmp/b") || rom_b=""
if [ -n "$rom_a" ] && [ -n "$rom_b" ]; then
	# Both compared ZIPs' board hints drive discovery (find_tool pass 1), so
	# a hintless first ZIP cannot select an unrelated board's tool while the
	# second ZIP names the board that built it.
	ifd=$(find_tool ifdtool "$zip1" "$zip2" || true)
	cbf=$(find_tool cbfstool "$zip1" "$zip2" || true)
	if [ -z "$ifd" ] && [ -z "$cbf" ]; then
		echo
		if [ -e "$tmp/unusable-ifdtool" ] || [ -e "$tmp/unusable-cbfstool" ]; then
			echo "note: ROM deep-dive incomplete: ifdtool/cbfstool present in local coreboot build outputs but not runnable"
			inspection_failed=1
		else
			echo "note: ROM deep-dive skipped: ifdtool/cbfstool not found in local coreboot build outputs"
		fi
	else
		echo
		echo "== ROM tools =="
		if [ -n "$ifd" ]; then
			echo "ifdtool: $ifd"
		elif [ -e "$tmp/unusable-ifdtool" ]; then
			echo "ifdtool: present in local coreboot build outputs but not runnable"
			inspection_failed=1
		else
			echo "ifdtool: not found in local coreboot build outputs"
		fi
		if [ -n "$cbf" ]; then
			echo "cbfstool: $cbf"
		elif [ -e "$tmp/unusable-cbfstool" ]; then
			echo "cbfstool: present in local coreboot build outputs but not runnable"
			inspection_failed=1
		else
			echo "cbfstool: not found in local coreboot build outputs"
		fi
		if [ -n "$ifd" ]; then
			echo "-- ifdtool -d (diff) --"
			ifd_platform_a=$(infer_ifd_platform "$zip1")
			ifd_platform_b=$(infer_ifd_platform "$zip2")
			if [ -n "$ifd_platform_a" ] && [ -z "$ifd_platform_b" ]; then
				ifd_platform_b=$ifd_platform_a
			elif [ -z "$ifd_platform_a" ] && [ -n "$ifd_platform_b" ]; then
				ifd_platform_a=$ifd_platform_b
			fi
			ifd_args_a=(-d); ifd_args_b=(-d)
			[ -n "$ifd_platform_a" ] && ifd_args_a=(-p "$ifd_platform_a" -d)
			[ -n "$ifd_platform_b" ] && ifd_args_b=(-p "$ifd_platform_b" -d)
			ifd_a=""; ifd_b=""; ifd_rc_a=0; ifd_rc_b=0
			ifd_a=$("$ifd" "${ifd_args_a[@]}" "$rom_a" 2>&1) || ifd_rc_a=$?
			ifd_b=$("$ifd" "${ifd_args_b[@]}" "$rom_b" 2>&1) || ifd_rc_b=$?
			# A missing Intel flash descriptor is not an inspection failure.
			# When BOTH ROMs report IFD_NO_DESCRIPTOR there is no IFD to diff:
			# note it as not applicable. A descriptor in only one ROM (or any
			# other ifdtool failure) keeps the inspection-failed path below.
			ifd_nodesc_a=0; ifd_nodesc_b=0
			if [ "$ifd_rc_a" -ne 0 ]; then
				case "$ifd_a" in *"$IFD_NO_DESCRIPTOR"*) ifd_nodesc_a=1 ;; esac
			fi
			if [ "$ifd_rc_b" -ne 0 ]; then
				case "$ifd_b" in *"$IFD_NO_DESCRIPTOR"*) ifd_nodesc_b=1 ;; esac
			fi
			if [ "$ifd_nodesc_a" -eq 1 ] && [ "$ifd_nodesc_b" -eq 1 ]; then
				echo "note: no Intel flash descriptor in either ROM; IFD layout diff not applicable"
			elif [ "$ifd_rc_a" -ne 0 ] || [ "$ifd_rc_b" -ne 0 ]; then
				echo "ifdtool inspection failed (a=$ifd_rc_a, b=$ifd_rc_b)"
				[ "$ifd_rc_a" -ne 0 ] && printf 'ifdtool (a):\n%s\n' "$ifd_a" || true
				[ "$ifd_rc_b" -ne 0 ] && printf 'ifdtool (b):\n%s\n' "$ifd_b" || true
				inspection_failed=1
			else
				diff -u \
					<(printf '%s\n' "$ifd_a" | normalize_rom_path "$rom_a") \
					<(printf '%s\n' "$ifd_b" | normalize_rom_path "$rom_b") | head -120 || true
			fi
		fi
		if [ -n "$cbf" ]; then
			echo "-- cbfstool print (diff) --"
			cbf_a=""; cbf_b=""; cbf_rc_a=0; cbf_rc_b=0
			cbf_a=$("$cbf" "$rom_a" print 2>&1) || cbf_rc_a=$?
			cbf_b=$("$cbf" "$rom_b" print 2>&1) || cbf_rc_b=$?
			if [ "$cbf_rc_a" -ne 0 ] || [ "$cbf_rc_b" -ne 0 ]; then
				echo "cbfstool inspection failed (a=$cbf_rc_a, b=$cbf_rc_b)"
				[ "$cbf_rc_a" -ne 0 ] && printf 'cbfstool (a):\n%s\n' "$cbf_a" || true
				[ "$cbf_rc_b" -ne 0 ] && printf 'cbfstool (b):\n%s\n' "$cbf_b" || true
				inspection_failed=1
			else
				cbf_a_norm=""; cbf_b_norm=""; cbf_norm_ok_a=0; cbf_norm_ok_b=0
				cbf_a_norm=$(printf '%s\n' "$cbf_a" | normalize_rom_path "$rom_a" | awk -v b="$(basename -- "$rom_a")" 'NR==1{while((i=index($0,b))>0){$0=substr($0,1,i-1)"<rom>"substr($0,i+length(b))}} {print}') && cbf_norm_ok_a=1 || cbf_norm_ok_a=0
				cbf_b_norm=$(printf '%s\n' "$cbf_b" | normalize_rom_path "$rom_b" | awk -v b="$(basename -- "$rom_b")" 'NR==1{while((i=index($0,b))>0){$0=substr($0,1,i-1)"<rom>"substr($0,i+length(b))}} {print}') && cbf_norm_ok_b=1 || cbf_norm_ok_b=0
				if [ "$cbf_norm_ok_a" -ne 1 ] || [ "$cbf_norm_ok_b" -ne 1 ]; then
					echo "cbfstool output normalization failed (a=$cbf_norm_ok_a, b=$cbf_norm_ok_b)"
					inspection_failed=1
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
echo "members: identical=$members_identical different=$members_different only_in_first=$members_only_first only_in_second=$members_only_second"
hashes_header_status="n/a"
hashes_commit_status=""
if [ -f "$tmp/a/hashes.txt" ] && [ ! -L "$tmp/a/hashes.txt" ] && [ -f "$tmp/b/hashes.txt" ] && [ ! -L "$tmp/b/hashes.txt" ]; then
	h1=$(head -n 1 "$tmp/a/hashes.txt")
	h2=$(head -n 1 "$tmp/b/hashes.txt")
	if [ "$h1" = "$h2" ]; then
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

diff_rc=$rc
if [ "$inspection_failed" -ne 0 ]; then
	rc=1
fi
# Exactly one result line per run, stating both facts when they combine.
if [ "$diff_rc" -eq 0 ] && [ "$inspection_failed" -ne 0 ]; then
	echo "result: ZIP/member contents identical; ROM inspection incomplete (see diagnostics above)"
elif [ "$inspection_failed" -ne 0 ]; then
	echo "result: NOT identical; ROM inspection incomplete (see differences and diagnostics above)"
elif [ "$rc" -eq 0 ]; then
	echo "result: reproducible for compared ZIP contents"
else
	echo "result: NOT identical (see differences above)"
fi
exit $rc
