#!/usr/bin/env bash
# Dolby 5.1 for Fedora: removes every earlier version of this setup, then rebuilds it.
#
#   bash dolby51-fedora.sh            clean up, then set up
#   bash dolby51-fedora.sh --remove   clean up only, back to normal HDMI sound
#
# Another HDMI port or graphics card:  DEV=1 CARD=NVidia bash dolby51-fedora.sh
set -u
export LC_ALL=C

CARD=${CARD:-NVidia}     # names are listed in /proc/asound/cards
DEV=${DEV:-0}            # HDMI port number on that card: 0, 1, 2...

SINK=dolby51
PW="$HOME/.config/pipewire"
UNITS="$HOME/.config/systemd/user"
BIN="$HOME/.local/bin"
DATA="$HOME/.local/share"
VOLFILE="$HOME/.local/state/dolby51-volume"
FILES=(
    "$HOME/.asoundrc"
    "$PW/pipewire.conf.d/ac3-sink.conf"
    "$PW/client.conf.d/20-upmix.conf"
    "$PW/pipewire-pulse.conf.d/20-upmix.conf"
    "$UNITS/dolby51-volume.service"
    "$BIN/dolby51-volume"
    "$BIN/dolby-atmos"
    "$BIN/dolby51"
    "$DATA/applications/dolby51.desktop"
    "$DATA/icons/hicolor/scalable/apps/dolby51.svg"
)

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

MODE=setup
case "${1:-}" in
    "") ;;
    --remove) MODE=remove ;;
    *) die "Unknown option: $1 (the only option is --remove)" ;;
esac

[ "$(id -u)" -ne 0 ] || die "Run this as your normal user, without sudo."
command -v dnf >/dev/null || die "This script is for Fedora (dnf was not found)."
[[ "$DEV" =~ ^[0-9]+$ ]] || die "DEV must be a number such as 0 or 1."

restart_sound() {
    systemctl --user reset-failed pipewire pipewire-pulse wireplumber 2>/dev/null
    systemctl --user restart pipewire pipewire-pulse wireplumber || return 1
    sleep 3
    local _
    for _ in $(seq 15); do
        pactl info >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}
sink_exists() { pactl list sinks short 2>/dev/null | awk '{print $2}' | grep -qx "$SINK"; }
sink_volume() { pactl get-sink-volume "$SINK" 2>/dev/null | grep -o '[0-9]*%' | head -n1; }

# ------------------------------------------------------------ 1. packages
if [ "$MODE" = setup ]; then
    [ -d "/proc/asound/$CARD" ] || die "Sound card '$CARD' was not found. Your cards:
$(cat /proc/asound/cards 2>/dev/null)"
    need=()
    for p in alsa-plugins-a52 alsa-utils pulseaudio-utils mpv; do
        rpm -q "$p" >/dev/null 2>&1 || need+=("$p")
    done
    if [ "${#need[@]}" -gt 0 ]; then
        say "Installing: ${need[*]}"
        sudo dnf install -y "${need[@]}" || die "The packages were not installed. Nothing was changed."
    fi
fi

# PipeWire's name for the HDMI card, e.g. alsa_card.pci-0000_01_00.1
PWCARD=""
if num=$(readlink "/proc/asound/$CARD"); then
    pci=$(basename "$(readlink -f "/sys/class/sound/$num/device")")
    PWCARD="alsa_card.pci-${pci//:/_}"
fi

# ------------------------------------------------------------ 2. clean up
say "Removing the earlier setup"
VOL=$(sink_volume)                       # keep the volume you have now
[ -n "$VOL" ] || VOL=$(cat "$VOLFILE" 2>/dev/null)
[[ "$VOL" =~ ^[0-9]+%$ ]] || VOL=30%

BACKUP="$HOME/dolby51-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP" || die "Could not create a backup folder. Nothing was changed."
for f in "${FILES[@]}"; do
    [ -f "$f" ] || continue
    mkdir -p "$BACKUP/$(dirname "${f#"$HOME"/}")"
    cp -p "$f" "$BACKUP/${f#"$HOME"/}" || die "Could not back up $f. Nothing was changed."
done

systemctl --user disable --now dolby51-volume.service 2>/dev/null
rm -f "${FILES[@]}" "$VOLFILE" "$HOME/.local/state/dolby51/profile"
systemctl --user daemon-reload
restart_sound || die "Sound did not restart. Reboot, then run this again. Backup: $BACKUP"
echo "Copies of the old files: $BACKUP"

if [ "$MODE" = remove ]; then
    [ -z "$PWCARD" ] || pactl set-card-profile "$PWCARD" output:hdmi-surround \
        || echo "Turn HDMI back on in Settings or pavucontrol (Configuration)."
    say "Removed. Normal HDMI sound is back."
    exit 0
fi

undo() {
    say "Putting the previous setup back"
    systemctl --user disable --now dolby51-volume.service 2>/dev/null
    rm -f "${FILES[@]}"
    cp -a "$BACKUP/." "$HOME/"
    echo "$VOL" > "$VOLFILE"
    systemctl --user daemon-reload
    restart_sound
    if [ -f "$UNITS/dolby51-volume.service" ]; then
        systemctl --user enable --now dolby51-volume.service 2>/dev/null
    fi
    if sink_exists; then
        pactl set-default-sink "$SINK"
    elif [ -n "$PWCARD" ]; then
        pactl set-card-profile "$PWCARD" output:hdmi-surround 2>/dev/null
    fi
}

# ------------------------------------------------------------ 3. Dolby output
say "Setting up Dolby Digital 5.1 on $CARD, HDMI port $DEV"
mkdir -p "$PW/pipewire.conf.d" "$UNITS" "$BIN" "$HOME/.local/state"

cat > "$HOME/.asoundrc" <<EOF
pcm.a52_raw {
    type a52
    rate 48000
    bitrate 640
    channels 6
    format S16_LE
    slavepcm "hdmi:CARD=$CARD,DEV=$DEV,AES0=0x6,AES1=0x82,AES2=0x0,AES3=0x2"
}
pcm.a52_hdmi {
    type plug
    slave.pcm "a52_raw"
}
EOF

# Stereo is spread to all speakers by PipeWire's default method, psd.
cat > "$PW/pipewire.conf.d/ac3-sink.conf" <<'EOF'
context.objects = [
    {   factory = adapter
        flags = [ nofail ]
        args = {
            factory.name     = api.alsa.pcm.sink
            node.name        = "dolby51"
            node.description = "Dolby Digital 5.1"
            media.class      = "Audio/Sink"
            api.alsa.path    = "a52_hdmi"
            session.suspend-timeout-seconds = 0
            node.pause-on-idle = false
            node.always-process = true
            audio.format     = "S32LE"
            audio.rate       = 48000
            audio.channels   = 6
            audio.position   = [ FL FR RL RR FC LFE ]
        }
    }
]
EOF

# ------------------------------------------------------------ 4. volume memory
cat > "$BIN/dolby51-volume" <<'EOF'
#!/bin/sh
# Remembers the volume of the dolby51 output between reboots
f="$HOME/.local/state/dolby51-volume"
case "$1" in
save)
    v=$(pactl get-sink-volume dolby51 2>/dev/null | grep -o '[0-9]*%' | head -n1)
    [ -z "$v" ] || echo "$v" > "$f"
    ;;
restore)
    v=$(cat "$f" 2>/dev/null); v=${v:-30%}
    for _ in $(seq 40); do
        if pactl set-sink-volume dolby51 "$v" 2>/dev/null; then
            sleep 3    # set it again in case startup overrides it
            pactl set-sink-volume dolby51 "$v"
            exit 0
        fi
        sleep 0.5
    done
    exit 1
    ;;
esac
EOF

cat > "$UNITS/dolby51-volume.service" <<'EOF'
[Unit]
Description=Remember Dolby 5.1 volume
After=pipewire.service pipewire-pulse.service wireplumber.service
PartOf=pipewire.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=%h/.local/bin/dolby51-volume restore
ExecStop=%h/.local/bin/dolby51-volume save

[Install]
WantedBy=pipewire.service
EOF

# ------------------------------------------------------------ 5. Atmos movie files
cat > "$BIN/dolby-atmos" <<EOF
#!/bin/bash
# Plays a movie file with its original Dolby track, so the soundbar decodes Atmos.
# Other apps are silent meanwhile: the movie needs the HDMI port to itself.
[ \$# -gt 0 ] || { echo "Usage: dolby-atmos movie.mkv"; exit 1; }
start() {
    systemctl --user start pipewire.socket pipewire-pulse.socket
    systemctl --user start pipewire pipewire-pulse wireplumber
}
trap start EXIT
trap 'exit 130' INT TERM HUP
systemctl --user stop pipewire.socket pipewire-pulse.socket pipewire-pulse wireplumber pipewire
sleep 1
mpv --audio-device="alsa/hdmi:CARD=$CARD,DEV=$DEV" --audio-spdif=ac3,eac3,truehd,dts-hd "\$@"
EOF
chmod +x "$BIN/dolby51-volume" "$BIN/dolby-atmos"

# ------------------------------------------------------------ 6. load and test
echo "$VOL" > "$VOLFILE"
systemctl --user daemon-reload
pactl set-card-profile "$PWCARD" off 2>/dev/null    # free the HDMI port
sleep 1
restart_sound || { undo; die "Sound did not restart."; }
for _ in $(seq 10); do sink_exists && break; sleep 1; done
if ! sink_exists; then
    journalctl --user --since "-1min" --no-pager -u pipewire 2>/dev/null | tail -n 15
    undo
    die "PipeWire did not create the Dolby output. Is the soundbar on? The log is shown above."
fi
pactl set-sink-volume "$SINK" "$VOL"
pactl set-default-sink "$SINK" || { undo; die "Could not select the Dolby output."; }
systemctl --user enable --now dolby51-volume.service \
    || echo "WARNING: the volume helper did not start, so volume may reset after a reboot."

say "Speaker test at $VOL volume"
speaker-test -c 6 -t pink -l 1 >/dev/null || echo "WARNING: the test sound could not play."
a=""
read -r -p "Did you hear all six speakers? [y/N] " a || true
if ! [[ "$a" =~ ^[Yy] ]]; then
    undo
    die "Dolby did not reach every speaker. Check that the soundbar is on.
If you moved the HDMI cable to another port, try: DEV=1 bash $0"
fi

say "Done"
echo "Output:  $(pactl get-default-sink)"
echo "Volume:  $VOL, remembered after every reboot"
echo "Movies:  $BIN/dolby-atmos movie.mkv"
echo "Restart your browser so it picks up the new output."
