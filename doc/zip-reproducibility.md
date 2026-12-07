# Update ZIP inspection and reproducibility checks

`bin/compare-update-zip.sh` compares Heads x86 update ZIPs from the same board config and commit;
for package contents and manifest semantics, see
[build-artifacts.md](build-artifacts.md#size-and-hash-manifest-semantics).

## Comparison tool

`bin/compare-update-zip.sh` inspects and compares update ZIPs. `hashes.txt` is
the primary manifest signal; the summary reports ZIP identity, member counts,
and `hashes.txt` header/commit status.

```sh
# Inspect one ZIP (listing, member checksums/modes/mtimes, hashes header)
bin/compare-update-zip.sh build/x86/<board>/<pkg>.zip

# Compare two ZIPs from the same board config and commit
bin/compare-update-zip.sh /path/to/build/<pkg>.zip /path/to/reference/<pkg>.zip

# Same via the Makefile target (defaults ZIP to the board's update package)
make BOARD=<board> compare-zip [ZIP=<update.zip>] [REF=<other.zip>] [IFD_PLATFORM=<name>]
```

The `make compare-zip` recipe prefixes a dash-leading `ZIP`/`REF` value with
`./` so the path cannot be read as a script option; a missing `ZIP` (with no
built package to default to) is a usage error and exits 2.

Exit codes: **0** — single-ZIP inspection succeeded, or the compared ZIP/member
contents are identical; this does not guarantee a completed ROM deep-dive,
which is skipped with a note when tools are missing or an archive does not
contain exactly one ROM (silently when it holds none), while a descriptor-less
pair only notes the IFD diff as not applicable. **1** — the ZIPs differ, or
inspection was incomplete: the ROM deep-dive was cut short (tools present but
not runnable, a failed ROM-selection traversal — the extraction tree could
not be traversed to pick the ROM —, or a tool/normalization failure), or a
stored file member was unreadable (e.g. mode `000`) — even for
byte-identical ZIPs with no ROM, in which case the verdict reports the
established ZIP identity rather than a difference, or the archive byte
comparison could not be read (`cmp` error),
which reports an incomplete archive comparison rather than a difference. **2** — unusable input: usage error, a ZIP not
found, an unreadable or corrupt archive that cannot be extracted or inspected,
workspace creation or ownership check failure, refusal of symlink members, or
refusal of member names that cannot be extracted unambiguously (a name
collision Info-ZIP would silently overwrite).  These codes apply to
direct invocation of `bin/compare-update-zip.sh`; under `make compare-zip` the
make invocation itself exits non-zero when the wrapped script does, and does
not forward the script's exact code.  A meaningful comparison assumes both
ZIPs were built via `./docker_repro.sh` with the same image.

Each run prints exactly one `result:` line stating the verdict; a hash/size
manifest with zero parsable entries on both sides gets a format note instead
of a sorted entry diff.

Members are extracted to a temporary workspace under `${TMPDIR:-/tmp}` and
removed on exit. The comparison reports ZIP byte identity, per-member checksums
and diffs with normalized diff labels, and for the hash/size manifests
(`hashes.txt`/`sizes.txt`) a sorted entry diff. When member sets differ, raw ZIP byte offsets are omitted as
low-signal; see member diffs. An empty sorted diff while the raw files differ
can mean a header-only change, a member-entry order change, or another
difference outside the compared entries; it does not prove that ordering alone
changed. A non-empty sorted diff means the recorded entries differ.

## ROM deep-dive (automatic)

When two ZIPs are compared, the tool automatically looks for host-built
`ifdtool` and `cbfstool` only in the checkout's local `build/` tree, anchored to
the repository root: direct `coreboot-*` children of `build/{x86,ppc64}/` (each
compared ZIP's own arch first, then the other), then a board-matching pass that
tries each compared ZIP's board hint in turn (first side, then second side, each
within its own arch) over `coreboot-*/<board>/{<tool>,util/<tool>/<tool>}`
before any unrelated board output (probing the board-output children when a
ZIP path names no board), and only then a generic fallback pass over
`coreboot-*/{<tool>,util/<tool>/<tool>,util/<tool>}`. It never looks
up or executes tools from a `build/` tree derived
from a ZIP path. When found, it diffs `ifdtool -d` and `cbfstool print` output
for the extracted ROMs, inferring the IFD platform per ROM when a
board/coreboot config is discoverable: the board's own config, the coreboot
config it references via `CONFIG_COREBOOT_CONFIG`, or the generated
`.config` in the local build tree.

Each candidate tool is exec-smoked before acceptance: exit 126/127
(non-runnable, e.g. a broken ELF interpreter or missing loader) records the
candidate as unusable and falls through to the next; any other exit code
proves the binary ran and is accepted.  A platform hint found on only one
side is reused for both so `-p` stays comparable; with no hint, `ifdtool`
runs without `-p`, and its no-platform warning — identical on both sides —
cancels in the diff.  `--ifd-platform <name>` (also
`make compare-zip IFD_PLATFORM=<name>`) supplies the platform whenever
neither side yields an inferred platform: copied packages whose ZIP path
names no board, and equally board-named ZIPs whose generated coreboot
config is absent.  An inferred platform still wins whenever one is
discovered, and legacy ROMs stay platform-free without it.

If the tools are not found, comparison still completes and reports:

```text
note: ROM deep-dive skipped: ifdtool/cbfstool not found in local coreboot build outputs
```

Build the board locally (or otherwise provide those host tools in the checkout's
local `build/` tree) to enable the deep-dive. If a discovered tool fails or
output normalization fails, the comparison reports `ROM inspection incomplete`
and exits non-zero even if ZIP/member comparison found no differences; that does
not hide ZIP or member differences. ROMs without an Intel flash descriptor
(e.g. QEMU images) instead skip the `ifdtool` layout diff as not applicable, so
identical pairs still exit 0; the `cbfstool` portion still applies.

## Manual inspection

The script has no `--disassemble`/`--extract` option; for inspection, prefer
`bin/compare-update-zip.sh <zip> [zip2]` — it owns workspace creation and
cleanup, refuses symlink members and member names that cannot be extracted
unambiguously, clears `UNZIP`/`UNZIPOPT`, and prints notes
for skipped inspections. For ad-hoc extraction, use a fresh scratch directory
with `UNZIP`/`UNZIPOPT` cleared, and treat extracted members as untrusted
until inspected.

If you compare manifests manually, run in Bash if using process substitution,
verify manifests are readable, and confirm each yields at least one matching
hash entry before reporting a match.

## Interpreting results

- **ZIP and members identical**: bit-identical package for the compared
  contents (for a given board config and commit, when packaged contents match,
  with the same `zip` implementation and, for tarball builds, the same fallback
  timestamp source).
- **`hashes.txt` differs but sorted entries match**: the difference is outside
  the compared entries — a header-only change, a member-entry order change, or
  other content. A deterministic build sorts `do-cpio` member listings; compare
  the raw files to tell these cases apart.
- **ROM/`sha256sum.txt` differ**: compare the ROM digests or bytes first.
  `sha256sum.txt` also records the ROM filename, so identical ROM bytes under
  different names make that file differ without any flash-region change. Only
  when the ROM bytes actually differ should you use the automatic ROM deep-dive
  or run `ifdtool`/`cbfstool` manually to attribute the difference to flash
  regions or CBFS.
- **Same commit/config, different contents**: byte-identical manifests/ZIPs require
  identical packaged contents; compare as a reproducibility test, not a proof
  that a ROM rebuilt identically (see [reproducible-builds.md](reproducible-builds.md)).
