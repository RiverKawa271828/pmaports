#!/bin/sh
set -eu

# Plasma Mobile 6.8.4 leaves the PIN prompt active when fingerprint PAM
# times out. On wake, let KScreenLocker restart any idle authenticator.
# Accept both package trigger orders (stock and meizu20-tools ring).
screen=/usr/share/plasma/shells/org.kde.plasma.mobileshell/contents/lockscreen/LockScreen.qml
if [ -f "$screen" ]; then
	case "$(sha256sum "$screen" | cut -d' ' -f1)" in
	8103683364b118863deaad32383150f36b42360501cedd301a3d6f1170ced9a1|\
	878847a45805da4a784b9fb9c16ea5e8d58aea6acf2f38c2879437f7113cfb7f)
		sed -i '/^        onDpmsTurnedOff: /i\
        onDpmsTurnedOn: (screen) => {\
            if (screen.name === Screen.name && root.lockScreenState.isFingerprintSupported\
                    && !root.lockScreenState.canBeUnlocked && !root.lockScreenState.waitingForAuth\
                    && !authenticator.inPasswordDelay) {\
                authenticator.startAuthenticating();\
            }\
        }\
' "$screen"
		;;
	esac
fi

# Plasma Mobile 6.8.4 reactivates the active APN every time NM repopulates
# the wizard's radio delegates. Only explicit user input may change routes.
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
