#!/bin/sh
# Configure a USB composite gadget (CDC ACM serial + RNDIS network) on the
# first available UDC.  Run at boot by usb-gadget.service; safe to re-run.
set -eu

CONFIGFS=/sys/kernel/config
GADGET="$CONFIGFS/usb_gadget/g1"
UDC_DIR=/sys/class/udc
UDC=""

for u in "$UDC_DIR"/*; do
	[ -e "$u" ] || continue
	UDC=${u##*/}
	break
done
if [ -z "$UDC" ]; then
	echo "usb-gadget: no UDC registered, nothing to bind"
	exit 0
fi

mountpoint -q "$CONFIGFS" || mount -t configfs none "$CONFIGFS"
mkdir -p "$CONFIGFS/usb_gadget"

if [ -e "$GADGET/UDC" ] && [ "$(cat "$GADGET/UDC" 2>/dev/null || true)" = "$UDC" ]; then
	echo "usb-gadget: already bound to $UDC"
	exit 0
fi

if [ -d "$GADGET" ]; then
	# Unbind and drop a stale/partial gadget before recreating it.
	printf '' > "$GADGET/UDC" 2>/dev/null || true
	rm -rf "$GADGET" 2>/dev/null || true
fi
mkdir -p "$GADGET"

echo 0x1d6b > "$GADGET/idVendor"
echo 0x0104 > "$GADGET/idProduct"
echo 0x0100 > "$GADGET/bcdDevice"
echo 0x0200 > "$GADGET/bcdUSB"

mkdir -p "$GADGET/strings/0x409"
echo "Meizu" > "$GADGET/strings/0x409/manufacturer"
echo "m2381 mainline gadget" > "$GADGET/strings/0x409/product"
echo "MZ2381000001" > "$GADGET/strings/0x409/serialnumber"

mkdir -p "$GADGET/configs/c.1/strings/0x409"
echo "acm+ncm" > "$GADGET/configs/c.1/strings/0x409/configuration"
echo 250 > "$GADGET/configs/c.1/MaxPower"

mkdir -p "$GADGET/functions/acm.GS0"
mkdir -p "$GADGET/functions/ncm.0"
echo "02:1a:11:00:00:01" > "$GADGET/functions/ncm.0/host_addr"
echo "02:1a:11:00:00:02" > "$GADGET/functions/ncm.0/dev_addr"
echo "usb%d" > "$GADGET/functions/ncm.0/ifname"

ln -sfn "$GADGET/functions/acm.GS0" "$GADGET/configs/c.1/acm.GS0"
ln -sfn "$GADGET/functions/ncm.0" "$GADGET/configs/c.1/ncm.0"

# Microsoft OS descriptors so Windows binds its inbox RNDIS driver.
mkdir -p "$GADGET/os_desc"
echo 1 > "$GADGET/os_desc/use"
echo 0xcd > "$GADGET/os_desc/b_vendor_code"
echo "MSFT100" > "$GADGET/os_desc/qw_sign"
ln -sfn "$GADGET/configs/c.1" "$GADGET/os_desc/c.1"

echo "$UDC" > "$GADGET/UDC"
echo "usb-gadget: bound $UDC (acm.GS0 + ncm.0)"
