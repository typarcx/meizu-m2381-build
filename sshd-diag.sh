#!/bin/bash
# Temporary boot-time SSH diagnostics; output goes to the kernel log, which
# is printed on the USB ACM serial console captured by the host.
exec >/dev/kmsg 2>&1
echo "SSHD-DIAG: begin"
echo "SSHD-DIAG: ps-begin"
ps -ef | grep -E 'sshd|PID'
echo "SSHD-DIAG: journal-begin"
journalctl -b -u sshd --no-pager -l | tail -40
echo "SSHD-DIAG: ddd-begin"
sshd -ddd -p 2222 >/tmp/sshd-dbg 2>&1 &
p=$!
sleep 1
cat /tmp/sshd-dbg | tail -80
kill $p 2>/dev/null
echo "SSHD-DIAG: ddd-end"
echo "SSHD-DIAG: files-begin"
ls -l /etc/ssh /usr/lib/ssh /usr/share/empty.sshd
echo "SSHD-DIAG: end"
