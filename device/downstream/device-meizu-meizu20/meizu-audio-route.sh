#!/bin/sh
# Meizu 20 (m2381) daily-use playback routing - audio DSP round S2 (2026-12-05).
# Two jobs, both required for a desktop that makes sound after every boot:
#
# 1. BIND RETRY. The snd-sc8280xp machine driver does not autoprobe (of
#    modalias T(null)) and a single early bind write fails with -EAGAIN
#    while the ADSP/q6 components are still down (~90s boot). Poll-retry
#    the bind until card0 exists. The separate meizu-sndcard-bind unit
#    stays as a harmless early belt-and-braces attempt.
#
# 2. DSP SPEAKER-PROTECTION PATH AS THE DELIVERY (12-04 user verdict:
#    "no direct drive as delivery, align upstream/stock").  Both CS35L45
#    amps run their CSPL protection DSP (DACPCM=DSP_TX1), exactly like
#    stock Flyme.
#
#    CALIBRATION = stock "DSP Set" semantics via the S1 kernel controls
#    (fork 2399ff5a19c7).  The "SPK/RCV DSP Set CAL_*" mixer controls
#    only update driver-side cache (safe at any time, no firmware or
#    preload needed, PA cannot interfere); the kernel pushes them into
#    the CSPL XM coefficients at every DSP boot (pre_run, before core
#    start) and logs "DSP1: CSPL state=... CAL_R_SELECTED=...".  So the
#    whole runtime Preload 0 -> cd CAL_* -> Preload 1 dance is GONE.
#    The kernel-side flow also makes the r177 "wrote CAL while running"
#    hazard structurally impossible.
#
#    Values = THIS UNIT's factory calibration from the Flyme forensics
#    dump (same m2381): SPK 9599 / RCV 8626, ambient 30;
#    checksum = CAL_R + 1 (kernel derives it on the CAL_R write too).
#    Re-measure if the amps or speakers are ever replaced.
#
#    FAIL = STOP, NOT FALLBACK (12-04): if verification fails we log
#    "DSP PATH FAILED", drop /run/nura-audio/dsp-path-failed and leave
#    DACPCM untouched.  Direct drive is a MANUAL diagnostic pin only -
#    this script never auto-switches to it again.
#
#    Operating point (r44/r46 loudness round, user-tested): stream
#    volume 12740 (slider 60% = flyme 100% cap), SPK Digital 409 /
#    Analog 3, RCV Digital 375 / Analog 3.  The 44-char truncated name
#    below IS the real control name (the full "...Playback Volume"
#    name does not exist - set it and you silently keep zero).
# Idempotent; pure userspace; opens no PCM device (pulseaudio may own
# hw:0,0) - amixer only touches controls.

CARD=MEIZU20
BIND=/sys/bus/platform/drivers/snd-sc8280xp/bind
FAILFLAG=/run/nura-audio/dsp-path-failed

# --legacy keeps the r100 runtime cd CAL_* dance (transition insurance
# for a kernel without the S1 "DSP Set" controls; normal boots must not
# set this).
LEGACY=0
[ "$1" = "--legacy" ] && LEGACY=1

# r27: 150 x 3s = 450s budget. The ADSP boot (which the machine probe
# waits for) has been observed anywhere between ~75s and ~290s after
# boot (meizu-pas starts late on some boots); the first S3 attempt had
# a 270s budget and missed the ADSP by one retry cycle.
i=0
while [ $i -lt 150 ]; do
	test -d "/proc/asound/$CARD" && break
	echo sound > "$BIND" 2>/dev/null
	i=$((i + 1))
	sleep 3
done
test -d "/proc/asound/$CARD" || {
	echo "meizu-audio-route: card $CARD never appeared (ADSP up? amps bound?)"
	exit 1
}

mkdir -p /run/nura-audio
rm -f "$FAILFLAG"

# r30: no output suppression - every cset result is logged so a boot
# log doubles as mixer-state evidence.
for c in \
	'SECONDARY_MI2S_RX Audio Mixer MultiMedia1:on,off' \
	'stream0.vol_ctrl0 MultiMedia1 Playback Volu:12740' \
	'SPK AMP Enable Switch:on' \
	'RCV AMP Enable Switch:on' \
	'SPK Digital PCM Volume:409' \
	'RCV Digital PCM Volume:375' \
	'SPK Analog PCM Volume:3' \
	'RCV Analog PCM Volume:3' \
	'SPK DSP1 Firmware:Protection' \
	'RCV DSP1 Firmware:Protection' \
	'SPK DSP_RX1 Source:ASP_RX1' \
	'SPK DSP_RX2 Source:ASP_RX2' \
	'SPK DSP_RX3 Source:VMON' \
	'SPK DSP_RX4 Source:IMON' \
	'SPK DSP_RX5 Source:VDD_BATTMON' \
	'SPK DSP_RX6 Source:VDD_BSTMON' \
	'SPK DSP_RX7 Source:CLASSH_TGT' \
	'SPK DSP_RX8 Source:VDD_BATTMON' \
	'RCV DSP_RX1 Source:ASP_RX1' \
	'RCV DSP_RX2 Source:ASP_RX2' \
	'RCV DSP_RX3 Source:VMON' \
	'RCV DSP_RX4 Source:IMON' \
	'RCV DSP_RX5 Source:VDD_BATTMON' \
	'RCV DSP_RX6 Source:VDD_BSTMON' \
	'RCV DSP_RX7 Source:CLASSH_TGT' \
	'RCV DSP_RX8 Source:VDD_BATTMON' \
	'SPK ASP_TX1 Source:DSP_TX2' \
	'MultiMedia3 Mixer TX_CODEC_DMA_TX_3:on,off' \
	'VA_AIF1_CAP Mixer DEC0:on' \
	'VA DMIC MUX0:2' \
	'VA DEC0 MUX:0'
do
	name=${c%%:*}
	val=${c#*:}
	amixer -c 0 cset "name=$name" "$val" >/dev/null \
		|| echo "meizu-audio-route: FAILED cset '$name' '$val'"
done

# --- CSPL speaker protection calibration (S2: stock DSP Set path) ----
# cd CAL_* XM words (debugfs .../DSP1/controls): CAL_R=7, CAL_AMBIENT=8,
# CAL_STATUS=9, CAL_CHECKSUM=10, CAL_R_SELECTED=11, CSPL_STATE=2.
DSP1=/sys/kernel/debug/asoc/MEIZU20

dsp_cset() {	# $1 amp, $2 ctl suffix, $3 byte value
	amixer -c 0 cset "name=$1 DSP1 Protection cd $2" "$3" >/dev/null 2>&1
}

dsp_has() {	# $1 amp, $2 ctl suffix -> control exists
	amixer -c 0 cget "name=$1 DSP1 Protection cd $2" >/dev/null 2>&1
}

dsp_is() {	# $1 amp, $2 ctl suffix, $3 expected byte string
	amixer -c 0 cget "name=$1 DSP1 Protection cd $2" 2>/dev/null \
		| grep -q "values=$3"
}

# If pulseaudio already claimed the sinks (manual re-run while playing),
# park them for the duration; PA un-suspends on the next stream itself.
if su -s /bin/sh user -c "XDG_RUNTIME_DIR=/run/user/10000 pactl list sinks" 2>/dev/null \
	| grep -q "State: RUNNING"; then
	echo "meizu-audio-route: sinks busy (PA) - suspending for calibration"
	su -s /bin/sh user -c "XDG_RUNTIME_DIR=/run/user/10000 pactl suspend meizu-spk 1" >/dev/null 2>&1
	su -s /bin/sh user -c "XDG_RUNTIME_DIR=/run/user/10000 pactl suspend alsa_output.platform-sound.HiFi__Speaker__sink 1" >/dev/null 2>&1
fi

# Stock "DSP Set" write: cache only, any time.  Kernel applies at boot.
dsp_set_cal() {	# $1 amp, $2 CAL_R decimal, $3 CAL_CHECKSUM decimal
	amixer -c 0 cset "name=$1 DSP Set CAL_AMBIENT" 30 >/dev/null 2>&1 || return 1
	amixer -c 0 cset "name=$1 DSP Set CAL_R" "$2" >/dev/null 2>&1 || return 1
	amixer -c 0 cset "name=$1 DSP Set CAL_STATUS" 1 >/dev/null 2>&1 || return 1
	amixer -c 0 cset "name=$1 DSP Set CAL_CHECKSUM" "$3" >/dev/null 2>&1 || return 1
	echo "meizu-audio-route: $1 DSP Set CAL_R=$2 CHECKSUM=$3 (cache; kernel applies at boot)"
	return 0
}

cal_amp() {	# $1 amp, $2 CAL_R bytes, $3 CAL_CHECKSUM bytes,
		# $4 CAL_R decimal, $5 CAL_CHECKSUM decimal
	amp=$1

	if [ "$LEGACY" = "1" ]; then
		# r100 dance: preload -> stop -> raw cd CAL_* -> preload -> verify
		amixer -c 0 cset "name=$amp DSP1 Preload Switch" 1 >/dev/null 2>&1
		j=0
		while [ $j -lt 20 ]; do
			dsp_has "$amp" CAL_R && break
			j=$((j + 1))
			sleep 1
		done
		dsp_has "$amp" CAL_R || return 1
		amixer -c 0 cset "name=$amp DSP1 Preload Switch" 0 >/dev/null 2>&1
		dsp_cset "$amp" CAL_AMBIENT "0x00,0x00,0x00,0x1e" || return 1
		dsp_cset "$amp" CAL_R "$2" || return 1
		dsp_cset "$amp" CAL_STATUS "0x00,0x00,0x00,0x01" || return 1
		dsp_cset "$amp" CAL_CHECKSUM "$3" || return 1
		amixer -c 0 cset "name=$amp DSP1 Preload Switch" 1 >/dev/null 2>&1
	else
		# S1 kernel path: cache write (kernel applies at every boot),
		# then force the boot.  The CSPL init/select only completes
		# with the amp POWERED (it measures VMON/IMON during init) -
		# an unpowered boot leaves the protection inert (SEL=0,
		# telemetry disabled, observed 12-05).  So after the boot we
		# power the graph with a short silent pulse via PA (stock
		# shape: calibration + path enable happen together).
		dsp_set_cal "$amp" "$4" "$5" || return 1
		amixer -c 0 cset "name=$amp DSP1 Preload Switch" 1 >/dev/null 2>&1
	fi

	# verify inside the just-booted (awake) window: poll, not single-shot
	# (CSPL_STATE ctl appears at firmware load, values settle at core start).
	verify_amp() {
		dsp_is "$amp" CSPL_STATE "0x00,0x00,0x00,0x00" &&
			dsp_is "$amp" CAL_R_SELECTED "$2"
	}

	powered_pulse() {	# 0.6s silence: powers the DAPM graph so the
				# CSPL init (Re/ambient measurement) completes
		python3 -c "
import array
sr=48000; a=array.array(\"h\")
for i in range(sr*3 // 5):
    a.append(0); a.append(0)
open(\"/tmp/nura-silence.raw\",\"wb\").write(a.tobytes())
" 2>/dev/null || return 0
		su -s /bin/sh user -c "XDG_RUNTIME_DIR=/run/user/10000 pacat --playback --format=s16le --rate=48000 --channels=2 --device=meizu-spk /tmp/nura-silence.raw" >/dev/null 2>&1
		rm -f /tmp/nura-silence.raw
	}

	j=0
	while [ $j -lt 20 ]; do
		verify_amp && return 0
		[ $j -eq 2 ] && powered_pulse
		j=$((j + 1))
		sleep 1
	done

	# already-booted / unpowered-init amp: park, settle, boot again, and
	# this time complete the init under power. One retry (card §0.7).
	echo "meizu-audio-route: $amp verify failed - retry with forced reboot"
	amixer -c 0 cset "name=$amp DSP1 Preload Switch" 0 >/dev/null 2>&1
	sleep 3
	amixer -c 0 cset "name=$amp DSP1 Preload Switch" 1 >/dev/null 2>&1
	powered_pulse
	j=0
	while [ $j -lt 20 ]; do
		verify_amp && return 0
		j=$((j + 1))
		sleep 1
	done

	return 1
}

if cal_amp "SPK" "0x00,0x00,0x25,0x7f" "0x00,0x00,0x25,0x80" 9599 9600 &&
   cal_amp "RCV" "0x00,0x00,0x21,0xb2" "0x00,0x00,0x21,0xb3" 8626 8627; then
	amixer -c 0 cset "name=SPK DACPCM Source" DSP_TX1 >/dev/null 2>&1
	amixer -c 0 cset "name=RCV DACPCM Source" DSP_TX1 >/dev/null 2>&1
	echo "meizu-audio-route: CSPL protection RUNNING (CAL_R SPK 9599 / RCV 8626), DACPCM=DSP_TX1"
	echo "meizu-audio-route: telemetry SPK STATE=$(amixer -c 0 cget 'name=SPK DSP1 Protection cd CSPL_STATE' 2>/dev/null | grep -o 'values=.*') SELECTED=$(amixer -c 0 cget 'name=SPK DSP1 Protection cd CAL_R_SELECTED' 2>/dev/null | grep -o 'values=.*')"
	echo "meizu-audio-route: fast-switch: $(dmesg 2>/dev/null | grep 'fast-switch' | tail -2 | tr '\n' ' ')"
else
	touch "$FAILFLAG"
	echo "meizu-audio-route: DSP PATH FAILED (calibration/verification) - flag $FAILFLAG"
	echo "meizu-audio-route: NO fallback pin (12-04 verdict); direct drive = manual diagnostic only"
fi

# r33 drift re-pin + S2 DACPCM sentinel: pulseaudio applies UCM once it
# claims the card and again on every profile enable; re-assert the
# amp-side operating point AND the DSP path when they drift.
# DACPCM enum: 0=Zero 1=ASP_RX1 2=ASP_RX2 3=DSP_TX1 4=DSP_TX2.
i=0
while [ $i -lt 20 ]; do
	sleep 30
	for pair in "RCV:375" "SPK:409"; do
		amp=${pair%%:*}
		target=${pair#*:}
		cur=$(amixer -c 0 cget "name=$amp Digital PCM Volume" 2>/dev/null \
			| grep -o "values=[0-9]*" | tail -1 | cut -d= -f2)
		if [ "$cur" != "$target" ]; then
			amixer -c 0 cset "name=$amp Digital PCM Volume" "$target" >/dev/null \
				|| echo "meizu-audio-route: FAILED re-pin $amp Digital"
			if [ "$amp" = "RCV" ]; then
				amixer -c 0 cset "name=RCV Analog PCM Volume" 3 >/dev/null \
					|| echo "meizu-audio-route: FAILED re-pin RCV Analog"
			fi
			echo "meizu-audio-route: re-pinned $amp (was $cur, target $target)"
		fi
	done
	# DACPCM sentinel: UCM does not touch it (r100), but any stray
	# writer pulling it back to direct drive is caught here.
	for pair in "SPK:3" "RCV:3"; do
		amp=${pair%%:*}
		cur=$(amixer -c 0 cget "name=$amp DACPCM Source" 2>/dev/null \
			| grep -o "values=[0-9]*" | tail -1 | cut -d= -f2)
		if [ "$cur" != "3" ]; then
			amixer -c 0 cset "name=$amp DACPCM Source" DSP_TX1 >/dev/null \
				|| echo "meizu-audio-route: FAILED DACPCM re-pin $amp"
			echo "meizu-audio-route: DACPCM SENTINEL $amp was $cur - re-pinned DSP_TX1"
		fi
	done
	# CAL_R_SELECTED sentinel (12-05 night: SEL decays back to the boot#1
	# defaults after CSPL reinits - UPDATE_PARAM/stream events - even when
	# route verified 9599 earlier in the same boot; wrong Re = over-eager
	# limiting = quiet + bad sound).  Self-heal: re-run the calibration
	# boot (retry path proved able to deliver SEL=9599) and re-verify.
	for spec in "SPK:0x00,0x00,0x25,0x7f:0x00,0x00,0x25,0x80:9599:9600" \
			"RCV:0x00,0x00,0x21,0xb2:0x00,0x00,0x21,0xb3:8626:8627"; do
		amp=$(echo "$spec" | cut -d: -f1)
		rbytes=$(echo "$spec" | cut -d: -f2-5)
		cbytes=$(echo "$spec" | cut -d: -f6-9)
		rdec=$(echo "$spec" | cut -d: -f10)
		cdec=$(echo "$spec" | cut -d: -f11)
		sel=$(amixer -c 0 cget "name=$amp DSP1 Protection cd CAL_R_SELECTED" 2>/dev/null \
			| grep "^  : values")
		if [ -n "$sel" ] && ! echo "$sel" | grep -q "values=$rbytes"; then
			echo "meizu-audio-route: CAL SENTINEL $amp SEL decayed - re-running calibration"
			cal_amp "$amp" "$rbytes" "$cbytes" "$rdec" "$cdec"
		fi
	done
	i=$((i + 1))
done
