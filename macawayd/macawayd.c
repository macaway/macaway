/*
 * macawayd: the userspace half of wulkan's virtual display, from weaselway
 * (https://github.com/weaselway/weaselway), cut down to frames that are
 * textures of wulkan-host's.
 *
 * The compositor scans out to wulkan's KMS node. This waits for its commits
 * and tells the viewer which texture is on the screen (rdp.c); the viewer opens
 * the texture itself, and no pixels are copied. The client's mouse and
 * keyboard come back as uinput devices (input.c). Each of the display's outputs
 * is one monitor of the client's, and is fetched and presented on its own.
 *
 * One thread running a GLib main loop: the DRM node (readable when there is a
 * commit to fetch), the RDP server's source, and the session's clipboard on
 * D-Bus (selection.c).
 */

#define G_LOG_DOMAIN "macawayd"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <unistd.h>

#include <gio/gio.h>
#include <glib-unix.h>

#include <xf86drm.h>
#include <drm_fourcc.h>

#include "inhibit.h"
#include "input.h"
#include "log.h"
#include "pacing.h"
#include "rdp.h"
#include "screens-wayland.h"
#include "selection.h"
#include "wulkan_display.h"

static_assert(WK_MAX_OUTPUTS == RDP_MAX_OUTPUTS, "one output per client monitor");

/* One of the display's outputs, and the client's monitor that shows it. */
struct output {
    struct macawayd *p;
    int index;

    /* What is on the screen, as WK_GET_FRAME last described it. */
    uint64_t seq, primary_seq;
    /* The frame the compositor has last been told we have taken. */
    uint64_t acked_seq;
    bool have_frame;
    /* The id of wulkan-host's texture it is; 0 for a dumb buffer, which the
     * client sees as a black screen. */
    uint32_t host_res;
    int width, height;
    /* How to read its pixels, the connector's "Colorspace" and the EOTF of
     * its HDR metadata: 0 and 0 sRGB, 9 and 2 HDR10. */
    uint32_t colorspace, eotf;

    /* The rate of the mode the output was last given, 0 for the default, and
     * the client's measurements of its monitor's vblank. */
    uint32_t refresh_mhz;
    struct pacing pacing;

    /* The size of the client's screen, see sync_screen_size(). */
    int screen_width, screen_height;

    /* The client has to be sent the screen, of which @pending_rect changed. */
    bool pending;
    struct rdp_rect pending_rect;

    /* The image on the cursor plane, cut down to what is not transparent;
     * NULL pixels while it cannot be read. */
    bool cursor_visible;
    uint64_t cursor_seq;
    uint8_t *cursor_pixels;
    int cursor_width, cursor_height, cursor_hot_x, cursor_hot_y;

    /* Since the last statistics line. */
    unsigned stat_frames;
    uint64_t stat_primary_seq;
};

struct macawayd {
    GMainLoop *loop;
    int exit_status;

    int drm_fd;

    struct rdp_server *rdp;
    struct input *input;
    struct selection *selection;
    struct wayland_screens *screens;
    struct inhibit *inhibit;

    struct output outputs[WK_MAX_OUTPUTS];
    /* A compositor owns the display; one flag for all outputs. */
    bool owned;
    /* The output whose cursor the client's pointer shows; -1 when it was
     * hidden, -2 before anything was sent. */
    int pointer_output;

    unsigned frames;
    gint64 stat_since;
};

/* wulkan's render node. It has virtio_gpu's name, but its own description. */
static bool
open_display(struct macawayd *p, GError **error)
{
    for (int i = 128; i < 128 + 16; i++) {
        g_autofree char *path = g_strdup_printf("/dev/dri/renderD%d", i);
        g_autofd int fd = open(path, O_RDWR | O_CLOEXEC);
        drmVersionPtr version;
        bool wulkan;

        if (fd < 0)
            continue;

        version = drmGetVersion(fd);
        wulkan = version && !strcmp(version->desc, "Venus on wulkan");
        drmFreeVersion(version);
        if (wulkan) {
            g_message("using %s", path);
            p->drm_fd = g_steal_fd(&fd);
            return true;
        }
    }

    g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                        "no wulkan render node, is wulkan-host connected?");
    return false;
}

/* Grow what the client is owed to the bounding box of it and the rect. */
static void
add_damage(struct output *out, int x1, int y1, int x2, int y2)
{
    const struct rdp_rect *old = &out->pending_rect;

    x1 = MAX(x1, 0);
    y1 = MAX(y1, 0);
    x2 = MIN(x2, out->width);
    y2 = MIN(y2, out->height);
    if (x2 <= x1 || y2 <= y1)
        return;

    if (out->pending) {
        x1 = MIN(x1, old->x);
        y1 = MIN(y1, old->y);
        x2 = MAX(x2, old->x + old->width);
        y2 = MAX(y2, old->y + old->height);
    }
    out->pending_rect = (struct rdp_rect){ x1, y1, x2 - x1, y2 - y1 };
    out->pending = true;
}

static void
add_full_damage(struct output *out)
{
    out->pending_rect = (struct rdp_rect){ 0, 0, out->width, out->height };
    out->pending = true;
}

/* The image on the cursor plane, a dumb buffer, tightly packed B G R A. */
static uint8_t *
read_cursor(struct output *out, const struct wk_get_frame *frame)
{
    int width = (int)frame->cursor_width, height = (int)frame->cursor_height;
    size_t row = (size_t)width * 4, size = (size_t)frame->cursor_pitch * (size_t)height;
    g_autofree uint8_t *pixels = g_malloc(row * (size_t)height);
    g_autofree uint8_t *data = g_malloc(size);
    struct wk_read_pixels read = {
        .output = (uint32_t)out->index,
        .plane = WK_PLANE_CURSOR,
        .size = (uint32_t)size,
        .data = (uintptr_t)data,
    };

    /* The plane may have moved on to another buffer since the frame was
     * fetched; the next fetch then says so. */
    if (drmIoctl(out->p->drm_fd, DRM_IOCTL_WK_READ_PIXELS, &read) || (int)read.width != width ||
        (int)read.height != height || read.pitch < row)
        return NULL;
    for (int y = 0; y < height; y++)
        memcpy(pixels + (size_t)y * row, data + (size_t)y * read.pitch, row);
    return g_steal_pointer(&pixels);
}

/*
 * Keep the output's cursor image. A compositor makes the plane's buffer as
 * large as the plane can be (256 square) and draws a much smaller cursor into
 * its corner, so the image is cut down to what is not transparent, with the
 * hotspot kept inside. True if it changed, or was shown or hidden.
 */
static bool
update_cursor(struct output *out, const struct wk_get_frame *frame)
{
    int width = (int)frame->cursor_width, height = (int)frame->cursor_height;
    int hot_x = frame->cursor_hot_x, hot_y = frame->cursor_hot_y;
    int x1, y1, x2, y2;
    g_autofree uint8_t *pixels = NULL;

    if (!(frame->flags & WK_FRAME_CURSOR)) {
        bool changed = out->cursor_visible;

        out->cursor_visible = false;
        g_clear_pointer(&out->cursor_pixels, g_free);
        return changed;
    }
    if (out->cursor_visible && frame->cursor_seq == out->cursor_seq)
        return false;
    out->cursor_visible = true;
    out->cursor_seq = frame->cursor_seq;
    g_clear_pointer(&out->cursor_pixels, g_free);

    pixels = frame->cursor_format == DRM_FORMAT_ARGB8888 ? read_cursor(out, frame) : NULL;
    if (!pixels) {
        g_warning("output %d: cannot read the %dx%d cursor; hiding it", out->index, width,
                  height);
        return true;
    }

    hot_x = CLAMP(hot_x, 0, width - 1);
    hot_y = CLAMP(hot_y, 0, height - 1);
    x1 = hot_x;
    y1 = hot_y;
    x2 = hot_x + 1;
    y2 = hot_y + 1;
    for (int y = 0; y < height; y++) {
        const uint8_t *row = pixels + (size_t)y * (size_t)width * 4;

        for (int x = 0; x < width; x++) {
            if (!row[x * 4 + 3])
                continue;
            x1 = MIN(x1, x);
            x2 = MAX(x2, x + 1);
            y1 = MIN(y1, y);
            y2 = MAX(y2, y + 1);
        }
    }

    out->cursor_width = x2 - x1;
    out->cursor_height = y2 - y1;
    out->cursor_hot_x = hot_x - x1;
    out->cursor_hot_y = hot_y - y1;
    out->cursor_pixels = g_malloc((size_t)out->cursor_width * (size_t)out->cursor_height * 4);
    for (int y = y1; y < y2; y++)
        memcpy(out->cursor_pixels + (size_t)(y - y1) * (size_t)out->cursor_width * 4,
               pixels + ((size_t)y * (size_t)width + (size_t)x1) * 4,
               (size_t)out->cursor_width * 4);

    g_debug("output %d: cursor updated: %dx%d, hotspot %d,%d; kept as %dx%d+%d+%d", out->index,
            width, height, hot_x, hot_y, x2 - x1, y2 - y1, x1, y1);
    return true;
}

/*
 * The cursor planes are the client's to draw: the image of one becomes the
 * client's mouse pointer, and no plane means no pointer. The client moves the
 * pointer itself, except while relative motion or touch input moves it here:
 * the plane's position is then where it has to go
 * (rdp_server_set_pointer_position). A client that draws the cursor itself
 * hears of every move, and draws the image where the plane is.
 *
 * The client has one pointer and the outputs a plane each, which a compositor
 * shows on the output the pointer is on, or on two while it is across their
 * edge. The pointer shows @changed's cursor if it has one, else the one it
 * showed if that is still there, else any.
 */
static void
sync_pointer(struct macawayd *p, int changed, bool image_changed)
{
    const struct output *out;
    int target = -1;

    if (p->outputs[changed].cursor_visible)
        target = changed;
    else if (p->pointer_output >= 0 && p->outputs[p->pointer_output].cursor_visible)
        target = p->pointer_output;
    for (int i = 0; i < WK_MAX_OUTPUTS && target < 0; i++) {
        if (p->outputs[i].cursor_visible)
            target = i;
    }

    if (target == p->pointer_output && !(image_changed && target == changed))
        return;
    p->pointer_output = target;

    if (target < 0) {
        g_debug("cursor hidden");
        rdp_server_set_pointer(p->rdp, NULL, 0, false, 0, 0, 0, 0);
        return;
    }
    /* NULL pixels, a cursor that could not be read, hide it. */
    out = &p->outputs[target];
    rdp_server_set_pointer(p->rdp, out->cursor_pixels, out->cursor_width * 4, out->eotf == 2,
                           out->cursor_width, out->cursor_height, out->cursor_hot_x,
                           out->cursor_hot_y);
}

/*
 * Fetch what WK_GET_FRAME has to say about @out, if anything; it does not
 * wait. False, with @error, if the node is gone.
 */
static bool
fetch_frame(struct output *out, GError **error)
{
    struct macawayd *p = out->p;
    struct wk_get_frame frame = {
        .seq = out->seq,
        .output = (uint32_t)out->index,
        .flags = WK_GET_FRAME_NOWAIT,
    };
    uint32_t host_res;
    bool first, resized, flipped, cursor_changed, tag_changed;

    if (ioctl(p->drm_fd, DRM_IOCTL_WK_GET_FRAME, &frame)) {
        if (errno == EAGAIN || errno == ETIME || errno == EINTR)
            return true;
        g_set_error(error, G_IO_ERROR, g_io_error_from_errno(errno),
                    "WK_GET_FRAME failed: %s", g_strerror(errno));
        return false;
    }
    host_res = frame.flags & WK_FRAME_HOST ? frame.host_res : 0;
    out->seq = frame.seq;

    /* PQ counts only together with BT.2020. Hyprland
     * leaves the HDR metadata of its last HDR mode behind when the output
     * stops offering HDR, and resets only the colorspace; a new session
     * finds the old metadata too. */
    if (frame.eotf == 2 && frame.colorspace != 9)
        frame.eotf = 0;

    /* The compositor switched between SDR and HDR. The driver applies the tag
     * together with a frame, so the frame of this fetch has it. */
    tag_changed = frame.colorspace != out->colorspace || frame.eotf != out->eotf;
    if (tag_changed) {
        g_message("output %d: colorspace %u, EOTF %u", out->index, frame.colorspace, frame.eotf);
        out->colorspace = frame.colorspace;
        out->eotf = frame.eotf;
    }

    /* The cursor image is converted for the tag, see rdp_server_set_pointer. */
    cursor_changed = update_cursor(out, &frame) || (tag_changed && out->cursor_visible);
    sync_pointer(p, out->index, cursor_changed);
    if ((frame.flags & WK_FRAME_CURSOR) && out->index == p->pointer_output) {
        /* Damage on the screen means a frame goes out for this commit. */
        bool frame_follows = (frame.flags & WK_FRAME_PRIMARY) &&
                             (frame.flags & WK_FRAME_OWNED) &&
                             (!out->have_frame || (frame.primary_seq != out->primary_seq &&
                                                   (frame.num_damage > 0 ||
                                                    (frame.flags & WK_FRAME_DAMAGE_FULL))));

        rdp_server_set_pointer_position(p->rdp, out->index, frame.cursor_x + frame.cursor_hot_x,
                                        frame.cursor_y + frame.cursor_hot_y, frame_follows);
    }

    /* A compositor leaves its last frames up when it goes away. Every output
     * hears of it; the first one that does acts for all. */
    if (!!(frame.flags & WK_FRAME_OWNED) != p->owned) {
        p->owned = !p->owned;
        g_message(p->owned ? "a compositor took over the display"
                           : "no compositor owns the display any more");
        /* What one left on the screens is nobody's; they turn black. */
        for (int i = 0; i < WK_MAX_OUTPUTS; i++)
            add_full_damage(&p->outputs[i]);
    }

    if (!(frame.flags & WK_FRAME_PRIMARY)) {
        if (out->have_frame) {
            g_message("output %d: the compositor turned it off", out->index);
            add_full_damage(out);
        }
        out->have_frame = false;
        return true;
    }

    first = !out->have_frame;
    resized = (int)frame.width != out->width || (int)frame.height != out->height;
    flipped = out->host_res != host_res;
    out->have_frame = true;
    out->width = (int)frame.width;
    out->height = (int)frame.height;
    out->host_res = host_res;
    if (!host_res)
        g_warning_once("a compositor renders without the GPU; its screen stays black");

    /* Every pixel is another, or reads differently now. */
    if (first || resized || tag_changed) {
        out->pending = false;
        add_full_damage(out);
    } else if (host_res && frame.primary_seq != out->primary_seq) {
        if (frame.flags & WK_FRAME_DAMAGE_FULL)
            add_full_damage(out);
        for (unsigned i = 0; i < frame.num_damage && i < WK_MAX_DAMAGE_RECTS; i++)
            add_damage(out, frame.damage[i].x1, frame.damage[i].y1, frame.damage[i].x2,
                       frame.damage[i].y2);
    }
    /* A compositor that flips to another buffer without damage still wants the
     * one before back, so the client has to move on too. */
    if (flipped && !out->pending)
        add_damage(out, 0, 0, 1, 1);
    out->primary_seq = frame.primary_seq;
    return true;
}

static bool
fetch_frames(struct macawayd *p, GError **error)
{
    for (int i = 0; i < WK_MAX_OUTPUTS; i++) {
        if (!fetch_frame(&p->outputs[i], error))
            return false;
    }
    return true;
}

/*
 * Tell the compositor that the frame on screen has been taken, which is what
 * lets its page flip complete and the next frame start (see WK_ACK_FRAME).
 * The client reads the texture before until it shows this one, so only a frame
 * it has answered is acked, and a compositor faster than that waits. Not
 * withheld for a client that is still connecting: there is nothing to keep
 * pace with.
 */
static void
ack_frame(struct output *out)
{
    struct macawayd *p = out->p;
    enum rdp_state state = rdp_server_state(p->rdp, out->index);
    struct wk_ack_frame ack = {
        .primary_seq = out->primary_seq,
        .output = (uint32_t)out->index,
    };

    if (!out->have_frame || out->acked_seq >= ack.primary_seq)
        return;
    if (out->host_res && (state == RDP_BUSY || (state == RDP_READY && out->pending)))
        return;

    if (drmIoctl(p->drm_fd, DRM_IOCTL_WK_ACK_FRAME, &ack))
        g_warning("output %d: WK_ACK_FRAME failed: %s", out->index, g_strerror(errno));
    out->acked_seq = ack.primary_seq;
}

/* The client's windows have sizes and places, and their monitors refresh
 * rates; ask for one screen of each. The compositor switches to the new
 * modes, and the frames that follow have those sizes. The outputs past the
 * client's last monitor are unplugged.
 *
 * Each output's EDID offers HDR while the client's monitor has it on. The same
 * mode and EDID again is no change to the driver. */
static void
apply_layout_request(struct macawayd *p)
{
    struct monitor monitors[RDP_MAX_OUTPUTS];
    int count;

    if (!rdp_server_take_layout_request(p->rdp, monitors, &count))
        return;

    for (int i = 0; i < WK_MAX_OUTPUTS; i++) {
        struct wk_set_mode mode = { .output = (uint32_t)i };
        uint8_t edid[EDID_MAX_SIZE];

        if (i < count) {
            const struct monitor *m = &monitors[i];
            struct hdr_info hdr;
            bool hdr_on = rdp_server_hdr_info(p->rdp, i, &hdr);

            mode.flags = WK_MODE_CONNECTED;
            mode.width = (uint32_t)m->width;
            mode.height = (uint32_t)m->height;
            /* 0 until the client says, which is the driver's default. */
            mode.refresh_mhz = m->refresh_mhz;
            mode.x = (uint32_t)m->x;
            mode.y = (uint32_t)m->y;
            mode.width_mm = m->width_mm;
            mode.height_mm = m->height_mm;
            mode.edid_size = (uint32_t)edid_build(edid, i, hdr_on ? &hdr : NULL);
            mode.edid = (uintptr_t)edid;
        }
        if (drmIoctl(p->drm_fd, DRM_IOCTL_WK_SET_MODE, &mode)) {
            g_warning("output %d: cannot set a %ux%u+%u+%u mode at %u mHz: %s", i, mode.width,
                      mode.height, mode.x, mode.y, mode.refresh_mhz, g_strerror(errno));
            continue;
        }
        p->outputs[i].refresh_mhz = mode.refresh_mhz;
    }
}

/* Line the compositor's frames up with the client's monitor; see pacing.h. */
static void
apply_present_timing(struct output *out)
{
    struct wk_shift_vblank shift = { .output = (uint32_t)out->index };
    uint32_t frames, period_ns;
    int32_t slack_us;
    int64_t shift_ns;

    if (rdp_server_take_vblank_period(out->p->rdp, out->index, &period_ns)) {
        g_debug("output %d: the client's vblank period is %u ns", out->index, period_ns);
        pacing_report_period(&out->pacing, period_ns);
    }
    if (!rdp_server_take_present_timing(out->p->rdp, out->index, &frames, &slack_us))
        return;
    if (!pacing_step(&out->pacing, out->refresh_mhz, slack_us, true, &shift_ns,
                     &period_ns))
        return;

    g_debug("output %d: frames ready %d us before the client's vblank (%u frames), shifting "
            "ours by %" G_GINT64_FORMAT " us, period %u ns",
            out->index, slack_us, frames, (gint64)shift_ns / 1000, period_ns);
    shift.shift_ns = shift_ns;
    shift.period_ns = period_ns;
    if (!drmIoctl(out->p->drm_fd, DRM_IOCTL_WK_SHIFT_VBLANK, &shift))
        return;
    g_debug("cannot shift the vblank: %s", g_strerror(errno));
    /* The driver's mode has another rate than we know of. */
    if (period_ns) {
        shift.period_ns = 0;
        out->pacing.period_ns = 0;
        if (drmIoctl(out->p->drm_fd, DRM_IOCTL_WK_SHIFT_VBLANK, &shift))
            g_debug("cannot shift the vblank: %s", g_strerror(errno));
    }
}

/* The size of the client's screen: the compositor's, or without a frame the
 * window the client asked for. */
static void
sync_screen_size(struct output *out)
{
    struct macawayd *p = out->p;
    int width = 0, height = 0;

    if (p->owned && out->have_frame) {
        width = out->width;
        height = out->height;
    } else if (!rdp_server_client_size(p->rdp, out->index, &width, &height)) {
        width = height = 0;
    }
    if (width == out->screen_width && height == out->screen_height)
        return;

    out->screen_width = width;
    out->screen_height = height;
    add_full_damage(out);
    rdp_server_set_screen_size(p->rdp, out->index, width, height);
}

/* Show the client the texture on the screen, or black without one, if there is
 * something new and the client can take it. */
static void
try_present(struct output *out)
{
    struct macawayd *p = out->p;
    enum rdp_state state = rdp_server_state(p->rdp, out->index);
    bool on = p->owned && out->have_frame;
    uint32_t id = on ? out->host_res : 0;

    if (rdp_server_take_full_request(p->rdp, out->index))
        add_full_damage(out);
    if (!out->pending)
        return;

    /* Nobody to show it to. A client that connects gets the whole screen. */
    if (state == RDP_NO_CLIENT) {
        out->pending = false;
        return;
    }
    if (state != RDP_READY)
        return;

    if (!rdp_server_present(p->rdp, out->index, id, out->screen_width, out->screen_height,
                            &out->pending_rect, on ? out->colorspace : 0, on ? out->eotf : 0))
        return;
    out->pending = false;
    p->frames++;
    out->stat_frames++;
}

/* What every source of the main loop ends with: something changed, so see
 * what can be done about the screens now. */
static void
pump(struct macawayd *p)
{
    apply_layout_request(p);
    /* All sizes first: the client's state depends on every screen's. */
    for (int i = 0; i < WK_MAX_OUTPUTS; i++)
        sync_screen_size(&p->outputs[i]);

    for (int i = 0; i < WK_MAX_OUTPUTS; i++) {
        struct output *out = &p->outputs[i];

        apply_present_timing(out);
        ack_frame(out);
        try_present(out);
    }
}

static void
fail(struct macawayd *p, const GError *error)
{
    g_warning("%s", error->message);
    p->exit_status = EXIT_FAILURE;
    g_main_loop_quit(p->loop);
}

static gboolean
on_drm_ready(gint fd, GIOCondition condition, gpointer data)
{
    struct macawayd *p = data;
    g_autoptr(GError) error = NULL;

    if (condition & (G_IO_ERR | G_IO_HUP | G_IO_NVAL)) {
        g_set_error_literal(&error, G_IO_ERROR, G_IO_ERROR_CLOSED, "the wulkan node went away");
        fail(p, error);
        return G_SOURCE_REMOVE;
    }
    if (!fetch_frames(p, &error)) {
        fail(p, error);
        return G_SOURCE_REMOVE;
    }

    pump(p);
    return G_SOURCE_CONTINUE;
}

static void
on_rdp_changed(void *data)
{
    pump(data);
}

static void
on_inhibit_changed(void *data, uint32_t flags)
{
    struct macawayd *p = data;

    rdp_server_set_inhibit(p->rdp, flags);
}

static gboolean
on_stats(gpointer data)
{
    struct macawayd *p = data;
    gint64 now = g_get_monotonic_time();

    for (int i = 0; i < WK_MAX_OUTPUTS; i++) {
        struct output *out = &p->outputs[i];

        /* With the compositor held to our pace the two counts match; more
         * commits than frames means frames were merged. */
        if (out->stat_frames)
            g_debug("output %d: %u frame(s) for %" G_GUINT64_FORMAT " commit(s) in %.1f s", i,
                    out->stat_frames, out->primary_seq - out->stat_primary_seq,
                    (double)(now - p->stat_since) / G_TIME_SPAN_SECOND);
        out->stat_frames = 0;
        out->stat_primary_seq = out->primary_seq;
    }
    p->stat_since = now;
    return G_SOURCE_CONTINUE;
}

static gboolean
on_signal(gpointer data)
{
    struct macawayd *p = data;

    g_main_loop_quit(p->loop);
    return G_SOURCE_CONTINUE;
}

int
main(int argc, char **argv)
{
    struct macawayd p = { .drm_fd = -1, .pointer_output = -2 };
    struct rdp_config rdp_config = {
        .vsock_port = 3389,
        .changed = on_rdp_changed,
        .changed_data = &p,
    };
    gboolean no_input = FALSE, no_clipboard = FALSE, verbose = FALSE;
    gboolean no_sound = FALSE, no_microphone = FALSE;
    const GOptionEntry entries[] = {
        { "port", 0, 0, G_OPTION_ARG_INT, &rdp_config.vsock_port,
          "The vsock port the RDP server listens on (default 3389)",
          "N" },
        { "tcp", 0, 0, G_OPTION_ARG_INT, &rdp_config.tcp_port,
          "Listen on 127.0.0.1:N instead of the vsock (debugging)", "N" },
        { "no-input", 0, 0, G_OPTION_ARG_NONE, &no_input,
          "Create no uinput devices: no input from the client", NULL },
        { "no-clipboard", 0, 0, G_OPTION_ARG_NONE, &no_clipboard,
          "Leave the session's clipboard and the client's apart", NULL },
        { "no-sound", 0, 0, G_OPTION_ARG_NONE, &no_sound,
          "Do not play the session's sound on the client", NULL },
        { "no-microphone", 0, 0, G_OPTION_ARG_NONE, &no_microphone,
          "Create no microphone for the client's", NULL },
        { "verbose", 0, 0, G_OPTION_ARG_NONE, &verbose, "A line for every frame", NULL },
        G_OPTION_ENTRY_NULL,
    };
    g_autoptr(GOptionContext) options = g_option_context_new(NULL);

    /* GVfs would open GLib's shared session bus connection, which raises
     * SIGTERM when the bus stops at logout. macawayd only watches local
     * files. */
    g_setenv("GIO_USE_VFS", "local", TRUE);
    g_autoptr(GError) error = NULL;

    for (int i = 0; i < WK_MAX_OUTPUTS; i++)
        p.outputs[i] = (struct output){ .p = &p, .index = i };

    g_option_context_set_summary(options, "The userspace half of wulkan's virtual display.");
    g_option_context_add_main_entries(options, entries, NULL);
    if (!g_option_context_parse(options, &argc, &argv, &error)) {
        g_printerr("%s\n", error->message);
        return 2;
    }
    if (argc > 1 || rdp_config.vsock_port <= 0 || rdp_config.tcp_port < 0 ||
        rdp_config.tcp_port > 65535) {
        g_autofree char *help = g_option_context_get_help(options, TRUE, NULL);

        g_printerr("%s", help);
        return 2;
    }

    rdp_config.no_sound = no_sound;
    rdp_config.no_microphone = no_microphone;
    rdp_config.verbose = verbose;
    log_init(verbose);

    /* A client that goes away mid-write must not take macawayd with it. */
    signal(SIGPIPE, SIG_IGN);

    /* Before any thread starts, so all inherit it. LimitNICE on user@.service
     * allows it; without it macawayd runs at the normal priority. */
    if (setpriority(PRIO_PROCESS, 0, -11) < 0)
        g_message("running at the normal priority: %s", g_strerror(errno));

    if (!open_display(&p, &error)) {
        g_warning("%s", error->message);
        return EXIT_FAILURE;
    }

    if (!no_input) {
        p.input = input_new();
        p.screens = wayland_screens_new();
    }
    if (!no_clipboard)
        p.selection = selection_new();

    rdp_config.input = p.input;
    rdp_config.selection = p.selection;
    rdp_config.screens = p.screens;
    p.rdp = rdp_server_new(&rdp_config, &error);
    if (!p.rdp) {
        g_warning("%s", error->message);
        return EXIT_FAILURE;
    }
    p.inhibit = inhibit_new(on_inhibit_changed, &p);

    /* The first call for an output is what makes the node poll readable for
     * it from then on. It returns a frame if a compositor is already up. */
    if (!fetch_frames(&p, &error)) {
        g_warning("%s", error->message);
        return EXIT_FAILURE;
    }
    if (!p.outputs[0].have_frame)
        g_message("waiting for the compositor's first commit");
    p.stat_since = g_get_monotonic_time();
    for (int i = 0; i < WK_MAX_OUTPUTS; i++)
        p.outputs[i].stat_primary_seq = p.outputs[i].primary_seq;

    p.loop = g_main_loop_new(NULL, FALSE);
    g_unix_fd_add(p.drm_fd, G_IO_IN, on_drm_ready, &p);
    g_unix_signal_add(SIGINT, on_signal, &p);
    g_unix_signal_add(SIGTERM, on_signal, &p);
    g_timeout_add_seconds(5, on_stats, &p);
    pump(&p);

    g_main_loop_run(p.loop);

    inhibit_free(p.inhibit);
    rdp_server_free(p.rdp);
    selection_free(p.selection);
    wayland_screens_free(p.screens);
    input_free(p.input);
    for (int i = 0; i < WK_MAX_OUTPUTS; i++)
        g_free(p.outputs[i].cursor_pixels);
    g_main_loop_unref(p.loop);
    g_message("%u frame(s)", p.frames);
    return p.exit_status;
}
