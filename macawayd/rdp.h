/*
 * macawayd's RDP side: a FreeRDP 3 server on a vsock that hands the client
 * the screens, and puts the client's mouse and keyboard on the uinput devices.
 * A frame is the number of a texture of wulkan-host's, which the client opens
 * itself; no pixels pass through here.
 *
 * Every monitor of the client's is an output: output i shows monitor i of the
 * client's layout, in a window of its own.
 *
 * Ported from mutter's src/backends/rdp/meta-rdp-server.c. The server is a
 * source of the main context it was created under, and everything here runs
 * on that context's thread, except the channels' own reader threads, which
 * only leave notes for it.
 */

#ifndef MACAWAY_RDP_H
#define MACAWAY_RDP_H

#include <stdbool.h>
#include <stdint.h>

#include <glib.h>

#include "edid.h"
#include "layout.h"

#define RDP_MAX_OUTPUTS LAYOUT_MAX_MONITORS

struct input;
struct rdp_server;
struct selection;
struct wayland_screens;

struct rdp_config {
    /* The vsock port to listen on. */
    int vsock_port;
    /* For debugging without a vsock: listen on 127.0.0.1:tcp_port instead.
     * There is no authentication on either. */
    int tcp_port;
    /* Where the client's input goes; NULL for none. */
    struct input *input;
    /* The session's clipboard, which the client's is kept in step with; NULL
     * for none. */
    struct selection *selection;
    /* Where the compositor put the outputs, which the pointer is mapped onto;
     * NULL, or while it has not said, the client's layout is used. */
    struct wayland_screens *screens;
    /* Neither the session's sound nor the client's microphone. */
    bool no_audio;
    bool verbose;
    /* Called whenever the server has dispatched: the client's state, the
     * size it wants, or whether it wants the whole screen may be another. */
    void (*changed)(void *data);
    void *changed_data;
};

struct rdp_rect {
    int x, y, width, height;
};

enum rdp_state {
    /* Nobody to present to: no client, one whose window is minimised, or one
     * with fewer monitors than the output's number. Damage need not be kept;
     * whoever looks next asks for the whole screen. */
    RDP_NO_CLIENT,
    /* A client is there but not ready for frames yet: still connecting, or
     * being resized. Damage has to be kept. */
    RDP_CONNECTING,
    /* The client has not answered the last frame yet, and may still read the
     * texture before it. Damage has to be kept, and the compositor should
     * wait. */
    RDP_BUSY,
    RDP_READY,
};

/* Starts listening, on the thread-default main context. */
struct rdp_server *rdp_server_new(const struct rdp_config *config, GError **error);
void rdp_server_free(struct rdp_server *server);

/* The size of the screen @output is presenting; 0x0 while there is none. */
void rdp_server_set_screen_size(struct rdp_server *server, int output, int width, int height);

/* True, once, when the client wants other screens: the monitors it connected
 * with, or the ones its windows were resized to. @monitors[i] is what output
 * i should be, positioned so the layout starts at 0,0. The screens are given
 * a few seconds to follow; a client whose desktop still differs from them
 * after that is resized to them instead. Also true when only the refresh rate
 * of a monitor changed; a monitor's refresh_mhz is 0 until the client has
 * said. */
bool rdp_server_take_layout_request(struct rdp_server *server,
                                    struct monitor monitors[RDP_MAX_OUTPUTS], int *count);

/* True, once, when the client has said where the last @frames frames of
 * @output were ready relative to its monitor's vblank: @slack_us before it,
 * the 10th percentile. */
bool rdp_server_take_present_timing(struct rdp_server *server, int output, uint32_t *frames,
                                    int32_t *slack_us);

/* True, once, when the client has measured @output's monitor's vblank period
 * anew: @period_ns, or 0 when it has no measurement it trusts. */
bool rdp_server_take_vblank_period(struct rdp_server *server, int output, uint32_t *period_ns);

/* What the client reports for the monitor of @output; false and all 0 while
 * HDR is off there or the client has not said. A layout request follows
 * when HDR turns on or off, or the colours change. */
bool rdp_server_hdr_info(struct rdp_server *server, int output, struct hdr_info *info);

/* The size the connected client wants @output's screen to have; false while
 * there is no client yet, or it has no such monitor. For a screen the
 * compositor does not give a size to. */
bool rdp_server_client_size(struct rdp_server *server, int output, int *width, int *height);

enum rdp_state rdp_server_state(struct rdp_server *server, int output);

/* True, once, when the client needs the whole of @output's screen rather than
 * the damage: it has just connected, come back from a resize, or shows its
 * windows again. */
bool rdp_server_take_full_request(struct rdp_server *server, int output);

/* What the session asks the client to hold off, WWDISPLAY_INHIBIT_* flags. The
 * client gets them when it connects and on every change, and holds them for
 * as long as it is connected. */
void rdp_server_set_inhibit(struct rdp_server *server, uint32_t flags);

/*
 * What the client's mouse pointer looks like: @width x @height pixels, B G R A
 * premultiplied, top row first, @stride bytes a row, with the hotspot inside.
 * NULL @pixels hides it. The client draws it at its own mouse position, so
 * moves need nothing from here. One for all outputs. Kept for a client that
 * connects later. @pq: the pixels are PQ with BT.2020 primaries, from an
 * output in HDR mode; the client takes sRGB, so they are converted.
 */
void rdp_server_set_pointer(struct rdp_server *server, const uint8_t *pixels, int stride, bool pq,
                            int width, int height, int hot_x, int hot_y);

/*
 * Where the pointer is: @x, @y on output @output. Passed on to the client
 * while relative motion or touch input moves the pointer, rather than the
 * client's absolute positions; a client that grabbed the mouse holds its cursor
 * there. A client that draws the cursor itself gets every move, with
 * @frame_follows set when the same commit changed the output's picture.
 */
void rdp_server_set_pointer_position(struct rdp_server *server, int output, int x, int y,
                                     bool frame_follows);

/*
 * Shows texture @id of wulkan-host's on @output, @width x @height pixels, of
 * which @rect changed; 0 for a black screen. @colorspace and @eotf are the
 * frame's colour tag, as WK_GET_FRAME has it. Only in state RDP_READY; until
 * the client has answered, the state is RDP_BUSY, and the client may still
 * read the texture it showed before.
 */
bool rdp_server_present(struct rdp_server *server, int output, uint32_t id, int width, int height,
                        const struct rdp_rect *rect, uint32_t colorspace, uint32_t eotf);

#endif
