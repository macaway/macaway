/*
 * Macaway::Display, the viewer's own channel (mwdisplay in our
 * FreeRDP fork): what RDP has no field for, about each monitor of the client's.
 * Every PDU is UINT16 type, UINT16 monitor, then the body, little endian.
 * The monitor is the index into the client's layout, which is the output of
 * wulkan's display that shows it. Types 5, 6 and 8 are for drivers
 * that have no textures on the host, and unused here.
 *
 *   REFRESH_RATE    UINT32 refresh rate in millihertz
 *   PRESENT_TIMING  UINT32 frame count, INT32 slack in microseconds: how long
 *                   before the monitor's vblank the last frames were ready
 *   VAIL_CAPS       monitor 0, UINT32 MWDISPLAY_VAIL_* flags. Both have to be
 *                   set: the client takes HOST_PRESENT.
 *   VAIL_ACK        UINT64 present id, UINT32 status: the client shows that
 *                   HOST_PRESENT's texture now and reads the one before no
 *                   more, so it may be drawn to. A status other than 0: it
 *                   could not show it.
 *   VBLANK_PERIOD   UINT32 nanoseconds from one vblank of the monitor to the
 *                   next, as the client measured it; 0 when it has no
 *                   measurement it trusts. Sent when that changes.
 *   CURSOR_CAPS     monitor 0, UINT32 MWDISPLAY_CURSOR_* flags:
 *                   MWDISPLAY_CURSOR_DRAWN, the client wants to draw the
 *                   cursor itself, where CURSOR_POSITION puts it
 *   HDR_INFO        UINT32 MWDISPLAY_HDR_* flags, UINT32 SDR white level,
 *                   peak and full-frame peak in nits, UINT32 minimum in
 *                   0.0001 nits, 8 x UINT16 red, green, blue and white x, y
 *                   in 0.00002: the monitor the client's window is
 *                   on. MWDISPLAY_HDR_ON, HDR is on there. Sent when
 *                   the channel opens and on every change.
 *
 * The PDUs the server sends:
 *
 *   INHIBIT         monitor 0, UINT32 MWDISPLAY_INHIBIT_* flags: what the
 *                   session asks the client to hold off, sent on every change
 *   HOST_PRESENT    UINT64 present id, UINT32 id, UINT32 width, height, INT32
 *                   x, y, width, height, UINT32 colorspace, UINT32 EOTF: show
 *                   texture @id of wulkan-host's, of which the part x, y,
 *                   width, height changed; id 0 for a black screen. The
 *                   client asks wulkan-host for the texture (its
 *                   wulkan-surfaces.sock). Colorspace and EOTF say how to
 *                   read its pixels, as WK_GET_FRAME has them (0 and 0 sRGB,
 *                   9 and 2 HDR10, 9 and 0 BT.2020 gamma 2.2). There is one
 *                   in flight at a time per monitor.
 *   CURSOR_CAPS     monitor 0, UINT32 flags: the client's CURSOR_CAPS flags
 *                   the server takes, sent back in answer to them. Only then
 *                   does the client draw the cursor.
 *   CURSOR_POSITION INT32 x, y, UINT32 flags: the pointer, in the monitor's
 *                   pixels, hotspot included, on every move while the client
 *                   draws the cursor. The pointer image's hotspot goes there.
 *                   MWDISPLAY_CURSOR_FRAME_FOLLOWS: the same commit changed
 *                   the picture, and a frame for the monitor is on its way.
 */

#ifndef MACAWAY_MWDISPLAY_H
#define MACAWAY_MWDISPLAY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define MWDISPLAY_DVC_CHANNEL_NAME "Macaway::Display"
#define MWDISPLAY_PDU_REFRESH_RATE 1
#define MWDISPLAY_PDU_PRESENT_TIMING 2
#define MWDISPLAY_PDU_INHIBIT 3
#define MWDISPLAY_PDU_VAIL_CAPS 4
#define MWDISPLAY_PDU_VAIL_ACK 7
#define MWDISPLAY_PDU_VBLANK_PERIOD 9
#define MWDISPLAY_PDU_CURSOR_CAPS 10
#define MWDISPLAY_PDU_CURSOR_POSITION 11
#define MWDISPLAY_PDU_HDR_INFO 12
#define MWDISPLAY_PDU_HOST_PRESENT 13
#define MWDISPLAY_INHIBIT_SYSTEM 1  /* sleep */
#define MWDISPLAY_INHIBIT_DISPLAY 2 /* turning the display off */
#define MWDISPLAY_VAIL_ACTIVE 1
#define MWDISPLAY_VAIL_HOST 2 /* takes HOST_PRESENT */
#define MWDISPLAY_CURSOR_DRAWN 1         /* CURSOR_CAPS */
#define MWDISPLAY_CURSOR_FRAME_FOLLOWS 1 /* CURSOR_POSITION */
#define MWDISPLAY_HDR_ON 1               /* HDR_INFO */
#define MWDISPLAY_MAX_PDU 64

struct mwdisplay_pdu {
    unsigned type;
    unsigned monitor;
    uint32_t refresh_mhz;
    uint32_t frames;
    int32_t slack_us;
    /* VAIL_CAPS */
    uint32_t vail_flags;
    /* VAIL_ACK */
    uint64_t present_id;
    uint32_t status;
    /* VBLANK_PERIOD */
    uint32_t period_ns;
    /* CURSOR_CAPS */
    uint32_t cursor_flags;
    /* HDR_INFO */
    uint32_t hdr_flags;
    uint32_t sdr_white;
    uint32_t max_luminance;
    uint32_t max_full_frame;
    uint32_t min_luminance;
    uint16_t primaries[8];
};

/* False for a PDU that is too short, or a known type of the wrong length. An
 * unknown type parses, with only @type and @monitor set: it is for a newer
 * client, and skipped. */
bool mwdisplay_parse(const uint8_t *data, size_t length, struct mwdisplay_pdu *pdu);

/* The PDUs the server sends, written to @buf: their length. */
size_t mwdisplay_inhibit(uint8_t buf[MWDISPLAY_MAX_PDU], uint32_t flags);
size_t mwdisplay_cursor_caps(uint8_t buf[MWDISPLAY_MAX_PDU], uint32_t flags);
size_t mwdisplay_cursor_position(uint8_t buf[MWDISPLAY_MAX_PDU], unsigned monitor, int32_t x,
                                 int32_t y, uint32_t flags);
size_t mwdisplay_host_present(uint8_t buf[MWDISPLAY_MAX_PDU], unsigned monitor,
                              uint64_t present_id, uint32_t id, uint32_t texture_width,
                              uint32_t texture_height, int32_t x, int32_t y, int32_t width,
                              int32_t height, uint32_t colorspace, uint32_t eotf);

#endif
