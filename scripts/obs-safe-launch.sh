#!/usr/bin/env bash
# OBS Safe Launch Wrapper with USB Device Crash Recovery
# Handles USB capture device disconnections and OBS crashes gracefully
# Integrates with auto-reconnect for v4l2 device recovery
# Monitors OBS and restarts if it crashes due to capture device issues
#
# Usage: obs-safe-launch [--basedir /path/to/op-cap] [--device /dev/video0] [--vidpid 3188:1000] [--no-loopback] [--obs-args "arg1 arg2"]

set -euo pipefail

# Detect BASEDIR: can be overridden via --basedir, otherwise calculate from script location
_SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BASEDIR="${_SCRIPT_DIR}" # Default: parent of scripts directory
DEVICE=""
VIDPID=""
OBS_ARGS=""
SKIP_DEVICE_CHECK=0
LOG_DIR="${HOME}/.cache/obs-safe-launch"
LOG_FILE="$LOG_DIR/obs-crash-$(date +%Y%m%d_%H%M%S).log"
PID_FILE="/tmp/obs-safe-launch-monitor.pid"
# Stores original global.ini values so cleanup can restore them
OBS_GLOBAL_INI="${HOME}/.config/obs-studio/global.ini"
OBS_CONFIRM_ORIG=""
OBS_WARN_STOP_STREAM_ORIG=""
FEED_PID_FILE="/tmp/obs-safe-launch-feed.pid"
AUDIO_ROUTER_PID_FILE="/tmp/obs-safe-launch-audio-router.pid"
STREAM_STATE_FILE="/tmp/obs-safe-launch-streaming.state"
# Sentinel touched whenever the wrapper kills OBS intentionally (vs genuine crash)
CAPTURE_RESTART_SENTINEL="/tmp/obs-safe-launch-capture-restart"
# Written by log-watcher subshell when user manually stops the stream
USER_STOPPED_STREAM_FILE="/tmp/obs-safe-launch-user-stopped-stream"
MONITOR_INTERVAL=5
RECOVERY_TIMEOUT=3
CRASH_THRESHOLD="${OBS_SAFE_LAUNCH_CRASH_LIMIT:-0}" # 0 = unlimited; non-zero applies per crash event only
WAS_STREAMING=0
AUTO_RESUME_ENABLED=1 # Enable auto-resume by default
# Set to 1 when the wrapper killed OBS intentionally; suppresses --safe-mode on next launch
SAFE_MODE_OVERRIDE=0
# OBS crash sentinel directory (obs-studio 32+). Deleting run_* files before restart prevents the blocking "Crash Detected" dialogue after an unclean exit (SIGKILL).
# Respects $XDG_CONFIG_HOME per the OBS source (os_get_config_path).
OBS_CRASH_SENTINEL_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/obs-studio/.sentinel"

# Loopback config
LOOPBACK_DEV="/dev/video10"
LOOPBACK_NR=10
# Load service config so CAP_FPS/CAP_FMT/USB_CAPTURE_AUDIO match the running service
[ -f /etc/default/usb-capture ] && . /etc/default/usb-capture 2>/dev/null || true
CAP_RES="${USB_CAPTURE_RES:-3840x2160}"
CAP_FPS="${USB_CAPTURE_FPS:-30}"
CAP_FMT="${USB_CAPTURE_FORMAT:-NV12}"
HDR_MODE="${USB_CAPTURE_HDR_MODE:-2}"
# Fall back to env file VIDPID if not supplied on the command line
: "${VIDPID:=${USB_CAPTURE_VIDPID:-}}"
USE_LOOPBACK=1
ISOLATED_CONFIG_DIR=""
NO_V4L2_SHIM_DIR=""
STOP_REQUESTED=0
INTERRUPT_COUNT=0
STOPPED_SERVICE=0
SANDBOX_PROBED=0
SANDBOX_SUPPORTED=0

# Colours
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
NC='\033[0m'

# Logging functions
log_info() {
    echo -e "${BLUE}[$(date +'%H:%M:%S')]${NC} INFO: $*" | tee -a "$LOG_FILE"
}

log_ok() {
    echo -e "${GREEN}[$(date +'%H:%M:%S')]${NC} OK: $*" | tee -a "$LOG_FILE"
}

log_warn() {
    echo -e "${YELLOW}[$(date +'%H:%M:%S')]${NC} WARN: $*" | tee -a "$LOG_FILE"
}

log_error() {
    echo -e "${RED}[$(date +'%H:%M:%S')]${NC} ERROR: $*" | tee -a "$LOG_FILE"
}

log_recovery() {
    echo -e "${MAGENTA}[$(date +'%H:%M:%S')]${NC} RECOVERY: $*" | tee -a "$LOG_FILE"
}

# Parse command-line arguments
usage() {
    cat <<EOF
Usage: $(basename "$0") [options] [-- OBS_ARGS...]

Options:
  --basedir PATH         Path to op-cap project root
  --device DEVNODE       Capture device node (e.g. /dev/video0)
  --vidpid VID:PID       USB VID:PID for reset/rebind recovery
  --obs-args "ARGS"      Extra arguments passed to OBS
  --no-loopback          Skip v4l2loopback/feed.sh and launch OBS direct
  --direct-device        Alias for --no-loopback
  --no-device            Launch OBS in isolation mode (no device, no loopback, clean config)
  --auto-resume          Enable automatic stream resumption after crash (default: enabled)
  --no-auto-resume       Disable automatic stream resumption after crash
  --help                 Show this help

Examples:
  $(basename "$0") --device /dev/usb-video-capture1
  $(basename "$0") --device /dev/usb-video-capture1 --no-loopback
  $(basename "$0") --no-device
  $(basename "$0") --no-device --obs-args "--multiprofile"
EOF
}

parse_args() {
    while (("$#")); do
        case "$1" in
            --basedir)
                BASEDIR="$2"; shift 2
                ;;
            --device)
                DEVICE="$2"; shift 2
                ;;
            --vidpid)
                VIDPID="$2"; shift 2
                ;;
            --obs-args)
                OBS_ARGS="$2"; shift 2
                ;;
            --no-loopback | --direct-device)
                USE_LOOPBACK=0; shift
                ;;
            --no-device)
                SKIP_DEVICE_CHECK=1
                USE_LOOPBACK=0
                shift
                ;;
            --auto-resume)
                AUTO_RESUME_ENABLED=1; shift
                ;;
            --no-auto-resume)
                AUTO_RESUME_ENABLED=0; shift
                ;;
            --help | -h)
                usage; exit 0
                ;;
            --)
                shift
                if [ "$#" -gt 0 ]; then
                    OBS_ARGS="${OBS_ARGS:+$OBS_ARGS }$*"
                fi
                break
                ;;
            *)
                OBS_ARGS="${OBS_ARGS:+$OBS_ARGS }$1"; shift
                ;;
        esac
    done
}

# Device hiding is handled entirely by the LD_PRELOAD shim in setup_no_v4l2_preload; OBS config is left intact.
setup_isolated_obs_config() { return 0; }

# Create log directory
setup_logging() {
    mkdir -p "$LOG_DIR"
    log_info "OBS Safe Launch initialised"
    log_info "Project directory: $BASEDIR"
    log_info "Log file: $LOG_FILE"
}

# Check if USB device exists and is healthy
check_usb_device() {
    local dev="${1:-}"
    if [ -z "$dev" ]; then
        return 0 # No device specified, skip check
    fi

    if [ ! -c "$dev" ]; then
        log_warn "USB device $dev not found (may be disconnected)"
        return 1
    fi

    # Try to get basic device info
    if ! v4l2-ctl -d "$dev" --get-fmt-video &>/dev/null 2>&1; then
        log_warn "USB device $dev not responding to v4l2 commands"
        return 1
    fi

    log_ok "USB device $dev is healthy"
    return 0
}

# Check v4l2loopback is loaded
# exclusive_caps=0: allows both writer (feed.sh) and readers (OBS) simultaneously exclusive_caps=1 would block reading while writing - wrong for our use case
## Scan /sys for any v4l2loopback virtual video device; prints /dev/videoN or empty
_find_loopback_dev() {
    local sysdev
    for sysdev in /sys/devices/virtual/video4linux/video*; do
        [ -d "$sysdev" ] || continue
        local node="/dev/$(basename "$sysdev")"
        [ -c "$node" ] || continue
        # v4l2loopback devices appear as virtual; confirm via v4l2-ctl if available
        if command -v v4l2-ctl &>/dev/null; then
            if v4l2-ctl -d "$node" --info 2>/dev/null | grep -qi "loopback\|Dummy\|USB_Capture_Loop"; then
                echo "$node"; return
            fi
        else
            echo "$node"; return
        fi
    done
}

verify_v4l2loopback() {
    if lsmod | grep -q v4l2loopback; then
        # Module is loaded: find the actual device node (may not be at LOOPBACK_NR)
        local found
        found=$(_find_loopback_dev)

        if [ -n "$found" ]; then
            if [ "$found" != "$LOOPBACK_DEV" ]; then
                log_warn "Loopback found at $found (expected $LOOPBACK_DEV) — updating"
                LOOPBACK_DEV="$found"
            fi

            # Warn if exclusive_caps=1 (blocks readers while feed.sh writes)
            local excaps
            excaps=$(cat /sys/module/v4l2loopback/parameters/exclusive_caps 2>/dev/null | cut -d, -f1)
            if [ "$excaps" = "Y" ]; then
                log_warn "exclusive_caps=1 detected — OBS may get VIDIOC_STREAMON errors. Reload with:"
                log_warn "  sudo modprobe -r v4l2loopback && sudo modprobe v4l2loopback video_nr=$LOOPBACK_NR exclusive_caps=0 max_width=3840 max_height=2160"
            fi

            log_ok "v4l2loopback available at $LOOPBACK_DEV"
            return 0
        fi

        # Module loaded but no virtual video node found yet (race); wait briefly
        log_warn "v4l2loopback is loaded but no virtual device node found"
        return 1
    fi

    # Module not loaded: attempt modprobe
    log_info "Loading v4l2loopback (exclusive_caps=0, video_nr=${LOOPBACK_NR})..."
    if ! sudo modprobe v4l2loopback \
        video_nr="$LOOPBACK_NR" \
        card_label="USB_Capture_Loop" \
        exclusive_caps=0 \
        max_width=3840 max_height=2160 2>&1; then
        local kernel_ver
        kernel_ver=$(uname -r)
        log_error "modprobe v4l2loopback failed (kernel: $kernel_ver)"
        if dpkg -l v4l2loopback-dkms &>/dev/null 2>&1; then
            local dkms_ver
            dkms_ver=$(dpkg-query -W -f='${Version}' v4l2loopback-dkms 2>/dev/null | sed 's/^[^:]*://;s/-.*//')
            if [ -n "$dkms_ver" ]; then
                log_info "v4l2loopback-dkms ${dkms_ver} found; attempting DKMS build for kernel $kernel_ver..."
                sudo dkms install "v4l2loopback/${dkms_ver}" -k "$kernel_ver" 2>&1 | tee -a "$LOG_FILE" || true
                if ! sudo modprobe v4l2loopback video_nr="$LOOPBACK_NR" card_label="USB_Capture_Loop" \
                    exclusive_caps=0 max_width=3840 max_height=2160 2>&1; then
                    log_error "modprobe still failed after DKMS rebuild"
                    log_error "  Fix: sudo apt install linux-headers-${kernel_ver}"
                    log_error "  Then: sudo dkms install v4l2loopback/${dkms_ver} -k ${kernel_ver}"
                    return 1
                fi
                log_ok "v4l2loopback loaded after DKMS rebuild for kernel $kernel_ver"
            else
                log_error "v4l2loopback-dkms installed but cannot determine version"
                log_error "  Fix: sudo apt install --reinstall v4l2loopback-dkms linux-headers-${kernel_ver}"
                return 1
            fi
        else
            log_error "v4l2loopback-dkms is not installed"
            log_error "  Fix: sudo apt install v4l2loopback-dkms linux-headers-${kernel_ver}"
            log_error "  Or run: make deps  (from the op-cap project root)"
            return 1
        fi
    fi
    sleep 2

    local found
    found=$(_find_loopback_dev)
    if [ -n "$found" ]; then
        LOOPBACK_DEV="$found"
        log_ok "v4l2loopback loaded at $LOOPBACK_DEV"
        return 0
    fi

    log_error "v4l2loopback loaded but no device node appeared"
    return 1
}

setup_virtual_audio() {
    local _src="${USB_CAPTURE_AUDIO:-}"
    if [ -z "$_src" ] && [ -n "${USB_CAPTURE_VIDEO:-}" ]; then
        local _serial
        _serial=$(basename "$USB_CAPTURE_VIDEO" | sed 's/usb-\(.*\)-video-index[0-9]*//')
        [ -n "$_serial" ] && _src="alsa_input.usb-${_serial}-02.analog-stereo"
    fi
    [ -n "$_src" ] || {
        log_warn "No USB audio source — Mic/Aux will be silent"; return 0
    }
    command -v pactl >/dev/null 2>&1 || {
        log_warn "pactl not found — install pulseaudio-utils"; return 0
    }
    log_info "Audio source: $_src"
    pactl list modules short 2>/dev/null | awk '/module-virtual-source/ && /capture_card_loop/ {print $1}' | xargs -r -I{} pactl unload-module {} 2>/dev/null || true
    pactl list modules short 2>/dev/null | awk '/module-loopback/       && /capture_card_loop/ {print $1}' | xargs -r -I{} pactl unload-module {} 2>/dev/null || true
    pactl list modules short 2>/dev/null | awk '/module-null-sink/      && /capture_card_loop_sink/ {print $1}' | xargs -r -I{} pactl unload-module {} 2>/dev/null || true
    pactl load-module module-null-sink sink_name=capture_card_loop_sink channels=2 rate=48000 >/dev/null 2>&1 || true
    pactl load-module module-loopback source="$_src" sink=capture_card_loop_sink latency_msec=130 >/dev/null 2>&1 || true
    if pactl load-module module-virtual-source source_name=capture_card_loop master=capture_card_loop_sink.monitor source_properties='device.description="Capture Card Loopback"' >/dev/null 2>&1; then
        log_ok "Virtual audio source ready: capture_card_loop (+100ms delay via $_src)"
    else
        log_warn "module-virtual-source failed — OBS will read USB card directly"
    fi
    sleep 1
    local _pname
    _pname=$(awk -F= '/^CurrentProfile=/ {gsub(/[[:space:]]+/,"",$2); print $2; exit}' "${HOME}/.config/obs-studio/global.ini" 2>/dev/null)
    local _ini="${HOME}/.config/obs-studio/basic/profiles/${_pname:-Untitled}/basic.ini"
    [ -f "$_ini" ] && sed -i "s|=${_src}$|=capture_card_loop|g" "$_ini" 2>/dev/null || true
}

# Map a V4L2 FourCC string to its OBS numeric pixelformat code (uint32 little-endian).
# OBS stores the raw v4l2_fourcc() integer in the scene JSON; pixelformat=0 means "Any" which causes the plugin to take the first format the device enumerates — often the wrong one.
# Add new entries as needed; unknown formats fall back to 0 (auto).
_obs_pixfmt_for_fourcc() {
    case "${1^^}" in # uppercase comparison
        MJPG | MJPEG) echo 1196444237 ;; # v4l2_fourcc('M','J','P','G')
        NV12) echo 842094158 ;;          # v4l2_fourcc('N','V','1','2')
        YUYV | YUV2) echo 1448695129 ;;  # v4l2_fourcc('Y','U','Y','V')
        P010) echo 808530000 ;;          # v4l2_fourcc('P','0','1','0')
        *) echo 0 ;;                     # Any — let OBS negotiate
    esac
}

# Delete OBS crash sentinel files so the next launch does not detect a "crash" and show the blocking "Run in Safe Mode / Normal Mode" modal dialog.
# Context: OBS 32+ writes ~/.config/obs-studio/.sentinel/run_<UUID> at startup and removes it on clean exit. SIGKILL prevents cleanup, leaving the sentinel behind.
# Upstream removed --disable-shutdown-check in 32.0 (obsproject/obs-studio de997b1).
clear_obs_crash_sentinel() {
    if [ -d "$OBS_CRASH_SENTINEL_DIR" ]; then
        local _count
        _count=$(find "$OBS_CRASH_SENTINEL_DIR" -maxdepth 1 -name 'run_*' 2>/dev/null | wc -l)
        if [ "${_count:-0}" -gt 0 ]; then
            rm -f "$OBS_CRASH_SENTINEL_DIR"/run_* 2>/dev/null || true
            log_info "Cleared ${_count} OBS crash sentinel file(s) — unclean-exit flag removed"
        fi
    fi
}

# Start feed.sh: bridge USB device -> v4l2loopback
start_feed() {
    if [ -z "$DEVICE" ]; then
        log_warn "No device specified, skipping feed.sh"
        return 0
    fi

    local feed_script="$BASEDIR/ffmpeg/feed.sh"
    if [ ! -x "$feed_script" ]; then
        log_error "feed.sh not found or not executable at $feed_script"
        return 1
    fi

    # Reuse the systemd feed if it is already bridging the device to the loopback
    if systemctl is-active --quiet usb-capture-ffmpeg.service 2>/dev/null; then
        log_info "Loopback feed already active via usb-capture-ffmpeg.service — skipping feed.sh"
        # Wait for FFmpeg to declare its output format on the loopback before OBS opens it
        local _n=0
        while [ $_n -lt 8 ]; do
            v4l2-ctl -d "$LOOPBACK_DEV" --get-fmt-video 2>/dev/null | grep -qE 'Width/Height\s*:\s*[1-9]' && break
            sleep 1
            _n=$((_n + 1))
        done
        sleep 1
        return 0
    fi

    # Release any stale process holding the device before FFmpeg opens it
    if command -v fuser >/dev/null 2>&1 && fuser "$DEVICE" >/dev/null 2>&1; then
        log_warn "Device $DEVICE is held by a stale process — releasing..."
        fuser -k "$DEVICE" 2>/dev/null || true
        sleep 1
    fi

    log_info "Starting feed.sh: $DEVICE -> $LOOPBACK_DEV (${CAP_RES}@${CAP_FPS} ${CAP_FMT} HDR_MODE=${HDR_MODE})"
    USB_CAPTURE_HDR_MODE="$HDR_MODE" \
        bash "$feed_script" "$DEVICE" "$LOOPBACK_DEV" "$CAP_RES" "$CAP_FPS" "$CAP_FMT" \
        >>"$LOG_FILE" 2>&1 &
    echo $! >"$FEED_PID_FILE"
    log_ok "feed.sh started (PID: $(cat $FEED_PID_FILE))"

    # Give feed.sh a moment to connect and declare format on loopback
    sleep 3

    if ! kill -0 "$(cat $FEED_PID_FILE)" 2>/dev/null; then
        log_error "feed.sh died — check if $DEVICE is held by another process: fuser $DEVICE"
        return 1
    fi
}

# Watchdog: restart feed.sh on death or output freeze, exits when PID_FILE is removed
supervise_feed() {
    local _hung=0 _last_wb=""
    while [ -f "$PID_FILE" ]; do
        sleep 5
        [ -f "$PID_FILE" ] || break
        local fpid
        fpid=$(cat "$FEED_PID_FILE" 2>/dev/null || echo "")
        if [ -z "$fpid" ] || ! kill -0 "$fpid" 2>/dev/null; then
            log_warn "feed.sh died (PID: ${fpid:-unknown}). Restarting in 2s..."
            sleep 2
            [ -f "$PID_FILE" ] || break
            start_feed || log_error "feed.sh restart failed"
            _hung=0
            _last_wb=""; continue
        fi
        # feed.sh is a bash wrapper; find the actual FFmpeg child
        local _ffpid
        _ffpid=$(pgrep -n -P "$fpid" 2>/dev/null || echo "$fpid")
        # Freeze: FFmpeg alive but write_bytes to /dev/video10 stopped increasing
        local _wb
        _wb=$(grep '^write_bytes:' /proc/"$_ffpid"/io 2>/dev/null | awk '{print $2}')
        if [ -n "$_last_wb" ] && [ -n "$_wb" ] && [ "$_wb" = "$_last_wb" ]; then
            _hung=$((_hung + 1))
            if [ $_hung -ge 2 ]; then
                log_warn "feed.sh frozen (no loopback output for ~$(((_hung + 1) * 5))s) — restarting"
                kill -9 "$_ffpid" 2>/dev/null || true
                kill -9 "$fpid" 2>/dev/null || true
                rm -f "$FEED_PID_FILE"
                _hung=0
                _last_wb=""
                sleep 5
                [ -f "$PID_FILE" ] || break
                start_feed || log_error "feed.sh restart failed after freeze"
            fi
        else
            _hung=0
            _last_wb="$_wb"
        fi
    done
}

# Stop feed.sh
stop_feed() {
    # Stop audio router
    if [ -f "$AUDIO_ROUTER_PID_FILE" ]; then
        kill -TERM "$(cat "$AUDIO_ROUTER_PID_FILE")" 2>/dev/null || true
        rm -f "$AUDIO_ROUTER_PID_FILE"
    fi
    if [ -f "$FEED_PID_FILE" ]; then
        local fpid
        fpid=$(cat "$FEED_PID_FILE")
        if kill -0 "$fpid" 2>/dev/null; then
            log_info "Stopping feed.sh (PID: $fpid)"
            kill -TERM "$fpid" 2>/dev/null || true
            sleep 2
            kill -9 "$fpid" 2>/dev/null || true
        fi
        rm -f "$FEED_PID_FILE"
    fi
    # Kill any orphaned ffmpeg pointing at the USB device
    pkill -f "ffmpeg.*usb-video-capture" 2>/dev/null || true
}

# Start auto-reconnect monitor if device specified
start_auto_reconnect() {
    if [ -z "$DEVICE" ]; then
        log_info "Skipping auto-reconnect (no device specified)"
        return 0
    fi

    # In no-loopback mode, run auto_reconnect for USB reset/rebind and kill OBS on reconnect
    if [ "$USE_LOOPBACK" -eq 0 ]; then
        log_info "Starting device reconnect monitor for $DEVICE (direct-device mode)..."
        sudo "$BASEDIR/scripts/auto_reconnect.sh" \
            --device "$DEVICE" \
            ${VIDPID:+--vidpid "$VIDPID"} \
            --restart-obs \
            --restart-sentinel "$CAPTURE_RESTART_SENTINEL" \
            &>>"$LOG_FILE" &
        echo $! >"$PID_FILE"
        log_ok "Device reconnect monitor started (PID: $(cat "$PID_FILE"))"
        return 0
    fi

    if [ ! -f "$BASEDIR/scripts/auto_reconnect.sh" ]; then
        log_warn "auto_reconnect.sh not found at $BASEDIR/scripts/"
        return 1
    fi

    if [ -z "$VIDPID" ]; then
        log_warn "VIDPID not specified — auto-reconnect will watch device node only"
    fi

    log_info "Starting auto-reconnect monitor for $DEVICE (${VIDPID:-device-watch mode})..."
    # Use direct invocation so the NOPASSWD sudoers rule matches the script path
    # (rule covers the script directly, not 'bash script.sh').
    sudo "$BASEDIR/scripts/auto_reconnect.sh" \
        --vidpid "$VIDPID" \
        --device "$DEVICE" \
        --ffmpeg-service "usb-capture-ffmpeg.service" \
        --restart-sentinel "$CAPTURE_RESTART_SENTINEL" \
        &>>"$LOG_FILE" &

    # Save monitor PID
    echo $! >"$PID_FILE"
    log_ok "Auto-reconnect monitor started (PID: $(cat "$PID_FILE"))"
}

# Stop auto-reconnect monitor and any feed supervisor recorded in PID_FILE
stop_auto_reconnect() {
    if [ -f "$PID_FILE" ]; then
        local _pids=()
        while IFS= read -r _p; do [ -n "$_p" ] && _pids+=("$_p"); done <"$PID_FILE"
        rm -f "$PID_FILE" # remove before kills so supervise_feed loop exits cleanly
        for _p in "${_pids[@]}"; do kill "$_p" 2>/dev/null || true; done
        sleep 1
    fi
}

# Pre-flight checks
pre_flight_checks() {
    log_info "Running pre-flight checks..."

    # Verify BASEDIR exists
    if [ ! -d "$BASEDIR" ]; then
        log_error "Project directory not found: $BASEDIR"
        log_error "Specify correct path with: --basedir /path/to/op-cap"
        exit 1
    fi

    if [ ! -d "$BASEDIR/scripts" ]; then
        log_error "Scripts directory not found: $BASEDIR/scripts"
        log_error "BASEDIR seems incorrect: $BASEDIR"
        exit 1
    fi

    # Check for required commands
    for cmd in obs v4l2-ctl; do
        if ! command -v "$cmd" &>/dev/null; then
            local pkg
            case "$cmd" in
                v4l2-ctl) pkg="v4l-utils" ;;
                *) pkg="$cmd" ;;
            esac
            log_error "$cmd not found. Install with: sudo apt install $pkg"
            exit 1
        fi
    done

    # Check if device specified and accessible
    if [ "$SKIP_DEVICE_CHECK" -eq 0 ]; then
        if [ -n "$DEVICE" ]; then
            if ! check_usb_device "$DEVICE"; then
                log_warn "USB device $DEVICE may be inaccessible. Continuing anyway..."
                log_info "If connection issues persist, check:"
                log_info "  - lsusb (device enumerated?)"
                log_info "  - dmesg (driver errors?)"
                log_info "  - sudo $BASEDIR/scripts/validate_capture.sh $DEVICE"
                log_warn ""
                log_warn "To launch OBS without a device and configure sources manually,"
                log_warn "run with --no-device flag."
            fi
        fi
    else
        log_info "Device checks skipped (--no-device flag). Configure sources manually in OBS."
    fi

    # Verify v4l2loopback if using isolation mode
    if [ "$USE_LOOPBACK" -eq 1 ]; then
        verify_v4l2loopback || log_warn "v4l2loopback not available (no device isolation)"
    else
        log_info "Loopback mode disabled (--no-loopback): OBS will use capture device directly"
    fi

    log_ok "Pre-flight checks complete"
}

# Load GPU driver optimisations
load_driver_optimizations() {
    if [ -f /etc/profile.d/obs-wayland.sh ]; then
        log_info "Loading driver optimisations from /etc/profile.d/obs-wayland.sh"
        source /etc/profile.d/obs-wayland.sh
        log_ok "Driver optimisations loaded"
    else
        log_warn "GPU driver optimisations not found. Run: sudo make optimise-drivers"
    fi
}

request_stop() {
    INTERRUPT_COUNT=$((INTERRUPT_COUNT + 1))
    STOP_REQUESTED=1
}

probe_sandbox_support() {
    if [ "$SANDBOX_PROBED" -eq 1 ]; then
        return 0
    fi

    SANDBOX_PROBED=1

    if ! command -v systemd-run >/dev/null 2>&1; then
        log_warn "--no-device: systemd-run not available; sandbox disabled"
        SANDBOX_SUPPORTED=0
        return 0
    fi

    if ! systemctl --user show-environment >/dev/null 2>&1; then
        log_warn "--no-device: user systemd session not available; sandbox disabled"
        SANDBOX_SUPPORTED=0
        return 0
    fi

    # Probe exactly the property support we need before launching OBS.
    if systemd-run --user --wait --collect --quiet \
        --property=PrivateDevices=yes \
        /bin/true >/dev/null 2>&1; then
        SANDBOX_SUPPORTED=1
        log_info "--no-device: PrivateDevices sandbox available"
    else
        SANDBOX_SUPPORTED=0
        log_warn "--no-device: PrivateDevices unsupported in this environment; sandbox disabled"
    fi
}

# Deauthorize the capture device at the USB level so the kernel driver releases it entirely.
# More thorough than the LD_PRELOAD shim alone: prevents uvcvideo from holding the device and removes it from the active USB graph while OBS is running in --no-device mode.
USB_DEAUTH_SYS=""
usb_deauthorize_device() {
    local _vp="${USB_CAPTURE_VIDPID:-${VIDPID:-}}"
    [ -n "$_vp" ] || return 0
    local _v=${_vp%:*} _p=${_vp#*:}
    local _sys
    _sys=$(for _d in /sys/bus/usb/devices/*/idVendor; do
        _dir=$(dirname "$_d")
        [ "$(cat "$_dir/idVendor" 2>/dev/null)" = "$_v" ] || continue
        [ "$(cat "$_dir/idProduct" 2>/dev/null)" = "$_p" ] || continue
        echo "$_dir"; break
    done)
    [ -n "$_sys" ] || {
        log_warn "--no-device: USB device $_vp not found in sysfs, skipping deauthorize"; return 0
    }
    USB_DEAUTH_SYS="$_sys"
    if echo 0 | sudo tee "$_sys/authorized" >/dev/null 2>&1; then
        log_ok "--no-device: USB device $_vp deauthorized (kernel driver released)"
    else
        log_warn "--no-device: could not deauthorize $_vp (may need root or kernel support)"
        USB_DEAUTH_SYS=""
    fi
}

usb_reauthorize_device() {
    [ -n "$USB_DEAUTH_SYS" ] || return 0
    echo 1 | sudo tee "$USB_DEAUTH_SYS/authorized" >/dev/null 2>&1 || true
    log_info "USB device reauthorized: $USB_DEAUTH_SYS"
    USB_DEAUTH_SYS=""
}

setup_no_v4l2_preload() {
    if [ "$SKIP_DEVICE_CHECK" -ne 1 ]; then
        return 0
    fi

    # Prefer the pre-built shim from make build; avoids snap-confined gcc at runtime
    local prebuilt="$BASEDIR/src/hide_v4l2.so"
    if [ -f "$prebuilt" ]; then
        if [ -n "${LD_PRELOAD:-}" ]; then
            export LD_PRELOAD="$prebuilt:$LD_PRELOAD"
        else
            export LD_PRELOAD="$prebuilt"
        fi
        log_info "--no-device: V4L2 device hide shim active (pre-built)"
        usb_deauthorize_device
        local obs_real
        obs_real=$(readlink -f "$(command -v obs 2>/dev/null)" 2>/dev/null || true)
        if [[ "$obs_real" == /snap/* ]]; then
            log_warn "--no-device: OBS is snap-confined ($obs_real); LD_PRELOAD shim cannot reach inside the snap"
            log_warn "--no-device: capture source errors in the OBS scene (e.g. v4l2-input ioctl) are expected and benign"
        fi
        return 0
    fi

    if ! command -v gcc >/dev/null 2>&1; then
        log_warn "--no-device: pre-built shim not found and gcc unavailable; run: make build"
        return 0
    fi

    NO_V4L2_SHIM_DIR=$(mktemp -d /tmp/obs-safe-launch-v4l2shim.XXXXXX)
    cat >"$NO_V4L2_SHIM_DIR/hide_v4l2.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <dirent.h>

static int starts_with(const char *s, const char *p) {
    return s && p && strncmp(s, p, strlen(p)) == 0;
}

static int block_path(const char *path) {
    return starts_with(path, "/dev/video") ||
           starts_with(path, "/dev/v4l") ||
           starts_with(path, "/sys/class/video4linux") ||
           starts_with(path, "/sys/devices/virtual/video4linux");
}

typedef int (*open_fn_t)(const char *, int, ...);
typedef int (*openat_fn_t)(int, const char *, int, ...);
typedef DIR *(*opendir_fn_t)(const char *);

int open(const char *pathname, int flags, ...) {
    static open_fn_t real_open = NULL;
    if (!real_open) real_open = (open_fn_t)dlsym(RTLD_NEXT, "open");

    if (block_path(pathname)) {
        errno = ENOENT;
        return -1;
    }

    va_list ap;
    va_start(ap, flags);
    mode_t mode = va_arg(ap, mode_t);
    va_end(ap);
    return real_open(pathname, flags, mode);
}

int open64(const char *pathname, int flags, ...) {
    static open_fn_t real_open64 = NULL;
    if (!real_open64) real_open64 = (open_fn_t)dlsym(RTLD_NEXT, "open64");

    if (block_path(pathname)) {
        errno = ENOENT;
        return -1;
    }

    va_list ap;
    va_start(ap, flags);
    mode_t mode = va_arg(ap, mode_t);
    va_end(ap);
    return real_open64(pathname, flags, mode);
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    static openat_fn_t real_openat = NULL;
    if (!real_openat) real_openat = (openat_fn_t)dlsym(RTLD_NEXT, "openat");

    if (block_path(pathname)) {
        errno = ENOENT;
        return -1;
    }

    va_list ap;
    va_start(ap, flags);
    mode_t mode = va_arg(ap, mode_t);
    va_end(ap);
    return real_openat(dirfd, pathname, flags, mode);
}

DIR *opendir(const char *name) {
    static opendir_fn_t real_opendir = NULL;
    if (!real_opendir) real_opendir = (opendir_fn_t)dlsym(RTLD_NEXT, "opendir");

    if (block_path(name)) {
        errno = ENOENT;
        return NULL;
    }

    return real_opendir(name);
}
EOF

    if gcc -shared -fPIC -O2 -o "$NO_V4L2_SHIM_DIR/hide_v4l2.so" "$NO_V4L2_SHIM_DIR/hide_v4l2.c" -ldl >/dev/null 2>&1; then
        if [ -n "${LD_PRELOAD:-}" ]; then
            export LD_PRELOAD="$NO_V4L2_SHIM_DIR/hide_v4l2.so:$LD_PRELOAD"
        else
            export LD_PRELOAD="$NO_V4L2_SHIM_DIR/hide_v4l2.so"
        fi
        log_info "--no-device: enabled V4L2 obfuscation shim via LD_PRELOAD"
    else
        log_warn "--no-device: failed to build V4L2 obfuscation shim"
        rm -rf "$NO_V4L2_SHIM_DIR" || true
        NO_V4L2_SHIM_DIR=""
    fi
}

# Run OBS process. In --no-device mode, prefer a process-level device sandbox so OBS cannot enumerate /dev/video* even if it probes hardware globally.
run_obs() {
    # Safe-mode flag is determined by the caller (main loop) so it is set in the parent shell rather than a pipe subshell, which cannot propagate variable writes back to the parent.
    # Use ${1-} (not ${1:-}) so an explicitly-passed empty string means "no safe mode" rather than falling back to --safe-mode.
    local _safe_flag="${1---safe-mode}"
    # --startstreaming is silently ignored by OBS when --safe-mode is active (source: LoadData guard).
    [[ "${OBS_ARGS:-}" =~ "--startstreaming" ]] && _safe_flag=""

    if [ "$SKIP_DEVICE_CHECK" -eq 1 ]; then
        probe_sandbox_support
        if [ "$SANDBOX_SUPPORTED" -eq 1 ]; then
            log_info "--no-device: launching OBS with systemd PrivateDevices sandbox"
            # shellcheck disable=SC2086
            systemd-run --user --wait --collect \
                --property=PrivateDevices=yes \
                --property=PrivateTmp=yes \
                --property=ProtectControlGroups=yes \
                --property=ProtectKernelTunables=yes \
                --quiet \
                obs ${_safe_flag:+"$_safe_flag"} --disable-missing-files-check $OBS_ARGS
            return $?
        fi

        log_warn "--no-device: using standard launch fallback"
    fi

    # In loopback mode, hide the physical capture device so OBS cannot fall back to reading it directly when the loopback stalls (which blocks the FFmpeg reader).
    if [ "$USE_LOOPBACK" -eq 1 ] && [ -n "${DEVICE:-}" ]; then
        local _shim="$BASEDIR/src/hide_v4l2.so"
        if [ -f "$_shim" ]; then
            local _preload="${LD_PRELOAD:+$LD_PRELOAD:}$_shim"
            # shellcheck disable=SC2086
            HIDE_V4L2_DEVICE="$DEVICE" LD_PRELOAD="$_preload" \
                obs ${_safe_flag:+"$_safe_flag"} --disable-missing-files-check $OBS_ARGS
            return $?
        fi
    fi

    # shellcheck disable=SC2086
    obs ${_safe_flag:+"$_safe_flag"} --disable-missing-files-check $OBS_ARGS
}

# Check if OBS was streaming via websocket or log file
detect_streaming_state() {
    # Real-time state file written by the log watcher takes priority over log scanning
    if [ -f "$STREAM_STATE_FILE" ]; then
        log_info "Detected active stream (stream state file)"
        return 0
    fi
    # Fall back to full log scan (handles cases where watcher wasn't running)
    if [ -f "$LOG_FILE" ] && grep -q "==== Streaming Start" "$LOG_FILE" 2>/dev/null \
        && ! grep -q "User stopped the stream" "$LOG_FILE" 2>/dev/null; then
        log_info "Detected active stream (log scan)"
        echo "1" >"$STREAM_STATE_FILE"
        return 0
    fi
    log_info "No active stream found in logs"
    return 1
}

# Handle OBS exit and decide whether to recover/restart
handle_obs_exit() {
    set +e # Disable error exit for this function
    local exit_code="$1"
    local crash_attempt=1

    if [ "$STOP_REQUESTED" -eq 1 ]; then
        # A single Ctrl+C on a non-zero exit means the user killed a stuck OBS, not the wrapper.
        # Clear the stop request so the recovery loop can restart OBS.
        # Two or more interrupts (or SIGTERM) keeps the stop.
        if [ "$exit_code" -ne 0 ] && [ "$INTERRUPT_COUNT" -le 1 ]; then
            log_info "Single interrupt on crash exit — clearing stop flag, attempting recovery"
            STOP_REQUESTED=0
            INTERRUPT_COUNT=0
            SAFE_MODE_OVERRIDE=1 # user-forced kill is intentional; don't penalise with safe mode
        else
            set -e
            return 1
        fi
    fi

    # Detect if OBS was streaming before crash
    detect_streaming_state && WAS_STREAMING=1

    log_warn "OBS process exited with code: $exit_code"

    # Check if this was a crash (non-zero exit or signal)
    if [ "$exit_code" -ne 0 ]; then
        if [ "$SKIP_DEVICE_CHECK" -eq 1 ]; then
            log_error "--no-device mode: OBS exited non-zero ($exit_code); not auto-restarting to avoid crash loops"
            set -e
            return 1
        fi

        if [ "$CRASH_THRESHOLD" -gt 0 ] && [ "$crash_attempt" -gt "$CRASH_THRESHOLD" ]; then
            log_error "Crash recovery blocked by OBS_SAFE_LAUNCH_CRASH_LIMIT=$CRASH_THRESHOLD"
            set -e
            return 1
        fi

        if [ "$CRASH_THRESHOLD" -gt 0 ]; then
            log_recovery "Attempting recovery (event attempt $crash_attempt/$CRASH_THRESHOLD)"
        else
            log_recovery "Attempting recovery (unlimited mode)"
        fi
        # Use a short wait for wrapper-induced restarts (reconnect/capture-loss); full timeout for genuine crashes
        local _recovery_wait=$RECOVERY_TIMEOUT
        [ "${SAFE_MODE_OVERRIDE:-0}" -eq 1 ] && _recovery_wait=1
        log_recovery "Waiting ${_recovery_wait}s before restart..."
        sleep "$_recovery_wait"

        # Restart auto-reconnect if it died
        if [ -n "$DEVICE" ]; then
            if ! kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
                log_recovery "Auto-reconnect died, restarting..."
                start_auto_reconnect || log_recovery "Auto-reconnect restart failed"
            fi
        fi

        # Add --startstreaming flag if OBS was streaming before crash and auto-resume is enabled
        if [ "$AUTO_RESUME_ENABLED" -eq 1 ] && [ "$WAS_STREAMING" -eq 1 ]; then
            if [[ ! "$OBS_ARGS" =~ "--startstreaming" ]]; then
                log_recovery "Auto-resuming stream after crash recovery"
                OBS_ARGS="${OBS_ARGS:+$OBS_ARGS }--startstreaming"
            fi
        fi

        # --safe-mode mirrors the OBS post-crash dialogue; --disable-missing-files-check prevents blocking dialogues

        log_recovery "Returning 0 (continue loop)"
        set -e
        return 0
    else
        log_info "Clean exit"
        set -e
        return 0
    fi
}

# Main launcher loop
main() {
    parse_args "$@"
    setup_logging

    log_ok "=== OBS Safe Launch Wrapper ==="
    log_info "PROJECT_DIR: $BASEDIR"
    log_info "DEVICE: ${DEVICE:-none}"
    log_info "VIDPID: ${VIDPID:-none}"
    log_info "MODE: $([ "$USE_LOOPBACK" -eq 1 ] && echo "loopback" || echo "direct-device")"
    log_info "DEVICE_CHECK: $([ "$SKIP_DEVICE_CHECK" -eq 1 ] && echo "disabled" || echo "enabled")"
    log_info "OBS_ARGS: ${OBS_ARGS:-none}"

    if ! [[ "$CRASH_THRESHOLD" =~ ^[0-9]+$ ]]; then
        log_warn "Invalid OBS_SAFE_LAUNCH_CRASH_LIMIT='$CRASH_THRESHOLD' (expected integer). Falling back to 0 (unlimited)."
        CRASH_THRESHOLD=0
    fi
    log_info "CRASH_LIMIT: $CRASH_THRESHOLD (0=unlimited, per crash event)"

    pre_flight_checks
    load_driver_optimizations
    setup_no_v4l2_preload

    # Set up cleanup trap early
    trap 'request_stop' INT TERM
    trap 'cleanup' EXIT

    if [ "$USE_LOOPBACK" -eq 1 ]; then
        if ! verify_v4l2loopback; then
            log_warn "v4l2loopback unavailable — falling back to direct device mode (run: make deps to install)"
            USE_LOOPBACK=0
        fi
    fi

    if [ "$USE_LOOPBACK" -eq 1 ]; then
        start_feed
        setup_virtual_audio
        # Only supervise if we started our own feed; service-managed feeds need no watchdog
        if [ -f "$FEED_PID_FILE" ]; then
            supervise_feed &
            local supervisor_pid=$!
            echo "$supervisor_pid" >>"$PID_FILE"
        fi

        log_info "Launching OBS pointed at loopback: $LOOPBACK_DEV"
        log_info "OBS should NOT be configured to open $DEVICE directly"

        # Re-patch scene sources to the loopback device on every launch.
        # OBS writes device_id back to whatever it last used on exit, so this must run each time. Also clears pixelformat so OBS auto-negotiates with the loopback rather than trying to match the physical device's saved format.
        local _obs_scenes="${HOME}/.config/obs-studio/basic/scenes"
        if command -v jq >/dev/null 2>&1 && [ -d "$_obs_scenes" ]; then
            for _fp in "$_obs_scenes"/*.json; do
                [ -f "$_fp" ] || continue
                jq --arg dev "$LOOPBACK_DEV" \
                    '.sources |= map(if .id == "v4l2_input" and ((.settings.device_id // "") | startswith("/dev/")) and .settings.device_id != $dev then .settings.device_id = $dev | .settings.pixelformat = 0 else . end)' \
                    "$_fp" >"${_fp}.tmp" 2>/dev/null && mv "${_fp}.tmp" "$_fp" || rm -f "${_fp}.tmp"
            done
        fi
    else
        log_info "Skipping loopback/feed (--no-loopback)"
        if [ -n "$DEVICE" ]; then
            log_info "Configure OBS source to use device directly: $DEVICE"
            # Stop the loopback service so the physical device is free for direct use
            if systemctl is-active --quiet usb-capture-ffmpeg.service 2>/dev/null; then
                log_warn "Stopping usb-capture-ffmpeg.service to free $DEVICE for direct access..."
                sudo systemctl stop usb-capture-ffmpeg.service 2>/dev/null || true
                # Stop monitor service too - it would otherwise auto-restart ffmpeg, creating the loopback device
                sudo systemctl stop usb-capture-monitor.service 2>/dev/null || true
                STOPPED_SERVICE=1
                sleep 2
            fi
            # Release any stale process (e.g. leftover feed.sh from a previous cobs session)
            if command -v fuser >/dev/null 2>&1 && fuser "$DEVICE" >/dev/null 2>&1; then
                log_warn "Releasing stale process holding $DEVICE..."
                fuser -k "$DEVICE" 2>/dev/null || true
                sleep 1
            fi
            # Patch scene to the physical device so OBS does not open the loopback.
            # Use the known working FourCC so OBS doesn't auto-negotiate to the wrong format
            # (e.g. YUYV instead of MJPG) especially on freshly re-enumerated USB devices.
            local _pixfmt
            _pixfmt=$(_obs_pixfmt_for_fourcc "${CAP_FMT:-}")
            local _obs_scenes="${HOME}/.config/obs-studio/basic/scenes"
            if command -v jq >/dev/null 2>&1 && [ -d "$_obs_scenes" ]; then
                for _fp in "$_obs_scenes"/*.json; do
                    [ -f "$_fp" ] || continue
                    jq --arg dev "$DEVICE" --argjson pfmt "$_pixfmt" \
                        '.sources |= map(if .id == "v4l2_input" and ((.settings.device_id // "") | startswith("/dev/")) and .settings.device_id != $dev then .settings.device_id = $dev | .settings.pixelformat = $pfmt else . end)' \
                        "$_fp" >"${_fp}.tmp" 2>/dev/null && mv "${_fp}.tmp" "$_fp" || rm -f "${_fp}.tmp"
                done
            fi
        fi
    fi

    # Step 3: start auto-reconnect monitor for USB device recovery (only if device specified)
    if [ "$SKIP_DEVICE_CHECK" -eq 0 ]; then
        start_auto_reconnect
    else
        log_info "Device monitoring disabled (--no-device): OBS is protected from crash-restart loops only"
    fi

    # Watch OBS output for streaming state and capture-source loss.
    # Maintains STREAM_STATE_FILE in real-time so detect_streaming_state works after long sessions.
    # Threshold: ignore stops < 1000 frames (device settings changes take only a few frames).
    (tail -n 0 -F "$LOG_FILE" 2>/dev/null \
        | grep --line-buffered -E "Stopped capture after|==== Streaming Start|==== Streaming Stop|User stopped the stream" \
        | while IFS= read -r _line; do
            case "$_line" in
                *"==== Streaming Start"*)
                    echo 1 >"$STREAM_STATE_FILE"
                    ;;
                *"User stopped the stream"*)
                    rm -f "$STREAM_STATE_FILE"
                    # Tell the main loop not to re-inject --startstreaming on the next restart
                    touch "$USER_STOPPED_STREAM_FILE"
                    ;;
                *"==== Streaming Stop"*)
                    # Unexpected stream stop (no User-stopped-stream event preceded it)
                    [ -f "$STREAM_STATE_FILE" ] || continue
                    touch "$CAPTURE_RESTART_SENTINEL"
                    _obs_pid=$(pgrep -n -f 'obs.*--disable-missing-files-check' 2>/dev/null || pgrep -xn obs 2>/dev/null || echo "")
                    if [ -n "$_obs_pid" ]; then
                        # Collect children before SIGTERM — they reparent to init after SIGKILL and become invisible to pgrep -P. CEF/browser helper processes survive SIGKILL of the main
                        # OBS process and hold the inherited pipeline write-fd open, stalling tee.
                        _obs_children=$(pgrep -P "$_obs_pid" 2>/dev/null | tr '\n' ' ') || _obs_children=""
                        kill -TERM "$_obs_pid" 2>/dev/null || true
                        sleep 2
                        # SIGKILL if the streaming-confirm dialogue or anything else is still blocking exit
                        kill -0 "$_obs_pid" 2>/dev/null && kill -KILL "$_obs_pid" 2>/dev/null || true
                        for _c in $_obs_children; do
                            kill -KILL "$_c" 2>/dev/null || true
                        done
                    fi
                    sleep 5 # debounce: suppress duplicate events while OBS restarts
                    ;;
                *"Stopped capture after"*)
                    _n=$(echo "$_line" | grep -oE '[0-9]+' | tail -1)
                    [ "${_n:-0}" -lt 1000 ] && continue
                    touch "$CAPTURE_RESTART_SENTINEL"
                    _obs_pid=$(pgrep -n -f 'obs.*--disable-missing-files-check' 2>/dev/null || pgrep -xn obs 2>/dev/null || echo "")
                    if [ -n "$_obs_pid" ]; then
                        _obs_children=$(pgrep -P "$_obs_pid" 2>/dev/null | tr '\n' ' ') || _obs_children=""
                        kill -TERM "$_obs_pid" 2>/dev/null || true
                        sleep 2
                        kill -0 "$_obs_pid" 2>/dev/null && kill -KILL "$_obs_pid" 2>/dev/null || true
                        for _c in $_obs_children; do
                            kill -KILL "$_c" 2>/dev/null || true
                        done
                    fi
                    sleep 5 # debounce
                    ;;
            esac
        done) &
    echo $! >>"$PID_FILE"
    echo ""

    # Disable OBS exit-confirmation dialogues so SIGTERM always exits cleanly; restored in cleanup.
    # ConfirmOnExit ([General]) suppresses the general quit prompt.
    # WarnBeforeStoppingStream ([BasicWindow]) suppresses the "stream is active" blocking dialogue which is the main cause of SIGTERM being ignored when OBS is streaming.
    if [ -f "$OBS_GLOBAL_INI" ]; then
        OBS_CONFIRM_ORIG=$(grep '^ConfirmOnExit=' "$OBS_GLOBAL_INI" | head -1 | cut -d= -f2-) || true
        sed -i '/^ConfirmOnExit=/d' "$OBS_GLOBAL_INI" 2>/dev/null || true
        sed -i 's/^\[General\]$/[General]\nConfirmOnExit=false/' "$OBS_GLOBAL_INI" 2>/dev/null || true
        OBS_WARN_STOP_STREAM_ORIG=$(grep '^WarnBeforeStoppingStream=' "$OBS_GLOBAL_INI" | head -1 | cut -d= -f2-) || true
        sed -i '/^WarnBeforeStoppingStream=/d' "$OBS_GLOBAL_INI" 2>/dev/null || true
        if grep -q '^\[BasicWindow\]' "$OBS_GLOBAL_INI" 2>/dev/null; then
            sed -i 's/^\[BasicWindow\]$/[BasicWindow]\nWarnBeforeStoppingStream=false/' "$OBS_GLOBAL_INI" 2>/dev/null || true
        else
            printf '\n[BasicWindow]\nWarnBeforeStoppingStream=false\n' >>"$OBS_GLOBAL_INI" 2>/dev/null || true
        fi
    fi

    # Main loop: launch OBS, restart on crash
    while [ "$STOP_REQUESTED" -eq 0 ]; do
        export GSETTINGS_SCHEMA_DIR=/usr/share/glib-2.0/schemas
        # Re-resolve device path in case USB re-enumerated on a different minor number.
        # After a reconnect (SAFE_MODE_OVERRIDE=1) also wait briefly for udev to settle and the v4l2 driver to become responsive before OBS opens the device — this prevents
        # OBS from grabbing the device before it has finished enumerating, which causes it to either select the wrong device or show a connection/initialisation graphic from the capture card.
        if [ "$USE_LOOPBACK" -eq 0 ] && [ -n "${USB_CAPTURE_VIDEO:-}" ]; then
            _newdev=$(readlink -f "${USB_CAPTURE_VIDEO}" 2>/dev/null || true)
            if [ -c "${_newdev:-}" ] && [ "${_newdev}" != "$DEVICE" ]; then
                log_info "Device re-enumerated: $DEVICE -> $_newdev"
                DEVICE="$_newdev"
                local _pixfmt_r
                _pixfmt_r=$(_obs_pixfmt_for_fourcc "${CAP_FMT:-}")
                local _obs_scenes="${HOME}/.config/obs-studio/basic/scenes"
                if command -v jq >/dev/null 2>&1 && [ -d "$_obs_scenes" ]; then
                    for _fp in "$_obs_scenes"/*.json; do
                        [ -f "$_fp" ] || continue
                        jq --arg dev "$DEVICE" --argjson pfmt "$_pixfmt_r" \
                            '.sources |= map(if .id == "v4l2_input" and ((.settings.device_id // "") | startswith("/dev/")) then .settings.device_id = $dev | .settings.pixelformat = $pfmt else . end)' \
                            "$_fp" >"${_fp}.tmp" 2>/dev/null && mv "${_fp}.tmp" "$_fp" || rm -f "${_fp}.tmp"
                    done
                fi
            fi
            # In no-loopback mode, ensure the device is actually v4l2-responsive before OBS starts.
            # Capped at 2 s (4 × 0.5 s) so the total reconnect-to-video budget stays under 5 s.
            if [ "${SAFE_MODE_OVERRIDE:-0}" -eq 1 ] && [ -c "${DEVICE:-}" ]; then
                local _vw=0
                while ! v4l2-ctl -d "$DEVICE" --get-fmt-video &>/dev/null 2>&1 && [ $_vw -lt 4 ]; do
                    sleep 0.5
                    _vw=$((_vw + 1))
                done
                [ $_vw -gt 0 ] && log_info "Device $DEVICE responded after $(echo "scale=1; $_vw * 0.5" | bc)s settle"
            fi
        fi

        # Determine whether to pass --safe-mode to OBS this iteration.
        # SAFE_MODE_OVERRIDE=1 means the wrapper killed OBS intentionally (reconnect / capture-loss);
        # genuine crashes use full safe mode. Reset here (parent shell) so the subshell spawned by the pipeline below inherits the computed value and writes don't need to propagate back.
        local _this_safe_flag="--safe-mode"
        [ "${SAFE_MODE_OVERRIDE:-0}" -eq 1 ] && _this_safe_flag=""
        SAFE_MODE_OVERRIDE=0 # reset before run_obs so sentinel check can re-arm it for the next restart

        # Always clear the OBS crash sentinel before launch so the "Crash Detected" blocking dialogue never appears. OBS 32+ removed --disable-shutdown-check; the only bypass is deleting ~/.config/obs-studio/.sentinel/run_* before startup.
        # Without this, any SIGKILL (including intentional reconnect kills) triggers the modal, blocking the restart indefinitely — and --startstreaming is also ignored in safe mode.
        clear_obs_crash_sentinel

        set +e # Disable exit-on-error for OBS execution
        run_obs "$_this_safe_flag" 2>&1 | tee -a "$LOG_FILE"
        EXIT_CODE=${PIPESTATUS[0]}
        set -e # Re-enable exit-on-error

        log_info "OBS exited with code: $EXIT_CODE"

        # Treat capture-source-loss / reconnect kills (SIGTERM from wrapper) the same as crashes.
        # Also set SAFE_MODE_OVERRIDE so the next launch skips --safe-mode (intentional restarts don't need safe mode; genuine crashes do).
        if [ -f "$CAPTURE_RESTART_SENTINEL" ]; then
            rm -f "$CAPTURE_RESTART_SENTINEL"
            EXIT_CODE=1
            SAFE_MODE_OVERRIDE=1
        fi

        # If the user manually stopped the stream (during or outside a reset cycle), remove
        # --startstreaming from OBS_ARGS so the next restart doesn't re-engage streaming.
        if [ -f "$USER_STOPPED_STREAM_FILE" ]; then
            rm -f "$USER_STOPPED_STREAM_FILE"
            OBS_ARGS="${OBS_ARGS//--startstreaming/}"
            OBS_ARGS="${OBS_ARGS# }" # trim leading space
            WAS_STREAMING=0
            log_info "User stopped stream — removed --startstreaming from restart args"
        fi

        if [ "$EXIT_CODE" -eq 0 ]; then
            log_info "OBS exited normally"
            break
        else
            log_info "Calling handle_obs_exit with exit code: $EXIT_CODE"
            handle_obs_exit "$EXIT_CODE"
            HANDLE_RESULT=$?
            log_info "handle_obs_exit returned: $HANDLE_RESULT"

            if [ $HANDLE_RESULT -ne 0 ]; then
                log_info "Recovery failed, breaking loop"
                break
            else
                log_info "Recovery approved, restarting OBS in loop"
            fi
        fi
    done

    log_info "OBS Safe Launch wrapper exiting"
}

# Cleanup function
cleanup() {
    log_info "Cleaning up..."
    stop_feed
    stop_auto_reconnect
    usb_reauthorize_device
    # Unload all virtual audio modules and revert OBS profile ini
    # Restore ConfirmOnExit and WarnBeforeStoppingStream in global.ini
    if [ -f "$OBS_GLOBAL_INI" ]; then
        if [ -n "$OBS_CONFIRM_ORIG" ]; then
            sed -i "/^\[General\]/,/^\[/{s/^ConfirmOnExit=.*/ConfirmOnExit=${OBS_CONFIRM_ORIG}/}" "$OBS_GLOBAL_INI" 2>/dev/null || true
        else
            sed -i '/^\[General\]/,/^\[/{/^ConfirmOnExit=false$/d}' "$OBS_GLOBAL_INI" 2>/dev/null || true
        fi
        if [ -n "$OBS_WARN_STOP_STREAM_ORIG" ]; then
            sed -i "/^\[BasicWindow\]/,/^\[/{s/^WarnBeforeStoppingStream=.*/WarnBeforeStoppingStream=${OBS_WARN_STOP_STREAM_ORIG}/}" "$OBS_GLOBAL_INI" 2>/dev/null || true
        else
            sed -i '/^\[BasicWindow\]/,/^\[/{/^WarnBeforeStoppingStream=false$/d}' "$OBS_GLOBAL_INI" 2>/dev/null || true
        fi
    fi
    if command -v pactl >/dev/null 2>&1; then
        pactl list modules short 2>/dev/null | awk '/module-virtual-source/ && /capture_card_loop/      {print $1}' | xargs -r -I{} pactl unload-module {} 2>/dev/null || true
        pactl list modules short 2>/dev/null | awk '/module-loopback/       && /capture_card_loop/      {print $1}' | xargs -r -I{} pactl unload-module {} 2>/dev/null || true
        pactl list modules short 2>/dev/null | awk '/module-null-sink/      && /capture_card_loop_sink/ {print $1}' | xargs -r -I{} pactl unload-module {} 2>/dev/null || true
    fi
    local _src="${USB_CAPTURE_AUDIO:-}"
    if [ -n "$_src" ]; then
        local _pname
        _pname=$(awk -F= '/^CurrentProfile=/ {gsub(/[[:space:]]+/,"",$2); print $2; exit}' \
            "${HOME}/.config/obs-studio/global.ini" 2>/dev/null)
        local _ini="${HOME}/.config/obs-studio/basic/profiles/${_pname:-Untitled}/basic.ini"
        [ -f "$_ini" ] && sed -i "s|=capture_card_loop$|=${_src}|g" "$_ini" 2>/dev/null || true
    fi
    # Restart the loopback service if we stopped it for direct-device mode
    if [ "$STOPPED_SERVICE" -eq 1 ]; then
        log_info "Restarting usb-capture-ffmpeg.service..."
        sudo systemctl start usb-capture-ffmpeg.service 2>/dev/null || true
        sudo systemctl start usb-capture-monitor.service 2>/dev/null || true
    fi
    if [ -n "${ISOLATED_CONFIG_DIR:-}" ] && [ -d "$ISOLATED_CONFIG_DIR" ]; then
        rm -rf "$ISOLATED_CONFIG_DIR" || true
    fi
    if [ -n "${NO_V4L2_SHIM_DIR:-}" ] && [ -d "$NO_V4L2_SHIM_DIR" ]; then
        rm -rf "$NO_V4L2_SHIM_DIR" || true
    fi
    rm -f "$PID_FILE" "$STREAM_STATE_FILE" "$AUDIO_ROUTER_PID_FILE" \
        "$CAPTURE_RESTART_SENTINEL" "$USER_STOPPED_STREAM_FILE"
    log_info "Shutdown complete"
}

main "$@"
