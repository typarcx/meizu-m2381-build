#!/usr/bin/env bash
# Post-build verification for the Meizu 20 flash package.
# build.sh runs this automatically at the end of every build. Standalone usage:
#   ./verify.sh [spoof-dir] [kernel-src] [checksum-file]
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SPOOF_DIR=${1:-$BASE_DIR/spoof}
KERNEL_SRC=${2:-${KERNEL_SRC:-$(dirname -- "$BASE_DIR")/meizu20-linux}}
CHECKSUM_FILE=${3:-$BASE_DIR/SHA256SUMS.txt}
KERNEL_IMAGE="$KERNEL_SRC/arch/arm64/boot/Image"
KERNEL_DTB="$KERNEL_SRC/arch/arm64/boot/dts/qcom/sm8550-meizu-20.dtb"
MODULES_ARCHIVE="$BASE_DIR/source/userdata/kernel-modules.tar.gz"
INIT_SOURCE="$BASE_DIR/source/init_boot/init.c"

ok() { printf '  OK: %s\n' "$*"; }
die() { printf '  FAIL: %s\n' "$*" >&2; exit 1; }

for cmd in aarch64-linux-gnu-gcc avbtool cmp cpio git python3 sha256sum tar \
	unpack_bootimg zstd; do
	command -v "$cmd" >/dev/null || die "required command not found: $cmd"
done

[[ -s "$CHECKSUM_FILE" ]] || die "checksum file missing: $CHECKSUM_FILE"
[[ -d "$SPOOF_DIR" ]] || die "spoof directory missing: $SPOOF_DIR"

TMP=$(mktemp -d "$BASE_DIR/source/.verify.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

printf '[verify] post-build verification (%s)\n' "$SPOOF_DIR"

# Resolve image filenames from the checksum manifest (debug builds use -debug.img).
mapfile -t IMG_NAMES < <(awk 'NF >= 2 { n = $2; sub(/^.*\//, "", n); print n }' "$CHECKSUM_FILE")
name_for() {
	local want=$1 alt n
	alt="${want%.img}-debug.img"
	for n in "${IMG_NAMES[@]}"; do
		[[ "$n" == "$want" || "$n" == "$alt" ]] && { printf '%s' "$n"; return 0; }
	done
	return 1
}
BOOT_NAME=$(name_for boot.img) || die "boot.img not listed in checksum manifest"
INIT_BOOT_NAME=$(name_for init_boot.img) || die "init_boot.img not listed"
VENDOR_BOOT_NAME=$(name_for vendor_boot.img) || die "vendor_boot.img not listed"
DTBO_NAME=$(name_for dtbo.img) || die "dtbo.img not listed"
VBMETA_NAME=$(name_for vbmeta.img) || die "vbmeta.img not listed"

# 1. Read back the checksum manifest (paths are relative to BASE_DIR).
N=0
while read -r line; do
	[[ -n "$line" ]] || continue
	( cd "$BASE_DIR" && printf '%s\n' "$line" | sha256sum -c - >/dev/null ) \
		|| die "checksum mismatch: $line"
	N=$((N + 1))
done < "$CHECKSUM_FILE"
[[ "$N" -eq 6 ]] || die "expected 6 checksum entries, got $N"
ok "checksum readback ($N/6)"

# 2. Kernel source tree is still at the pinned commit.
COMMIT=$(sed -n 's/^KERNEL_COMMIT=//p' "$BASE_DIR/kernel.lock" | head -n 1)
[[ -n "$COMMIT" ]] || die "kernel.lock has no KERNEL_COMMIT"
HEAD=$(git -C "$KERNEL_SRC" rev-parse HEAD 2>/dev/null) \
	|| die "cannot read git HEAD in $KERNEL_SRC"
[[ "$HEAD" == "$COMMIT" ]] || die "kernel HEAD $HEAD != kernel.lock $COMMIT"
ok "kernel HEAD pinned ($HEAD)"

# 3. boot.img carries the freshly built kernel Image.
unpack_bootimg --boot_img "$SPOOF_DIR/$BOOT_NAME" --out "$TMP/boot" \
	> "$TMP/boot.txt" 2>&1 || die "cannot unpack $BOOT_NAME"
cmp -s "$TMP/boot/kernel" "$KERNEL_IMAGE" \
	|| die "boot.img kernel differs from $KERNEL_IMAGE"
ok "boot.img kernel == kernel Image ($(stat -c %s "$KERNEL_IMAGE") B)"

# 4. vendor_boot.img carries the mainline DTB built with DTC_FLAGS=-@.
unpack_bootimg --boot_img "$SPOOF_DIR/$VENDOR_BOOT_NAME" --out "$TMP/vb" \
	> "$TMP/vb.txt" 2>&1 || die "cannot unpack $VENDOR_BOOT_NAME"
cmp -s "$TMP/vb/dtb" "$KERNEL_DTB" \
	|| die "vendor_boot dtb differs from $KERNEL_DTB"
ok "vendor_boot dtb == kernel mainline dtb ($(stat -c %s "$KERNEL_DTB") B)"

# 5. init_boot initramfs contains only /init, rebuilt from the current init.c.
unpack_bootimg --boot_img "$SPOOF_DIR/$INIT_BOOT_NAME" --out "$TMP/ib" \
	> "$TMP/ib.txt" 2>&1 || die "cannot unpack $INIT_BOOT_NAME"
mkdir -p "$TMP/root"
( cd "$TMP/root" && zstd -dcq "$TMP/ib/ramdisk" | cpio -idm --quiet ) \
	> "$TMP/cpio.txt" 2>&1 || die "cannot unpack initramfs cpio"
[[ -s "$TMP/root/init" ]] || die "init_boot initramfs does not contain /init"
[[ $(cd "$TMP/root" && find . -mindepth 1 | wc -l) -eq 1 ]] \
	|| die "init_boot initramfs must contain only /init"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wno-format-truncation \
	-o "$TMP/init.rebuilt" "$INIT_SOURCE" > "$TMP/gcc.txt" 2>&1 \
	|| die "cannot rebuild init.c"
cmp -s "$TMP/init.rebuilt" "$TMP/root/init" \
	|| die "initramfs /init differs from a rebuild of init.c"
ok "init_boot /init == rebuilt from init.c"

# 6. Replay the ABL ApplyOverlay fixup contract against the final DTBO.
if ! python3 - "$TMP/vb/dtb" "$SPOOF_DIR/$DTBO_NAME" <<'PY'
import struct
import sys

MAGIC = 0xD00DFEED


def be32(d, o):
    return struct.unpack_from('>I', d, o)[0]


def al(x, a):
    return (x + a - 1) // a * a


def check(cond, msg):
    if not cond:
        print('  FAIL: ' + msg, file=sys.stderr)
        raise SystemExit(1)


def parse(dtb):
    check(be32(dtb, 0) == MAGIC, 'not a flattened device tree')
    o_st, o_str, sz = be32(dtb, 8), be32(dtb, 12), be32(dtb, 32)
    strs = dtb[o_str:o_str + sz]
    o, path, props = o_st, [], {}
    while o + 4 <= len(dtb):
        tag = be32(dtb, o)
        o += 4
        if tag == 1:
            e = dtb.find(b'\x00', o)
            path.append(dtb[o:e].decode())
            o = al(e + 1, 4)
            props['/' + '/'.join(x for x in path if x)] = {}
        elif tag == 2:
            path.pop()
        elif tag == 3:
            ln, no = be32(dtb, o), be32(dtb, o + 4)
            o += 8
            e = strs.find(b'\x00', no)
            nm = strs[no:e].decode()
            val = bytes(dtb[o:o + ln])
            o = al(o + ln, 4)
            props['/' + '/'.join(x for x in path if x)][nm] = val
        elif tag == 4:
            pass
        elif tag == 9:
            break
    return props


base = parse(open(sys.argv[1], 'rb').read())
dtbo = open(sys.argv[2], 'rb').read()
m, total, hs, es, ec, eo = [be32(dtbo, i * 4) for i in range(6)]
check(m == 0xD7B7AB1E, 'dtbo magic mismatch')
check('/__symbols__' in base, 'Bad main_symbols in ufdt_overlay_do_fixups')
syms = {k: v.split(b'\x00')[0].decode() for k, v in base['/__symbols__'].items()}
check(ec == 10, 'dtbo entry_count is %d, expected 10' % ec)
required = set()
for i in range(ec):
    f = [be32(dtbo, eo + i * es + j * 4) for j in range(8)]
    ov = parse(dtbo[f[1]:f[1] + f[0]])
    check('/__fixups__' in ov, 'Bad overlay_fixups in ufdt_overlay_do_fixups (entry %d)' % i)
    fix = list(ov['/__fixups__'].keys())
    required.update(fix)
    for s in fix:
        check(s in syms, 'entry %d: symbol %s missing from base /__symbols__' % (i, s))
        target = syms[s]
        check(target in base, 'entry %d: target %s not in base' % (i, target))
        check('phandle' in base[target], 'entry %d: target %s has no phandle' % (i, target))
    check(ov.get('/fragment@0/__overlay__') == {}, 'entry %d: __overlay__ is not empty' % i)
    check(ov['/__fixups__'].get('spmi_bus', b'').startswith(b'/fragment@0:target:0'),
          'entry %d: spmi_bus fixup path wrong' % i)
    check(ov['/fragment@0'].get('target') == b'\xff\xff\xff\xff',
          'entry %d: target is not a phandle placeholder' % i)
    check(ov['/'].get('meizu,selfmade') == b'1\x00', 'entry %d: root package tag missing' % i)
print('  OK: ABL fixup contract (base symbols=%d, required=%d, entries=%d)'
      % (len(syms), len(required), ec))
print('  OK: 10/10 empty overlay + valid spmi_bus fixup + root-only tag')
PY
then
	die "ABL fixup contract / empty-overlay verification failed"
fi

# 7. Module package matches the running kernel release.
MOD_REL=$(tar -tzf "$MODULES_ARCHIVE" \
	| sed -n 's#^lib/modules/\([^/]*\)/modules\.dep$#\1#p' | head -n 1)
KREL=$(cat "$KERNEL_SRC/include/config/kernel.release")
[[ -n "$MOD_REL" && "$MOD_REL" == "$KREL" ]] \
	|| die "module package release '$MOD_REL' != kernel.release '$KREL'"
ok "module package release == kernel.release ($KREL)"

# 8. AVB chain over the final on-disk images.
( cd "$SPOOF_DIR" && avbtool verify_image --image "$VBMETA_NAME" \
	--follow_chain_partitions ) > "$TMP/avb.txt" 2>&1 \
	|| { tail -n 20 "$TMP/avb.txt" >&2; die "AVB chain verification failed"; }
ok "AVB chain verification"

printf '[verify] all checks passed\n'
