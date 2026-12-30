# Start a desktop on wulkan's virtual display. From weaselway's
# bin/ww-start-session.sh, without the parts for WSL and d3d12.
#
# The compositor is an ordinary one on its native backend: it takes the KMS
# node and the input devices from logind. weaselwayd picks the frames up and
# serves them to the viewer on the host.
#
# The native backend wants what a display manager normally provides: a logind
# session on seat0 that owns the devices. So the session runs in a transient
# system unit with a PAM session, not under the user manager, and starting it
# takes sudo.
#
# Usage: ww-start-session [SESSION] [-- arguments]
#        ww-start-session stop
#
#   gnome        the GNOME desktop (gnome-session): the shell plus the services
#                a desktop needs. What to use normally.
#   gnome-shell  only the shell, for debugging it or the compositor.
#   plasma       the Plasma desktop, if the system has it
#   kwin         bare KWin with a terminal in it, for debugging
#   custom       whatever custom-weaselway-session on the PATH starts: any
#                compositor with a KMS backend (sway, weston, Hyprland, ...).
#                A script of your own that ends in `exec <compositor>`.
#
# Without SESSION it is $WEASELWAY_DEFAULT_SESSION, or gnome.

UNIT=weaselway-session

usage() {
    cat >&2 <<USAGE
usage: ww-start-session [gnome|gnome-shell|plasma|kwin|custom] [-- arguments]
       ww-start-session stop
USAGE
    exit 1
}

SESSION="${WEASELWAY_DEFAULT_SESSION:-gnome}"
if [ $# -gt 0 ] && [ "$1" != "--" ]; then
    SESSION="$1"
    shift
fi
[ "${1:-}" = "--" ] && shift

DESKTOP=
case "${SESSION}" in
    stop)
        exec sudo systemctl stop "${UNIT}.service"
        ;;
    gnome)
        COMMAND=(gnome-session "$@")
        DESKTOP=GNOME
        ;;
    gnome-shell)
        COMMAND=(gnome-shell --wayland --display-server "$@")
        DESKTOP=GNOME
        ;;
    plasma)
        COMMAND=(startplasma-wayland "$@")
        DESKTOP=KDE
        ;;
    kwin)
        COMMAND=(kwin_wayland --drm --xwayland "$@" konsole)
        DESKTOP=KDE
        ;;
    custom)
        # It sets XDG_CURRENT_DESKTOP and whatever else its compositor wants.
        COMMAND=(custom-weaselway-session "$@")
        ;;
    *)
        usage
        ;;
esac

# The session of a display that went away can still be stopping.
for _ in $(seq 100); do
    STATE="$(systemctl is-active "${UNIT}.service" || true)"
    [ "${STATE}" = deactivating ] || break
    sleep 0.3
done
if [ "${STATE}" != inactive ] && [ "${STATE}" != failed ]; then
    echo "error: a session is ${STATE} already; stop it with: ww-start-session stop" >&2
    exit 1
fi

CARD="$(echo /sys/devices/platform/wulkan.*/drm/card*)"
if [ ! -d "${CARD}" ]; then
    echo "error: no wulkan display -- is wulkan-host running on the host? (systemctl status wulkand)" >&2
    exit 1
fi
CARD="dev-dri-$(basename "${CARD}").device"

# A compositor leaves its sockets' names in the user manager's environment when
# it goes. The next one is started by the user manager and would take them to
# mean that it is to run nested, in a compositor that is no longer there.
XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR
systemctl --user unset-environment WAYLAND_DISPLAY DISPLAY GNOME_SETUP_DISPLAY \
    XDG_CURRENT_DESKTOP 2>/dev/null || true

# The unit starts with a clean environment, so resolve the command here, where
# PATH is the user's.
if ! command -v "${COMMAND[0]}" > /dev/null; then
    echo "error: ${COMMAND[0]} is not installed" >&2
    if [ "${SESSION}" = custom ]; then
        echo "Put an executable script of that name on the PATH; it starts the compositor, e.g. 'exec sway'." >&2
    fi
    exit 1
fi
COMMAND[0]="$(command -v "${COMMAND[0]}")"

PROPERTIES=(
    --property="User=$(id -un)"
    --property=PAMName=login
    # The session ends with its display.
    --property="BindsTo=${CARD}"
    --property="After=${CARD}"
    # As a display manager would do after a logout.
    --property=Restart=always
    --property=RestartSec=2
    --property=Environment=XDG_SESSION_TYPE=wayland
    --property=Environment=XDG_SESSION_CLASS=user
    --property=Environment=XDG_SEAT=seat0
    --property=Environment=XDG_VTNR=1
    --property=TTYPath=/dev/tty1
    --property=TTYReset=yes
    --property=TTYVHangup=yes
    --property=StandardInput=tty
    --property=StandardOutput=journal
    --property=StandardError=journal
    --property=UtmpIdentifier=tty1
    --property=UtmpMode=user
    # The user manager's bus, which pam_systemd starts with the session, so
    # that services started from the session land on the same one.
    --property="Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=${XDG_RUNTIME_DIR}/bus"
    # As on user@.service, for a bare KWin.
    --property=LimitRTPRIO=1
    --setenv="PATH=${PATH}"
)
if [ -n "${DESKTOP}" ]; then
    PROPERTIES+=(--property="Environment=XDG_CURRENT_DESKTOP=${DESKTOP}")
fi
if [ -n "${XDG_DATA_DIRS:-}" ]; then
    PROPERTIES+=(--setenv="XDG_DATA_DIRS=${XDG_DATA_DIRS}")
fi
# Extra variables for the session, space separated, for debugging:
#   WEASELWAY_SESSION_ENV="QT_LOGGING_RULES=kwin_*.debug=true" ww-start-session kwin
for ASSIGNMENT in ${WEASELWAY_SESSION_ENV:-}; do
    PROPERTIES+=(--property="Environment=${ASSIGNMENT}")
done

# A previous run that failed leaves the unit behind in failed state.
sudo systemctl reset-failed "${UNIT}.service" 2>/dev/null || true

sudo systemd-run --unit="${UNIT}" --collect \
    --quiet --description="Weaselway session (${SESSION})" \
    "${PROPERTIES[@]}" \
    -- "${COMMAND[@]}"

cat <<MSG
The ${SESSION} session starts. Show it on the host with: viewer

Follow the session:   journalctl -fu ${UNIT}
Follow weaselwayd:    journalctl --user -fu weaselwayd
Stop:                 ww-start-session stop
MSG
