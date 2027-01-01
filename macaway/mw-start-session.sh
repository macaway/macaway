# Start a desktop on wulkan's virtual display. Based on weaselway's
# bin/ww-start-session.sh, without the parts for WSL and d3d12.
#
# The compositor is an ordinary one on its native backend: it takes the KMS
# node and the input devices from logind. macawayd picks the frames up and
# serves them to the viewer on the host.
#
# The native backend wants what a display manager normally provides: a logind
# session on seat0 that owns the devices. So the session is the system unit
# macaway-session with a PAM session, see module.nix. The unit runs this script
# again, as `mw-start-session run`.
#
# Usage: mw-start-session [SESSION] [-- arguments]
#        mw-start-session stop
#
#   gnome        the GNOME desktop (gnome-session): the shell plus the services
#                a desktop needs. What to use normally.
#   gnome-shell  only the shell, for debugging it or the compositor.
#   plasma       the Plasma desktop, if the system has it
#   kwin         bare KWin with a terminal in it, for debugging
#   custom       whatever custom-macaway-session on the PATH starts: any
#                compositor with a KMS backend (sway, weston, Hyprland, ...).
#                A script of your own that ends in `exec <compositor>`.
#
# Without SESSION it is $MACAWAY_DEFAULT_SESSION, or gnome. While the
# user stays logged in, a display that comes back gets the last choice again.

UNIT=macaway-session.service
XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR
CHOICE="${XDG_RUNTIME_DIR}/macaway-session" # MACAWAY_SESSION_ENV and the arguments

usage() {
    cat >&2 <<USAGE
usage: mw-start-session [gnome|gnome-shell|plasma|kwin|custom] [-- arguments]
       mw-start-session stop
USAGE
    exit 1
}

RUN=
if [ "${1:-}" = run ]; then
    RUN=1
    shift
    if [ -e "${CHOICE}" ]; then
        mapfile -d '' -t ARGUMENTS < "${CHOICE}"
        MACAWAY_SESSION_ENV="${ARGUMENTS[0]}"
        set -- "${ARGUMENTS[@]:1}"
    fi
fi
ARGUMENTS=("$@")

SESSION="${MACAWAY_DEFAULT_SESSION:-gnome}"
if [ $# -gt 0 ] && [ "$1" != "--" ]; then
    SESSION="$1"
    shift
fi
[ "${1:-}" = "--" ] && shift

DESKTOP=
case "${SESSION}" in
    stop)
        exec systemctl stop "${UNIT}"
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
        COMMAND=(custom-macaway-session "$@")
        ;;
    *)
        usage
        ;;
esac

if ! command -v "${COMMAND[0]}" > /dev/null; then
    echo "error: ${COMMAND[0]} is not installed" >&2
    if [ "${SESSION}" = custom ]; then
        echo "Put an executable script of that name on the PATH; it starts the compositor, e.g. 'exec sway'." >&2
    fi
    exit 1
fi

if [ -n "${RUN}" ]; then
    # A compositor leaves its sockets' names in the user manager's environment
    # when it goes. The next one is started by the user manager and would take
    # them to mean that it is to run nested, in a compositor that is no longer
    # there.
    systemctl --user unset-environment WAYLAND_DISPLAY DISPLAY GNOME_SETUP_DISPLAY \
        XDG_CURRENT_DESKTOP 2>/dev/null || true
    # The user manager's bus, which pam_systemd starts with the session, so
    # that services started from the session land on the same one.
    export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
    if [ -n "${DESKTOP}" ]; then
        export XDG_CURRENT_DESKTOP="${DESKTOP}"
    fi
    # Extra variables for the session, space separated, for debugging:
    #   MACAWAY_SESSION_ENV="QT_LOGGING_RULES=kwin_*.debug=true" mw-start-session kwin
    for ASSIGNMENT in ${MACAWAY_SESSION_ENV:-}; do
        export "${ASSIGNMENT?}"
    done
    exec "${COMMAND[@]}"
fi

STATE="$(systemctl is-active "${UNIT}" || true)"
if [ "${STATE}" = active ] || [ "${STATE}" = activating ]; then
    echo "error: a session is ${STATE} already; stop it with: mw-start-session stop" >&2
    exit 1
fi
if ! systemctl --quiet is-active dev-macaway.device; then
    echo "error: no wulkan display -- is wulkan-host running on the host? (systemctl status wulkand)" >&2
    exit 1
fi

printf '%s\0' "${MACAWAY_SESSION_ENV:-}" "${ARGUMENTS[@]}" > "${CHOICE}"
systemctl start "${UNIT}"

cat <<MSG
The ${SESSION} session starts. Show it on the host with: macaway-viewer DIRECTORY_OF_THE_VM

Follow the session:   journalctl -fu ${UNIT}
Follow macawayd:    journalctl --user -fu macawayd
Stop:                 mw-start-session stop
MSG
