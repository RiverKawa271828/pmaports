#!/bin/sh
# PrepareForSleep cancels verification, but the virtual reader may still be
# claimed when pam_fprintd releases it. Drop that claim before sleeping.
# The next PAM request starts fprintd through D-Bus. Leave the HAL running.
set -eu
systemctl is-active --quiet plasma-mobile.service || exit 0
systemctl is-active --quiet fprintd.service || exit 0
session=$(loginctl show-seat seat0 -p ActiveSession --value)
[ -n "$session" ] || exit 0
[ "$(loginctl show-session "$session" -p LockedHint --value)" = yes ] || exit 0
exec systemctl stop fprintd.service
