#!/bin/sh
# Meizu 20 (m2381) default AudioReach mixer setup.
# Stereo capture: VA DMIC0 (left, DEC0) + VA DMIC2 (right, DEC1) -- two
# independent microphone inputs.  DMIC1 is a mirror of DMIC0; DMIC4-7 are unused.
# DMIC2 is ~14 dB more sensitive than DMIC0, so DEC1 is attenuated relative to
# DEC0 to balance the channels and keep both well below full scale.
# Override with DEC0_VOL / DEC1_VOL (range 0..124, larger = louder) if needed.
set -e

DEC0_VOL=${DEC0_VOL:-80}
DEC1_VOL=${DEC1_VOL:-68}

MIX=/usr/local/bin/tinymix
if [ ! -x "$MIX" ]; then
    MIX=/root/bin/tinymix
fi

# Wait for the sound card / GPR mixer controls to come up.
i=0
while ! "$MIX" -D 0 controls >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -ge 60 ] && exit 1
    sleep 0.5
done

# Playback: Secondary MI2S RX -> CS35L45 RCV/SPK
"$MIX" -D 0 set "SPK DSP1 Preload Switch" 1 >/dev/null
"$MIX" -D 0 set "RCV DSP1 Preload Switch" 1 >/dev/null
"$MIX" -D 0 set "SEC_MI2S_RX Audio Mixer MultiMedia1" 1 1 >/dev/null
"$MIX" -D 0 set "SPK AMP Enable Switch" 1 >/dev/null
"$MIX" -D 0 set "RCV AMP Enable Switch" 1 >/dev/null

# Capture: two independent VA DMIC channels -> VA_AIF1 -> TX_CODEC_DMA_TX_3
"$MIX" -D 0 set "VA DMIC MUX0" DMIC0 >/dev/null
"$MIX" -D 0 set "VA DMIC MUX1" DMIC2 >/dev/null
"$MIX" -D 0 set "VA DEC0 MUX" VA_DMIC >/dev/null
"$MIX" -D 0 set "VA DEC1 MUX" VA_DMIC >/dev/null
"$MIX" -D 0 set "VA_AIF1_CAP Mixer DEC0" 1 >/dev/null
"$MIX" -D 0 set "VA_AIF1_CAP Mixer DEC1" 1 >/dev/null
"$MIX" -D 0 set "VA_AIF1_CAP Mixer DEC2" 0 >/dev/null
"$MIX" -D 0 set "VA_AIF1_CAP Mixer DEC3" 0 >/dev/null
"$MIX" -D 0 set "VA_DEC0 Volume" "$DEC0_VOL" >/dev/null
"$MIX" -D 0 set "VA_DEC1 Volume" "$DEC1_VOL" >/dev/null
"$MIX" -D 0 set "MultiMedia3 Mixer VA_CODEC_DMA_TX_0" 0 0 >/dev/null
"$MIX" -D 0 set "MultiMedia3 Mixer TX_CODEC_DMA_TX_3" 1 1 >/dev/null
"$MIX" -D 0 set "MultiMedia4 Mixer VA_CODEC_DMA_TX_0" 0 0 >/dev/null
"$MIX" -D 0 set "MultiMedia4 Mixer TX_CODEC_DMA_TX_3" 1 1 >/dev/null

echo "Audio defaults applied: stereo capture DMIC0+DMIC2, DEC0=$DEC0_VOL DEC1=$DEC1_VOL"
