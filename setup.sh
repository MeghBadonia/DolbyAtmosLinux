#!/usr/bin/env bash
# HDMI surround sound for Linux desktops that use PipeWire and systemd.
# Choose the HDMI output, then one of three sound modes:
#   dolby51  Dolby Digital 5.1, encoded live. For soundbars, ARC and HDMI adapters.
#   pcm51    5.1 uncompressed. For receivers and eARC. No delay.
#   pcm71    7.1 uncompressed. For receivers and eARC. Dolby Digital has no 7.1.
#
#   bash surround-setup.sh                      asks what you want
#   bash surround-setup.sh --list               show the HDMI outputs
#   bash surround-setup.sh --remove             undo, back to normal HDMI sound
#   bash surround-setup.sh --mode pcm71 --card NVidia --dev 0     no menus
set -u
export LC_ALL=C

SINK=dolby51
PW="${XDG_CONFIG_HOME:-$HOME/.config}/pipewire"
UNITS="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
DATA="$HOME/.local/share"
BIN="$HOME/.local/bin"
STATE="$HOME/.local/state"
VOLFILE="$STATE/dolby51-volume"
OLDPROFILE_FILE="$STATE/dolby51-profile"
RC="$HOME/.asoundrc"
# Everything this script, its earlier versions and the old app ever created.
FILES=(
    "$PW/pipewire.conf.d/ac3-sink.conf"
    "$PW/client.conf.d/20-upmix.conf"
    "$PW/pipewire-pulse.conf.d/20-upmix.conf"
    "$UNITS/dolby51-volume.service"
    "$BIN/dolby51-volume"
    "$BIN/dolby-atmos"
    "$BIN/dolby51"
    "$DATA/applications/dolby51.desktop"
    "$DATA/icons/hicolor/scalable/apps/dolby51.svg"
    "$VOLFILE"
    "$OLDPROFILE_FILE"
)

say()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'NOTE: %s\n' "$*" >&2; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
ask()  { local a=""; read -r -p "$1 [y/N] " a || true; [[ "$a" =~ ^[Yy] ]]; }
usage() { sed -n '2,12s/^# \{0,1\}//p' "$0"; }

ACTION=setup MODE="" CARD="" DEV=""
while [ $# -gt 0 ]; do
    case "$1" in
        --remove) ACTION=remove ;;
        --list)   ACTION=list ;;
        --mode|--card|--dev)
            [ $# -ge 2 ] || die "$1 needs a value."
            case "$1" in --mode) MODE=$2 ;; --card) CARD=$2 ;; --dev) DEV=$2 ;; esac
            shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Unknown option: $1" ;;
    esac
    shift
done
case "$MODE" in ""|dolby51|pcm51|pcm71) ;; *) die "--mode must be dolby51, pcm51 or pcm71." ;; esac
if [ -n "$CARD$DEV" ]; then
    [ -n "$CARD" ] && [[ "$DEV" =~ ^[0-9]+$ ]] || die "Use --card and --dev together, e.g. --card NVidia --dev 0"
    [ -r "/proc/asound/$CARD/id" ] || die "No sound card named '$CARD'. Use --list to see them."
fi
[ "$(id -u)" -ne 0 ] || die "Run this as your normal user, without sudo."

# ------------------------------------------------------------ packages
if   [ -e /run/ostree-booted ];        then PM=ostree
elif command -v dnf >/dev/null;        then PM=dnf
elif command -v apt-get >/dev/null;    then PM=apt
elif command -v pacman >/dev/null;     then PM=pacman
elif command -v zypper >/dev/null;     then PM=zypper
else PM=none; fi

pkg_names() { # tools | encoder | player
    case "$PM:$1" in
        pacman:tools)        echo "alsa-utils libpulse" ;;
        *:tools)             echo "alsa-utils pulseaudio-utils" ;;
        apt:encoder)         echo "libasound2-plugins" ;;
        pacman:encoder)      echo "alsa-plugins ffmpeg" ;;
        *:encoder)           echo "alsa-plugins-a52" ;;
        *:player)            echo "mpv" ;;
    esac
}
install_pkgs() {
    local p; read -r -a p <<< "$1"
    say "Installing: $1"
    case "$PM" in
        dnf)    sudo dnf install -y "${p[@]}" ;;
        apt)    sudo apt-get update; sudo apt-get install -y "${p[@]}" ;;
        pacman) sudo pacman -S --needed "${p[@]}" ;;
        zypper) sudo zypper install -y "${p[@]}" ;;
        ostree) die "This system installs packages at restart. Run this, restart, then run the script again:
  sudo rpm-ostree install --idempotent $(pkg_names tools) $(pkg_names encoder) $(pkg_names player)" ;;
        *)      warn "Unknown package manager. Please install these yourself: $1"; return 1 ;;
    esac
}
have_tools() {
    local c
    for c in pactl amixer aplay speaker-test; do command -v "$c" >/dev/null || return 1; done
}
have_encoder() {
    find /usr/lib /usr/lib64 /usr/local/lib -name libasound_module_pcm_a52.so 2>/dev/null | grep -q .
}

have_tools || install_pkgs "$(pkg_names tools)"
have_tools || die "The sound tools (pactl, amixer, aplay, speaker-test) are missing."

# ------------------------------------------------------------ finding HDMI outputs
OUTS=()    # "card|dev|name|ac3|pcm channels"
scan_outputs() {
    local idf n id idx pcm vals b mnl sads name ac3 chans i s o hex ch dev pid
    for idf in /proc/asound/card*/id; do
        [ -r "$idf" ] || continue
        n=${idf#/proc/asound/card}; n=${n%/id}; id=$(cat "$idf"); idx=0
        while read -r pcm; do
            [ -n "$pcm" ] || continue
            # The driver numbers its ports "HDMI 0", "HDMI 1"... as ALSA's hdmi: names do.
            dev=$idx; idx=$((idx+1))
            pid=$(sed -n 's/^id: *HDMI \([0-9][0-9]*\)$/\1/p' "/proc/asound/card$n/pcm${pcm}p/info" 2>/dev/null)
            [ -z "$pid" ] || dev=$pid
            # Connected screens and receivers describe their sound abilities (ELD data).
            vals=$(amixer -c "$n" cget "iface=PCM,name='ELD',device=$pcm" 2>/dev/null | sed -n 's/^ *: values=//p')
            IFS=, read -r -a b <<< "$vals"
            [ "${#b[@]}" -ge 20 ] || continue
            mnl=$(( b[4] & 31 )); sads=$(( b[5] >> 4 )); name=""; ac3=no; chans=2
            for ((i=20; i<20+mnl && i<${#b[@]}; i++)); do
                if (( b[i] >= 32 && b[i] < 127 && b[i] != 124 )); then
                    printf -v hex '%x' "$(( b[i] ))"; printf -v ch '%b' "\\x$hex"; name+=$ch
                fi
            done
            for ((s=0; s<sads; s++)); do
                o=$((20 + mnl + 3*s)); [ "$o" -lt "${#b[@]}" ] || break
                case $(( (b[o] >> 3) & 15 )) in
                    1) i=$(( (b[o] & 7) + 1 )); [ "$i" -le "$chans" ] || chans=$i ;;
                    2) ac3=yes ;;
                esac
            done
            OUTS+=("$id|$dev|${name:-Unnamed screen}|$ac3|$chans")
        done < <(amixer -c "$n" controls 2>/dev/null \
                 | sed -n "s/.*iface=PCM,name='ELD'.*device=\([0-9]*\).*/\1/p" | sort -n)
    done
    [ "${#OUTS[@]}" -eq 0 ] || return 0
    # Some drivers give no details: offer every HDMI port by number instead.
    while IFS='|' read -r id dev; do
        [ -z "$id" ] || OUTS+=("$id|$dev|HDMI port (no details)|unknown|0")
    done < <(aplay -L 2>/dev/null | sed -n 's/^hdmi:CARD=\([^,]*\),DEV=\([0-9]*\)$/\1|\2/p')
}
print_outputs() {
    local i=1 o id dev name ac3 chans
    for o in "${OUTS[@]}"; do
        IFS='|' read -r id dev name ac3 chans <<< "$o"
        [ "$chans" != 0 ] || chans="unknown"
        printf '  %d) %s  (card %s, port %s)\n       Dolby Digital: %s   Uncompressed channels: %s\n' \
            "$i" "$name" "$id" "$dev" "$ac3" "$chans"
        i=$((i+1))
    done
}
choose() { # choose COUNT: sets PICK, Enter means 1
    local k=""
    while :; do
        read -r -p "Your choice [1]: " k || die "No choice was made."
        k=${k:-1}
        if [[ "$k" =~ ^[1-9][0-9]?$ ]] && [ "$k" -le "$1" ]; then PICK=$k; return; fi
        echo "Type a number from 1 to $1."
    done
}

if [ "$ACTION" = list ]; then
    scan_outputs
    [ "${#OUTS[@]}" -gt 0 ] || die "No HDMI sound output found. Turn on the screen and sound system, then replug HDMI."
    print_outputs; exit 0
fi

# ------------------------------------------------------------ PipeWire helpers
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
sinks() { pactl list sinks short 2>/dev/null | awk '{print $2}'; }
wait_sink() { # waits for a sink whose name matches, prints it
    local _ s
    for _ in $(seq 10); do
        s=$(sinks | grep -E -m1 -- "$1") && { echo "$s"; return 0; }
        sleep 1
    done
    return 1
}
card_block() { # everything PipeWire says about ALSA card number $1
    pactl list cards 2>/dev/null | awk -v n="$1" '
        function flush() { if (hit) printf "%s", buf; buf=""; hit=0 }
        /^Card #/ { flush() }
        { buf = buf $0 "\n" }
        $1 ~ /^(api\.)?alsa\.card$/ && $3 == "\"" n "\"" { hit=1 }
        END { flush() }'
}
active_profile() { sed -n 's/^[[:space:]]*Active Profile: //p' | head -n1; }
profiles() { # "name<TAB>yes|no" for each profile in a card block
    sed -n 's/^[[:space:]]*\([a-zA-Z][^ ]*\): .*available: \([a-z]*\)).*/\1\t\2/p' | grep -E '^(output|input|off|pro-audio|HiFi)' || true
}
normal_hdmi() { # switch HDMI back on for cards this setup had turned off
    local c p idf n block
    if [ -n "${1:-}" ]; then
        read -r c p <<< "$1"
        pactl set-card-profile "$c" "$p" 2>/dev/null && return 0
    fi
    for idf in /proc/asound/card*/id; do
        n=${idf#/proc/asound/card}; block=$(card_block "${n%/id}")
        [ "$(active_profile <<< "$block")" = off ] || continue
        c=$(sed -n 's/^[[:space:]]*Name: //p' <<< "$block" | head -n1)
        p=$(profiles <<< "$block" | awk '/^output:hdmi-/ {if ($2=="yes") {print $1; f=1; exit} if (!a) a=$1} END {if (!f && a) print a}')
        [ -z "$p" ] || pactl set-card-profile "$c" "$p"
    done
}
strip_rc() { # drop our encoder from .asoundrc, keep anything else in it
    [ -f "$RC" ] || return 0
    local t; t=$(mktemp) || return 1
    awk '/^pcm\.(a52|dolby51)_(raw|hdmi)[ \t]*\{/ {skip=1}
         !skip && !/^# (>>>|<<<) dolby51-setup/ {print}
         skip && /^\}/ {skip=0}' "$RC" > "$t" && cat "$t" > "$RC"
    rm -f "$t"
    grep -q '[^[:space:]]' "$RC" || rm -f "$RC"
}

systemctl --user show-environment >/dev/null 2>&1 || die "This script needs a system that uses systemd."
pactl info 2>/dev/null | grep -qi 'server name:.*pipewire' \
    || die "PipeWire is not your sound system. This script does not work with PulseAudio."
systemctl --user is-active --quiet wireplumber || die "WirePlumber is not running."

# ------------------------------------------------------------ questions
if [ "$ACTION" = setup ]; then
    scan_outputs
    AC3=unknown CHANS=0 NAME="$CARD port $DEV"
    if [ -z "$CARD" ]; then
        [ "${#OUTS[@]}" -gt 0 ] || die "No HDMI sound output found. Turn on the screen and sound system, then replug HDMI."
        say "Which HDMI output leads to your speakers?"
        print_outputs
        choose "${#OUTS[@]}"
        IFS='|' read -r CARD DEV NAME AC3 CHANS <<< "${OUTS[PICK-1]}"
    else
        for o in "${OUTS[@]}"; do
            [[ "$o" != "$CARD|$DEV|"* ]] || IFS='|' read -r CARD DEV NAME AC3 CHANS <<< "$o"
        done
    fi
    if [ -z "$MODE" ]; then
        say "Which sound mode?"
        cat <<'EOF'
  1) Dolby Digital 5.1    for soundbars, ARC and HDMI adapters. Slight delay.
  2) 5.1 uncompressed     for receivers and eARC. No delay.
  3) 7.1 uncompressed     for receivers and eARC with 7.1 speakers. No delay.
EOF
        choose 3
        MODES=(dolby51 pcm51 pcm71); MODE=${MODES[PICK-1]}
    fi
    case "$MODE" in
        dolby51) CH=6; LABEL="Dolby Digital 5.1" ;;
        pcm51)   CH=6; LABEL="5.1 uncompressed"; PROFILE=output:hdmi-surround ;;
        pcm71)   CH=8; LABEL="7.1 uncompressed"; PROFILE=output:hdmi-surround71 ;;
    esac
    if [ "$MODE" = dolby51 ] && [ "$AC3" = no ]; then
        warn "$NAME does not report Dolby Digital support."
        ask "Try anyway?" || exit 1
    elif [ "$MODE" != dolby51 ] && [ "$CHANS" != 0 ] && [ "$CHANS" -lt "$CH" ]; then
        warn "$NAME reports only $CHANS uncompressed channels, and this mode needs $CH."
        ask "Try anyway?" || exit 1
    fi
    if [ "$MODE" = dolby51 ] && ! have_encoder; then
        install_pkgs "$(pkg_names encoder)"
        have_encoder || die "The Dolby Digital encoder (ALSA a52 plugin) is not available from your
distribution's enabled package sources. Nothing was changed. The uncompressed modes work without it."
    fi
    command -v mpv >/dev/null || install_pkgs "$(pkg_names player)" \
        || warn "mpv was not installed, so the dolby-atmos command will not work yet."
fi

# ------------------------------------------------------------ backup and clean up
DEFAULT=$(pactl get-default-sink 2>/dev/null)
VOL=$(pactl get-sink-volume "$DEFAULT" 2>/dev/null | grep -o '[0-9]*%' | head -n1)
# Only carry over the volume of a surround output, never that of headphones.
case "$DEFAULT" in "$SINK"|*hdmi*) ;; *) VOL="" ;; esac
[[ "$VOL" =~ ^[0-9]+%$ ]] || VOL=30%
SAVED=$(cat "$OLDPROFILE_FILE" 2>/dev/null)

BACKUP="$HOME/surround-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP" || die "Could not create a backup folder. Nothing was changed."
for f in "${FILES[@]}" "$RC"; do
    [ -f "$f" ] || continue
    mkdir -p "$BACKUP$(dirname "$f")"
    cp -p "$f" "$BACKUP$f" || die "Could not back up $f. Nothing was changed."
done

PWCARD="" OLDPROFILE="" FINISHED=0
undo() {
    [ "$FINISHED" = 0 ] || return
    FINISHED=1
    trap '' INT TERM HUP
    say "Putting your earlier setup back"
    systemctl --user disable --now dolby51-volume.service 2>/dev/null
    rm -f "${FILES[@]}" "$RC"
    for f in "${FILES[@]}" "$RC"; do
        [ ! -f "$BACKUP$f" ] || cp -p "$BACKUP$f" "$f"
    done
    systemctl --user daemon-reload
    [ -z "$PWCARD" ] || pactl set-card-profile "$PWCARD" "$OLDPROFILE" 2>/dev/null
    restart_sound
    if [ -n "$PWCARD" ] && [ ! -f "$PW/pipewire.conf.d/ac3-sink.conf" ]; then
        pactl set-card-profile "$PWCARD" "$OLDPROFILE" 2>/dev/null; sleep 1
    fi
    if [ -f "$UNITS/dolby51-volume.service" ]; then
        systemctl --user enable --now dolby51-volume.service 2>/dev/null
    fi
    if [ -n "$DEFAULT" ]; then pactl set-default-sink "$DEFAULT" 2>/dev/null; fi
}
trap undo EXIT
trap 'exit 130' INT TERM HUP

say "Removing any earlier version of this setup"
systemctl --user disable --now dolby51-volume.service 2>/dev/null
rm -f "${FILES[@]}"
strip_rc
systemctl --user daemon-reload
restart_sound || die "Sound did not restart. Restart the computer, then try again."
echo "Copies of earlier files: $BACKUP"

if [ "$ACTION" = remove ]; then
    normal_hdmi "$SAVED"
    FINISHED=1
    say "Removed. Choose your output in Sound settings."
    exit 0
fi

# ------------------------------------------------------------ the graphics card in PipeWire
CARDNUM=$(readlink "/proc/asound/$CARD"); CARDNUM=${CARDNUM#card}
BLOCK=""
for _ in $(seq 10); do
    BLOCK=$(card_block "$CARDNUM"); [ -z "$BLOCK" ] || break
    sleep 1
done
[ -n "$BLOCK" ] || die "PipeWire does not list the sound card '$CARD'."
PWCARD=$(sed -n 's/^[[:space:]]*Name: //p' <<< "$BLOCK" | head -n1)
OLDPROFILE=$(active_profile <<< "$BLOCK")
PROFILES=$(profiles <<< "$BLOCK")
has_profile() { grep -q "^$1"$'\t' <<< "$PROFILES"; }

mkdir -p "$PW/pipewire.conf.d" "$UNITS" "$BIN" "$STATE"
say "Setting up $LABEL on $NAME"

if [ "$MODE" = dolby51 ]; then
    # -------------------------------------------------------- Dolby Digital 5.1
    [ ! -s "$RC" ] || [ -z "$(tail -c1 "$RC")" ] || echo >> "$RC"
    cat >> "$RC" <<EOF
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
    # Free the HDMI port. Cards that also carry the headphone jack keep that part.
    FREE=off
    for p in output:analog-stereo+input:analog-stereo output:analog-stereo; do
        if has_profile "$p"; then FREE=$p; break; fi
    done
    if [ "$FREE" = off ] && grep -q '^HiFi' <<< "$PROFILES"; then
        FREE=$OLDPROFILE
        warn "This card's normal HDMI output stays listed. Do not select it while using Dolby."
    fi
    [ "$FREE" = "$OLDPROFILE" ] || pactl set-card-profile "$PWCARD" "$FREE" \
        || die "Could not free the HDMI port."
    sleep 1

    OUT=""
    for fmt in S32LE S16LE ""; do     # the encoder's sample format varies by version
        FMTLINE=""; [ -z "$fmt" ] || FMTLINE="audio.format     = \"$fmt\""
        cat > "$PW/pipewire.conf.d/ac3-sink.conf" <<EOF
context.objects = [
    {   factory = adapter
        flags = [ nofail ]
        args = {
            factory.name     = api.alsa.pcm.sink
            node.name        = "$SINK"
            node.description = "Dolby Digital 5.1"
            media.class      = "Audio/Sink"
            api.alsa.path    = "a52_hdmi"
            session.suspend-timeout-seconds = 0
            node.pause-on-idle = false
            node.always-process = true
            $FMTLINE
            audio.rate       = 48000
            audio.channels   = 6
            audio.position   = [ FL FR RL RR FC LFE ]
        }
    }
]
EOF
        restart_sound || die "Sound did not restart."
        OUT=$(wait_sink "^$SINK\$") && break
    done
    if [ -z "$OUT" ]; then
        journalctl --user --since "-1min" --no-pager -u pipewire 2>/dev/null | tail -n 15
        die "PipeWire could not create the Dolby output. Is the sound system on?"
    fi

    # PipeWire does not reliably remember this output's volume, so a helper does.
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
    chmod +x "$BIN/dolby51-volume"
    echo "$VOL" > "$VOLFILE"
    systemctl --user daemon-reload
    systemctl --user enable --now dolby51-volume.service \
        || warn "The volume helper did not start, so the volume may reset after a reboot."
else
    # -------------------------------------------------------- uncompressed 5.1 or 7.1
    [ "$DEV" -eq 0 ] || PROFILE="$PROFILE-extra$DEV"
    if has_profile "$PROFILE+input:analog-stereo"; then USE="$PROFILE+input:analog-stereo"
    elif has_profile "$PROFILE"; then USE=$PROFILE
    else die "PipeWire does not offer $LABEL on this HDMI output. Try another mode or output."; fi
    pactl set-card-profile "$PWCARD" "$USE" || die "Could not switch to $LABEL."
    OUT=$(wait_sink "\\.${PROFILE#output:}\$") || die "The $LABEL output did not appear."
fi

# ------------------------------------------------------------ Atmos movie files
cat > "$BIN/dolby-atmos" <<EOF
#!/bin/bash
# Plays a movie file with its original Dolby or DTS track, so the sound system
# decodes it (Atmos included). Other apps are silent meanwhile.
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
chmod +x "$BIN/dolby-atmos"

# ------------------------------------------------------------ test
pactl set-sink-volume "$OUT" "$VOL"
pactl set-sink-mute "$OUT" 0
pactl set-default-sink "$OUT" || die "Could not select the new output."

play_test() { # ALSA's route into PipeWire has different names on each distribution
    local d
    for d in pipewire pulse default; do
        stdbuf -oL speaker-test -D "$d" -c "$CH" -r 48000 -t pink -l 1 2>/dev/null \
            | sed -un 's/^ *[0-9]* - /   /p'
        [ "${PIPESTATUS[0]}" -ne 0 ] || return 0
    done
    return 1
}
say "Speaker test at $VOL volume. Each speaker's name is shown as it plays."
play_test || die "The test sound could not play."
if ! ask "Did you hear all $CH speakers, each from the right place?"; then
    case "$MODE" in
        dolby51) die "Dolby did not reach every speaker. Check that the sound system is on and its
speakers are paired, or run the script again and choose another HDMI output." ;;
        *) die "Uncompressed sound did not reach every speaker. This is common with ARC and HDMI
adapters. Run the script again and choose Dolby Digital 5.1." ;;
    esac
fi

# Remember what normal HDMI looked like, for --remove.
if [ -n "$SAVED" ]; then echo "$SAVED" > "$OLDPROFILE_FILE"
elif [ "$OLDPROFILE" != off ]; then echo "$PWCARD $OLDPROFILE" > "$OLDPROFILE_FILE"; fi
FINISHED=1

say "Done: $LABEL on $NAME"
echo "Output:  $OUT"
echo "Volume:  $VOL, remembered after every reboot"
command -v mpv >/dev/null && echo "Movies:  $BIN/dolby-atmos movie.mkv"
echo "Undo:    bash $0 --remove"
echo "Restart your browser so it picks up the new output."
