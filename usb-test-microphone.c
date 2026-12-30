// A stand-in for libusb with one device, a USB microphone (48 kHz, mono, 16 bit)
// that records a sawtooth: each sample is one more than the last. It tests
// vm-usb and the guest's drivers without hardware, see test.sh.
#include <libusb.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define PACKET 96 // 1 ms of sound

static const unsigned char device_bytes[] = {18, 1, 0x10, 0x01, 0, 0, 0, 64, 0x09, 0x12, 0x01, 0x00, 0, 1, 0, 1, 0, 1};
static const unsigned char config_bytes[] = {
    9, 2, 100, 0, 2, 1, 0, 0x80, 50,
    // Interface 0, audio control: microphone (1) -> USB stream (2)
    9, 4, 0, 0, 0, 1, 1, 0, 0,
    9, 0x24, 1, 0x00, 0x01, 30, 0, 1, 1,
    12, 0x24, 2, 1, 0x01, 0x02, 0, 1, 0, 0, 0, 0,
    9, 0x24, 3, 2, 0x01, 0x01, 0, 1, 0,
    // Interface 1, audio stream: off, or with the endpoint
    9, 4, 1, 0, 0, 1, 2, 0, 0,
    9, 4, 1, 1, 1, 1, 2, 0, 0,
    7, 0x24, 1, 2, 1, 1, 0,
    11, 0x24, 2, 1, 1, 2, 16, 1, 0x80, 0xbb, 0x00,
    9, 5, 0x81, 5, PACKET, 0, 1, 0, 0,
    7, 0x25, 1, 0, 0, 0, 0,
};
_Static_assert(sizeof(config_bytes) == 100, "wTotalLength");
static const unsigned char string_bytes[2][18] = {
    {4, 3, 0x09, 0x04},
    {18, 3, 'T', 0, 'e', 0, 's', 0, 't', 0, ' ', 0, 'm', 0, 'i', 0, 'c', 0},
};

static const struct libusb_endpoint_descriptor endpoint = {
    .bLength = 9, .bDescriptorType = 5, .bEndpointAddress = 0x81, .bmAttributes = 5, .wMaxPacketSize = PACKET, .bInterval = 1};
static const struct libusb_interface_descriptor control[] = {{.bInterfaceNumber = 0}};
static const struct libusb_interface_descriptor stream[] = {
    {.bInterfaceNumber = 1}, {.bInterfaceNumber = 1, .bAlternateSetting = 1, .bNumEndpoints = 1, .endpoint = &endpoint}};
static const struct libusb_interface interfaces[] = {{control, 1}, {stream, 2}};
static struct libusb_config_descriptor config = {.bNumInterfaces = 2, .bConfigurationValue = 1, .interface = interfaces};

struct item {
    struct item *next;
    int cancelled;
    struct libusb_transfer transfer; // ends with a flexible array
};
static struct item *queue;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int streaming;
static int16_t sample;

#define ITEM(t) ((struct item *)((char *)(t) - offsetof(struct item, transfer)))
#define HANDLE ((libusb_device_handle *)&config)
#define DEVICE ((libusb_device *)&config)

struct libusb_transfer *libusb_alloc_transfer(int packets) {
    return &((struct item *)calloc(1, sizeof(struct item) + packets * sizeof(struct libusb_iso_packet_descriptor)))->transfer;
}
void libusb_free_transfer(struct libusb_transfer *t) {
    free(t->buffer);
    free(ITEM(t));
}

int libusb_submit_transfer(struct libusb_transfer *t) {
    if (t->type == LIBUSB_TRANSFER_TYPE_ISOCHRONOUS && !streaming) return LIBUSB_ERROR_NOT_FOUND;
    // As libusb on macOS.
    if (t->type == LIBUSB_TRANSFER_TYPE_CONTROL && t->endpoint) return LIBUSB_ERROR_NOT_FOUND;
    pthread_mutex_lock(&lock);
    struct item **p = &queue;
    while (*p) p = &(*p)->next;
    *p = ITEM(t);
    pthread_mutex_unlock(&lock);
    return 0;
}
int libusb_cancel_transfer(struct libusb_transfer *t) {
    ITEM(t)->cancelled = 1;
    return 0;
}

static void answer_control(struct libusb_transfer *t) {
    const unsigned char *setup = t->buffer, *data = NULL;
    int length = setup[6] | setup[7] << 8, size = 0;
    if (setup[0] == 0x80 && setup[1] == LIBUSB_REQUEST_GET_DESCRIPTOR) {
        if (setup[3] == 1) data = device_bytes, size = sizeof(device_bytes);
        if (setup[3] == 2) data = config_bytes, size = sizeof(config_bytes);
        if (setup[3] == 3 && setup[2] < 2) data = string_bytes[setup[2]], size = data[0];
    }
    if (!data) {
        t->status = LIBUSB_TRANSFER_STALL;
        return;
    }
    t->actual_length = size < length ? size : length;
    memcpy(t->buffer + 8, data, t->actual_length);
}

int libusb_handle_events(libusb_context *ctx) {
    (void)ctx;
    pthread_mutex_lock(&lock);
    struct item *item = queue;
    if (item) queue = item->next;
    pthread_mutex_unlock(&lock);
    if (!item) return usleep(500), 0;

    struct libusb_transfer *t = &item->transfer;
    if (item->cancelled) {
        t->status = LIBUSB_TRANSFER_CANCELLED;
    } else if (t->type == LIBUSB_TRANSFER_TYPE_CONTROL) {
        answer_control(t);
    } else {
        usleep(1000 * t->num_iso_packets);
        for (int i = 0; i < t->num_iso_packets; i++) {
            // Shorter than the buffer now and then, as real devices do.
            unsigned size = i % 4 == 3 ? PACKET - 2 : PACKET;
            unsigned char *out = libusb_get_iso_packet_buffer(t, i);
            t->iso_packet_desc[i].actual_length = size;
            for (unsigned j = 0; j < size; j += 2, sample++) {
                out[j] = sample;
                out[j + 1] = sample >> 8;
            }
        }
    }
    t->callback(t);
    return 0;
}

int libusb_init(libusb_context **ctx) { (void)ctx; return 0; }
const char *libusb_strerror(int err) { (void)err; return "error"; }
ssize_t libusb_get_device_list(libusb_context *ctx, libusb_device ***list) { (void)ctx, (void)list; return 0; }
int libusb_open(libusb_device *dev, libusb_device_handle **h) { (void)dev, (void)h; return LIBUSB_ERROR_NO_DEVICE; }
libusb_device_handle *libusb_open_device_with_vid_pid(libusb_context *ctx, uint16_t vendor, uint16_t product) {
    (void)ctx, (void)vendor, (void)product;
    return HANDLE;
}
void libusb_close(libusb_device_handle *h) { (void)h; }
libusb_device *libusb_get_device(libusb_device_handle *h) { (void)h; return DEVICE; }
int libusb_get_device_speed(libusb_device *dev) { (void)dev; return LIBUSB_SPEED_FULL; }
int libusb_get_device_descriptor(libusb_device *dev, struct libusb_device_descriptor *d) {
    (void)dev;
    memcpy(d, device_bytes, sizeof(device_bytes));
    return 0;
}
int libusb_get_string_descriptor_ascii(libusb_device_handle *h, uint8_t i, unsigned char *data, int length) {
    (void)h, (void)i;
    strncpy((char *)data, "Test mic", length);
    return 8;
}
int libusb_set_auto_detach_kernel_driver(libusb_device_handle *h, int enable) { (void)h, (void)enable; return 0; }
int libusb_claim_interface(libusb_device_handle *h, int number) { (void)h, (void)number; return 0; }
int libusb_release_interface(libusb_device_handle *h, int number) { (void)h, (void)number; return 0; }
int libusb_get_configuration(libusb_device_handle *h, int *value) { (void)h; *value = 1; return 0; }
int libusb_set_configuration(libusb_device_handle *h, int value) { (void)h, (void)value; return 0; }
int libusb_set_interface_alt_setting(libusb_device_handle *h, int number, int alt) {
    (void)h;
    if (number == 1) streaming = alt;
    return 0;
}
int libusb_clear_halt(libusb_device_handle *h, unsigned char address) { (void)h, (void)address; return 0; }
int libusb_get_active_config_descriptor(libusb_device *dev, struct libusb_config_descriptor **c) {
    (void)dev;
    *c = &config;
    return 0;
}
void libusb_free_config_descriptor(struct libusb_config_descriptor *c) { (void)c; }
