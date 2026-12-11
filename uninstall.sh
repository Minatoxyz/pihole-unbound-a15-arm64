#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/common.sh"
MODE=$(cat "$BASE/private_dns_mode" 2>/dev/null)

fw_down
stop_all
kill_chroot "$BASE/rootfs.new"
umount_chroot "$BASE/rootfs.new"
rm -f "$CREDS" "$CREDS.tmp" "$BASE/set_password" "$BASE/reset_2fa"
safe_rm "$BASE"

if [ -n "$MODE" ]; then
  (
    until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
    restore_private_dns "$MODE"
  ) >/dev/null 2>&1 &
fi
