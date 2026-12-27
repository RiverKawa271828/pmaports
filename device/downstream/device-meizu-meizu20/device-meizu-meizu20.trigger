#!/bin/sh
# Plasma Mobile 6.8.4 reactivates the active APN every time NM repopulates
# the wizard's radio delegates. Only explicit user input may change routes.
set -eu
page=/usr/share/plasma/mobileinitialstart/org.kde.plasma.mobileinitialstart.cellular/contents/ui/main.qml
[ -f "$page" ] || exit 0
# Limit the workaround to the layout verified on the device.
[ "$(sha256sum "$page" | cut -d' ' -f1)" = 7d1e939bd659164f00291d92ced63e8da9e32e8c1bc5dd1a38554d121ebccb27 ] || exit 0
sed -i '
  /FormCard.FormSwitchDelegate {/,/root.toggleMobileData();/s/onCheckedChanged:/onToggled:/
  /FormCard.FormRadioDelegate {/,/root.modem.activateProfile(connectionUni);/ {
    s/onCheckedChanged:/onClicked:/
    s/if (checked \&\& root.modem) {/if (checked \&\& root.modem \&\& root.modem.activeConnectionUni !== connectionUni) {/
  }
' "$page"
