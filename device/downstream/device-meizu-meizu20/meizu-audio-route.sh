#!/bin/sh
# Meizu 20 (m2381) daily-use playback routing - audio daily round S1/S3 (2026-10-04).
# Two jobs, both required for a desktop that makes sound after every boot:
#
# 1. BIND RETRY. The snd-sc8280xp machine driver does not autoprobe (of
#    modalias T(null)) and a single early bind write fails with -EAGAIN
#    while the ADSP/q6 components are still down (~90s boot). Poll-retry
#    the bind until card0 exists. The separate meizu-sndcard-bind unit
#    stays as a harmless early belt-and-braces attempt.
#
# 2. PIN THE OPERATING POINT - 2026-12-01: STOCK PARITY, DSP PATH.
#    Both CS35L45 amps run their CSPL speaker-protection DSP
#    (DACPCM=DSP_TX1), exactly like stock Flyme.  The r41/r42 direct
#    drive pin (DACPCM=ASP_RX1/2) deliberately bypassed the DSP because
#    the pre-mainline driver re-downloaded the wmfw+bin on every stream
#    start; the mainline driver's preload + hibernate fixed that (one
#    load per boot).  The direct path leaves the loudspeaker unprotected:
#    at high volume it clips ("人声发毛/颗粒", THD+N -7.5 dB @50%).
#
#    CALIBRATION IS THE CSPL START GATE.  The protection core only
#    starts when DSP memory holds CAL_R (7728..10454), CAL_STATUS=1 and
#    CAL_CHECKSUM=CAL_R+1 at core start.  Calibration must be written
#    while the DSP is stopped: cs_dsp caches dirty controls and syncs
#    them in cs_dsp_run() before starting the core; writing while
#    running is ignored until the next core start.  This script does:
#      preload on (load fw; creates the cd CAL_* controls)
#      preload off (stop)
#      write CAL_AMBIENT / CAL_R / CAL_STATUS / CAL_CHECKSUM
#      preload on (reload + run + sync) -> CSPL_STATE=0
#    which also makes the firmware report CAL_SET_STATUS=2 ("Set"),
#    matching stock.  (Injecting the values into the .bin instead gives
#    CAL_SET_STATUS=1 "Default" - same CAL_R_SELECTED, but not stock.)
#
#    Values = THIS UNIT's factory calibration from the Flyme forensics
#    dump (mix-controlC0.txt, same m2381): SPK 9599 / ambient 30,
#    RCV 8626 / ambient 30; checksum = CAL_R + 1.  Re-measure if the
#    amps or speakers are ever replaced.
#
#    FAIL-SAFE: DACPCM is switched to DSP_TX1 only after the post-cal
#    verification passes (CSPL_STATE==0 and CAL_R_SELECTED==CAL_R).
#    Otherwise both amps stay on the direct path and the log says why.
#    The UCM file deliberately does NOT pin DACPCM (a PA device enable
#    must never force an uncalibrated DSP path).
#
#    Operating point (r44/r46 loudness round, user-tested): stream
#    volume 12740 (slider 60% = flyme 100% cap), SPK Digital 409 /
#    Analog 3, RCV Digital 375 / Analog 3.  With the DSP path the final
#    acoustic level is set by the per-amp tuning (right.bin/left.bin);
#    these values remain the amp-side operating point.
#    - the stream volume must be nonzero or the FE stays mute; the
#      44-char truncated name below IS the real control name (the full
#      "...Playback Volume" name does not exist - set it and you
#      silently keep the zero default).
# Idempotent; pure userspace; opens no PCM device (pulseaudio may own
# hw:0,0) - amixer only touches controls.

CARD=MEIZU20
BIND=/sys/bus/platform/drivers/snd-sc8280xp/bind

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

# r30: no output suppression - every cset result is logged so a boot
# log doubles as mixer-state evidence (the vanishing-controls bug made
# silent cset failures indistinguishable from successes).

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

# --- CSPL speaker protection: runtime calibration (2026-12-01) -------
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

cal_amp() {	# $1 amp, $2 CAL_R bytes, $3 CAL_CHECKSUM bytes
	amp=$1
	calr=$2
	csum=$3

	# 1. first preload: loads the wmfw + bin and creates the cd CAL_*
	#    controls (they do not exist before the firmware is loaded).
	amixer -c 0 cset "name=$amp DSP1 Preload Switch" 1 >/dev/null 2>&1
	j=0
	while [ $j -lt 20 ]; do
		dsp_has "$amp" CAL_R && break
		j=$((j + 1))
		sleep 1
	done
	dsp_has "$amp" CAL_R || return 1

	# 2. stop, write calibration into the driver cache, restart.
	#    cs_dsp_run() syncs the dirty controls before starting the core.
	amixer -c 0 cset "name=$amp DSP1 Preload Switch" 0 >/dev/null 2>&1
	dsp_cset "$amp" CAL_AMBIENT "0x00,0x00,0x00,0x1e" || return 1
	dsp_cset "$amp" CAL_R "$calr" || return 1
	dsp_cset "$amp" CAL_STATUS "0x00,0x00,0x00,0x01" || return 1
	dsp_cset "$amp" CAL_CHECKSUM "$csum" || return 1
	amixer -c 0 cset "name=$amp DSP1 Preload Switch" 1 >/dev/null 2>&1

	# 3. verify: protection core RUNNING and it selected our CAL_R.
	dsp_is "$amp" CSPL_STATE "0x00,0x00,0x00,0x00" &&
		dsp_is "$amp" CAL_R_SELECTED "$calr"
}

if cal_amp "SPK" "0x00,0x00,0x25,0x7f" "0x00,0x00,0x25,0x80" &&
   cal_amp "RCV" "0x00,0x00,0x21,0xb2" "0x00,0x00,0x21,0xb3"; then
	amixer -c 0 cset "name=SPK DACPCM Source" DSP_TX1 >/dev/null 2>&1
	amixer -c 0 cset "name=RCV DACPCM Source" DSP_TX1 >/dev/null 2>&1
	echo "meizu-audio-route: $CARD bound, CSPL protection RUNNING (CAL_R SPK 9599 / RCV 8626), DACPCM=DSP_TX1"
else
	amixer -c 0 cset "name=SPK DACPCM Source" ASP_RX2 >/dev/null 2>&1
	amixer -c 0 cset "name=RCV DACPCM Source" ASP_RX1 >/dev/null 2>&1
	echo "meizu-audio-route: $CARD bound, CSPL calibration FAILED -> fallback to DIRECT DRIVE"
fi

# r33 drift re-pin, r41 targets: pulseaudio applies UCM (which pins its
# own numbers) once it claims the card and again on every profile
# enable. Re-assert the amp-side operating point when it drifted.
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
	i=$((i + 1))
done
