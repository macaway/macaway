/*
 * What rdp.c and rdp-input.c share: the server's and the
 * peer's state, and the functions they call in each other.
 */

#ifndef WEASELWAY_RDP_PRIVATE_H
#define WEASELWAY_RDP_PRIVATE_H

#include "rdp.h"
#include "audio.h"
#include "clipboard.h"
#include "input.h"
#include "screens-wayland.h"
#include "wwdisplay.h"

#include <errno.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <gio/gio.h>
#include <glib/gstdio.h>

#include <linux/input-event-codes.h>
#include <linux/vm_sockets.h>


#include <freerdp/freerdp.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/channels/wtsvc.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/input.h>
#include <freerdp/listener.h>
#include <freerdp/locale/keyboard.h>
#include <freerdp/peer.h>
#include <freerdp/server/disp.h>
#include <freerdp/server/rdpei.h>
#include <freerdp/channels/rdpei.h>
#include <freerdp/update.h>
#include <freerdp/version.h>
#include <winpr/input.h>
#include <winpr/synch.h>
#include <winpr/wtsapi.h>

/* The client says right after the channel opens that it takes our frames. One
 * without the channel never does. */
#define CAPS_TIMEOUT_MS 5000
#define DRDYNVC_TIMEOUT_MS 30000
#define DRDYNVC_POLL_MS 10

/* How long the screen gets to take the size the client asked for, before the
 * client is resized to the screen instead. */
#define SIZE_REQUEST_TIMEOUT_MS 3000

/* FreeRDP allocates this inside the peer (ContextSize), so it has to begin
 * with the rdpContext. */
struct peer_context {
    rdpContext rdp_context;

    struct rdp_server *server;
    freerdp_peer *peer;
    HANDLE vcm;
    /* Held around WTSVirtualChannelManagerCheckFileDescriptorEx(), which is
     * what writes queued channel data to the socket. The playback thread
     * calls it too, so that sound does not wait for the main loop. Around the
     * whole drain: the queue is shared by all channels, and two threads
     * taking from it at once could send two chunks of one PDU out of order. */
    GMutex vcm_drain_lock;

    bool activated;
    /* Between our DesktopResize and the client's re-activation its surface
     * is the old size, and nothing may be presented. */
    bool resize_pending;
    /* The client has said that it shows nothing just now: its window is
     * minimised. */
    bool suppressed;
    /* It cannot show our frames; the peer is dropped at the end of
     * the next dispatch. */
    bool failed;

    bool drdynvc_waiting;
    gint64 drdynvc_wait_start;

    /* The client has said that it takes HOST_PRESENT, or until when it has to;
     * 0 for no deadline. */
    bool takes_frames;
    gint64 caps_deadline;
    /* Per output the present it has not acked, 0 for none. */
    uint64_t inflight[RDP_MAX_OUTPUTS];
    uint64_t last_present_id;

    /* MS-RDPEDISP: the client says what size its windows have. */
    DispServerContext *disp;
    /* Weaselway::Display: and what refresh rate their monitors have. */
    HANDLE wwdisplay;
    /* The WWDISPLAY_INHIBIT_* flags the client holds. */
    uint32_t inhibit_sent;
    /* The client draws the cursor where CURSOR_POSITION puts it. */
    bool client_draws_cursor;
    /* rdpsnd and audin; see audio.h. */
    struct audio_out *audio_out;
    struct audio_in *audio_in;

    /* cliprdr; see clipboard.h. */
    struct clipboard *clipboard;

    /* MS-RDPEI: the fingers on the client's touchpad. */
    RdpeiServerContext *rdpei;
    /* When the last touch frame came, while fingers are down; 0 otherwise.
     * Under notes_lock. */
    gint64 touch_last;
    /* Touch frames counted since touch_rate_since, for the debug log of their
     * rate. Only the rdpei thread uses them. */
    gint64 touch_rate_since;
    unsigned touch_rate_frames;
    /* Relative motion or touch input moved the pointer last, not an absolute
     * position: the client is told where it went. Under notes_lock. */
    bool server_moves_pointer;

    /* The disp and rdpei callbacks run on the channels' own reader
     * threads. They only record what happened here, under this lock, and wake
     * the main loop. */
    GMutex notes_lock;
    bool disp_requested;
    struct monitor disp_monitors[RDP_MAX_OUTPUTS];
    int disp_count;
};

/* A descriptor of FreeRDP's that the main loop watches for us. */
struct watch {
    int fd;
    gpointer tag;
    bool peer;
};

struct rdp_source {
    GSource source;
    struct rdp_server *server;
};

struct server_output {
    int screen_width, screen_height;
    bool full_requested;
    /* The refresh rate of the client's monitor; 0 until it says. */
    uint32_t refresh_mhz;
    /* The last PRESENT_TIMING, until it is taken. */
    bool present_timing_pending;
    uint32_t present_timing_frames;
    int32_t present_timing_slack_us;
    /* The last VBLANK_PERIOD, until it is taken. */
    bool vblank_period_pending;
    uint32_t vblank_period_ns;
    /* The last HDR_INFO; all 0, HDR off, until the client sends one. */
    struct hdr_info hdr;
};

struct rdp_server {
    struct rdp_config config;

    freerdp_listener *listener;
    /* The vsock until the listener has taken it, -1 after that. */
    int owned_listen_fd;

    /* One client at a time. */
    struct peer_context *peer;

    /* Our place in the main loop: FreeRDP's descriptors, the deadlines
     * below, and @woken, which the channels' threads set to get it out of
     * poll(). */
    GMainContext *context;
    GSource *source;
    GArray *watches;
    gint64 deadline; /* -1 for none */
    int woken;       /* atomic */

    struct server_output outputs[RDP_MAX_OUTPUTS];

    /* The pointer's image, bottom-up as the wire wants it; NULL for a hidden
     * pointer. Nothing is sent before the first rdp_server_set_pointer(). */
    bool pointer_set;
    uint8_t *pointer;
    int pointer_width, pointer_height;
    int pointer_hot_x, pointer_hot_y;
    /* Where it is on the client's desktop, as last reported, and on which
     * output (-1 before the first report) at which pixel of it. */
    int pointer_x, pointer_y;
    int pointer_output, pointer_local_x, pointer_local_y;

    /* The monitors the client asked for, normalized, and until when the
     * screens may take to get there. */
    struct monitor wanted[RDP_MAX_OUTPUTS];
    int n_wanted;
    gint64 wanted_deadline;
    bool layout_request_pending;

    /* WWDISPLAY_INHIBIT_* flags, for the client to hold. */
    uint32_t inhibit;
};

#define MS(ms) ((gint64)(ms) * G_TIME_SPAN_MILLISECOND)

/* rdp.c */
void wake(struct rdp_server *server);
void request_full(struct rdp_server *server);
void peer_fail(struct peer_context *peer_ctx, const char *reason);
void flush_channels(struct peer_context *peer_ctx);
void current_screens(struct rdp_server *server, struct monitor *screens);
bool compositor_screens(struct rdp_server *server, struct monitor *screens);

/* rdp-input.c: the client's mouse, keyboard and touch, and the pointer it
 * shows. */
void setup_input(rdpInput *input);
void setup_rdpei(struct peer_context *peer_ctx);
gint64 touch_deadline(struct peer_context *peer_ctx);
void peer_send_pointer(struct peer_context *peer_ctx);

/* rdp.c: CURSOR_POSITION with the last reported position, to a client that
 * draws the cursor. */
void peer_send_cursor_position(struct peer_context *peer_ctx, bool frame_follows);

#endif
