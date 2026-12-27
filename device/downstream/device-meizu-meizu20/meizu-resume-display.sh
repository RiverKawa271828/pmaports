#!/bin/sh
# logind can receive the wake press before KWin reopens its input devices.
# Run after systemd-sleep thaws user.slice. Never inject a second power key.
set -eu
irq=$(cat /sys/power/pm_wakeup_irq) || exit 0
case "$irq" in ''|*[!0-9]*) exit 0 ;; esac
grep -Fx pmic_pwrkey "/sys/kernel/irq/$irq/actions" >/dev/null || exit 0
systemctl is-active --quiet plasma-mobile.service || exit 0
session=$(loginctl show-seat seat0 -p ActiveSession --value)
[ -n "$session" ] || exit 0
uid=$(loginctl show-session "$session" -p User --value)
case "$uid" in ''|0|*[!0-9]*) exit 0 ;; esac
# Use the session manager's Wayland socket and bus, never root's environment.
exec systemd-run --user --machine="$uid@.host" --collect --no-block \
    --property=RuntimeMaxSec=5s /usr/bin/env -u DISPLAY /usr/bin/kscreen-doctor --dpms on
