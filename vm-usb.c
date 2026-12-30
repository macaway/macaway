// Gives a USB device of the host to the VM that runs in this directory, until
// Ctrl-C. It serves the device with USB/IP (Linux's protocol for USB over a
// network, Documentation/usb/usbip_protocol.rst) over vsock.
#include <arpa/inet.h>
#include <errno.h>
#include <libusb.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define SOCK "vsock-usb.sock"
#define MAX_LENGTH (16 << 20)
#define MAX_PACKETS 1024

enum { CMD_SUBMIT = 1, CMD_UNLINK = 2, RET_SUBMIT = 3, RET_UNLINK = 4 };

// All fields are big endian on the wire.
struct header {
    uint32_t command, seqnum, devid, direction, ep;
    union {
        struct {
            uint32_t flags, length, start_frame, packets, interval;
            uint8_t setup[8];
        } submit;
        struct {
            uint32_t status, length, start_frame, packets, errors;
        } submitted;
        uint32_t unlink_seqnum;
        uint32_t unlinked_status;
        uint8_t pad[28];
    };
};
_Static_assert(sizeof(struct header) == 48, "USB/IP header");

struct packet {
    uint32_t offset, length, actual_length, status;
};

struct urb {
    struct urb *next;
    struct libusb_transfer *transfer;
    uint32_t seqnum;
    uint32_t unlink_seqnum; // of the guest's request to cancel this, or 0
    bool in;
    struct packet packets[]; // as the guest sent them
};

static libusb_device_handle *handle;
static int sock;
static uint8_t endpoint_types[32];
// Guards `urbs`, and the writing to `sock`.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct urb *urbs;

static void fail(const char *what, int err) {
    fprintf(stderr, "vm-usb: %s: %s\n", what, libusb_strerror(err));
    exit(1);
}

static void *alloc(size_t size) {
    void *p = calloc(1, size);
    if (!p) abort();
    return p;
}

// Linux's error numbers, which differ from macOS's.
static int32_t linux_status(enum libusb_transfer_status status) {
    switch (status) {
    case LIBUSB_TRANSFER_COMPLETED: return 0;
    case LIBUSB_TRANSFER_TIMED_OUT: return -110; // ETIMEDOUT
    case LIBUSB_TRANSFER_CANCELLED: return -104; // ECONNRESET
    case LIBUSB_TRANSFER_STALL: return -32;      // EPIPE
    case LIBUSB_TRANSFER_NO_DEVICE: return -19;  // ENODEV
    case LIBUSB_TRANSFER_OVERFLOW: return -75;   // EOVERFLOW
    default: return -71;                         // EPROTO
    }
}

static bool read_all(void *data, size_t size) {
    for (char *p = data; size > 0;) {
        ssize_t n = read(sock, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p += n;
        size -= n;
    }
    return true;
}

// Call with `lock` held. An error also ends read_all().
static void write_all(const void *data, size_t size) {
    for (const char *p = data; size > 0;) {
        ssize_t n = write(sock, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return;
        p += n;
        size -= n;
    }
}

static void reply_status(uint32_t command, uint32_t seqnum, int32_t status) {
    struct header h = {.command = htonl(command), .seqnum = htonl(seqnum)};
    h.submitted.status = htonl(status); // at the same place in both replies
    pthread_mutex_lock(&lock);
    write_all(&h, sizeof(h));
    pthread_mutex_unlock(&lock);
}

static void reply_urb(struct urb *urb) {
    struct libusb_transfer *t = urb->transfer;
    int packets = t->num_iso_packets;
    char *reply = alloc(sizeof(struct header) + t->length + packets * sizeof(struct packet));
    char *data = reply + sizeof(struct header);
    uint32_t length = 0, errors = 0;

    if (packets) {
        // The guest expects the data without the unused parts of the packets.
        unsigned char *from = t->buffer;
        for (int i = 0; i < packets; i++) {
            struct libusb_iso_packet_descriptor *p = &t->iso_packet_desc[i];
            if (urb->in) memcpy(data + length, from, p->actual_length);
            from += p->length;
            length += p->actual_length;
            errors += p->status != LIBUSB_TRANSFER_COMPLETED;
            urb->packets[i].actual_length = htonl(p->actual_length);
            urb->packets[i].status = htonl(linux_status(p->status));
        }
    } else {
        length = t->actual_length;
        if (urb->in)
            memcpy(data, t->buffer + (t->type == LIBUSB_TRANSFER_TYPE_CONTROL ? 8 : 0), length);
    }

    struct header h = {.command = htonl(RET_SUBMIT), .seqnum = htonl(urb->seqnum)};
    h.submitted.status = htonl(linux_status(t->status));
    h.submitted.length = htonl(length);
    h.submitted.packets = htonl(packets);
    h.submitted.errors = htonl(errors);
    memcpy(reply, &h, sizeof(h));
    if (urb->in) data += length;
    memcpy(data, urb->packets, packets * sizeof(struct packet));
    write_all(reply, data + packets * sizeof(struct packet) - reply);
    free(reply);
}

static void remove_urb(struct urb *urb) {
    struct urb **p = &urbs;
    while (*p != urb) p = &(*p)->next;
    *p = urb->next;
    libusb_free_transfer(urb->transfer); // and its buffer
    free(urb);
}

static void on_complete(struct libusb_transfer *transfer) {
    struct urb *urb = transfer->user_data;
    if (transfer->status == LIBUSB_TRANSFER_NO_DEVICE) shutdown(sock, SHUT_RDWR);

    pthread_mutex_lock(&lock);
    if (urb->unlink_seqnum) {
        struct header h = {.command = htonl(RET_UNLINK), .seqnum = htonl(urb->unlink_seqnum)};
        h.unlinked_status = htonl(linux_status(transfer->status));
        write_all(&h, sizeof(h));
    } else {
        reply_urb(urb);
    }
    remove_urb(urb);
    pthread_mutex_unlock(&lock);
}

static void unlink_urb(uint32_t seqnum, uint32_t target) {
    pthread_mutex_lock(&lock);
    struct urb *urb = urbs;
    while (urb && urb->seqnum != target) urb = urb->next;
    if (urb) {
        // on_complete() replies, even if it is too late to cancel.
        // shortcut: macOS cancels all transfers of the endpoint, resubmit the
        // others if a driver ever cancels only one of them.
        urb->unlink_seqnum = seqnum;
        libusb_cancel_transfer(urb->transfer);
    }
    pthread_mutex_unlock(&lock);
    if (!urb) reply_status(RET_UNLINK, seqnum, 0);
}

static void read_endpoint_types(const struct libusb_interface_descriptor *alt) {
    for (int i = 0; i < alt->bNumEndpoints; i++) {
        uint8_t address = alt->endpoint[i].bEndpointAddress;
        endpoint_types[(address & 15) | (address >> 3 & 16)] = alt->endpoint[i].bmAttributes & 3;
    }
}

// Takes all interfaces of the active configuration from the host's drivers, or
// gives them back.
static int claim_interfaces(bool claim) {
    struct libusb_config_descriptor *config;
    int err = libusb_get_active_config_descriptor(libusb_get_device(handle), &config);
    if (err) return err == LIBUSB_ERROR_NOT_FOUND ? 0 : err; // not configured
    for (int i = 0; i < config->bNumInterfaces && !err; i++) {
        const struct libusb_interface *interface = &config->interface[i];
        int number = interface->altsetting[0].bInterfaceNumber;
        if (!claim) {
            libusb_release_interface(handle, number);
            continue;
        }
        err = libusb_claim_interface(handle, number);
        for (int alt = interface->num_altsetting - 1; alt >= 0; alt--)
            read_endpoint_types(&interface->altsetting[alt]);
    }
    libusb_free_config_descriptor(config);
    return err;
}

static int set_configuration(int value) {
    int current = 0;
    int err = libusb_get_configuration(handle, &current);
    if (err || current == value) return err;
    claim_interfaces(false);
    err = libusb_set_configuration(handle, value ? value : -1);
    return err ? err : claim_interfaces(true);
}

static int set_interface(int number, int alt_setting) {
    int err = libusb_set_interface_alt_setting(handle, number, alt_setting);
    struct libusb_config_descriptor *config;
    if (err || (err = libusb_get_active_config_descriptor(libusb_get_device(handle), &config)))
        return err;
    for (int i = 0; i < config->bNumInterfaces; i++)
        for (int j = 0; j < config->interface[i].num_altsetting; j++) {
            const struct libusb_interface_descriptor *alt = &config->interface[i].altsetting[j];
            if (alt->bInterfaceNumber == number && alt->bAlternateSetting == alt_setting)
                read_endpoint_types(alt);
        }
    libusb_free_config_descriptor(config);
    return 0;
}

// The requests that also change the state of the host's driver.
static bool handle_control(const uint8_t *setup, int *err) {
    int value = setup[2] | setup[3] << 8, index = setup[4] | setup[5] << 8;
    if (setup[0] == LIBUSB_RECIPIENT_DEVICE && setup[1] == LIBUSB_REQUEST_SET_CONFIGURATION)
        *err = set_configuration(value);
    else if (setup[0] == LIBUSB_RECIPIENT_INTERFACE && setup[1] == LIBUSB_REQUEST_SET_INTERFACE)
        *err = set_interface(index, value);
    else if (setup[0] == LIBUSB_RECIPIENT_ENDPOINT && setup[1] == LIBUSB_REQUEST_CLEAR_FEATURE &&
             value == 0)
        *err = libusb_clear_halt(handle, index);
    else
        return false;
    return true;
}

// Returns false if the connection ended, or the guest sent something invalid.
static bool submit(const struct header *h) {
    uint32_t seqnum = ntohl(h->seqnum), ep = ntohl(h->ep);
    uint32_t length = ntohl(h->submit.length), packets = ntohl(h->submit.packets);
    bool in = ntohl(h->direction) == 1;
    if (packets == UINT32_MAX) packets = 0; // not isochronous
    if (ep > 15 || length > (ep ? MAX_LENGTH : UINT16_MAX) || packets > MAX_PACKETS) return false;

    struct urb *urb = alloc(sizeof(*urb) + packets * sizeof(struct packet));
    struct libusb_transfer *t = urb->transfer = libusb_alloc_transfer(packets);
    if (!t) abort();
    size_t setup_size = ep ? 0 : 8;
    unsigned char *buffer = alloc(setup_size + length + 1);
    urb->seqnum = seqnum;
    urb->in = in;
    t->dev_handle = handle;
    t->flags = LIBUSB_TRANSFER_FREE_BUFFER;
    // On macOS libusb finds the control endpoint only without the direction.
    t->endpoint = ep && in ? ep | LIBUSB_ENDPOINT_IN : ep;
    t->type = ep ? endpoint_types[ep | (in ? 16 : 0)] : LIBUSB_TRANSFER_TYPE_CONTROL;
    t->buffer = buffer;
    t->length = setup_size + length;
    t->num_iso_packets = packets;
    t->callback = on_complete;
    t->user_data = urb;

    bool ok = (in || read_all(buffer + setup_size, length)) &&
              read_all(urb->packets, packets * sizeof(struct packet));
    // libusb wants the packets one after the other, as Linux's drivers send them.
    uint32_t offset = 0;
    for (uint32_t i = 0; ok && i < packets; i++) {
        uint32_t size = ntohl(urb->packets[i].length);
        ok = ntohl(urb->packets[i].offset) == offset && size <= length - offset;
        t->iso_packet_desc[i].length = size;
        offset += size;
    }
    if (packets) t->length = offset;

    int err = 0;
    bool done = false;
    if ((ep && t->type == LIBUSB_TRANSFER_TYPE_CONTROL) ||
        (packets > 0) != (t->type == LIBUSB_TRANSFER_TYPE_ISOCHRONOUS)) {
        err = LIBUSB_ERROR_PIPE; // no such endpoint
        done = true;
    } else if (ok && !ep) {
        memcpy(buffer, h->submit.setup, 8);
        buffer[6] = length; // libusb takes the length from here
        buffer[7] = length >> 8;
        done = handle_control(buffer, &err);
    }

    pthread_mutex_lock(&lock);
    urb->next = urbs;
    urbs = urb;
    if (ok && !done) {
        err = libusb_submit_transfer(t);
        done = err != 0;
    }
    if (!ok || done) remove_urb(urb);
    pthread_mutex_unlock(&lock);

    if (ok && done) {
        if (err && err != LIBUSB_ERROR_PIPE && err != LIBUSB_ERROR_NO_DEVICE)
            fprintf(stderr, "vm-usb: endpoint %u %s: %s\n", ep, in ? "in" : "out", libusb_strerror(err));
        enum libusb_transfer_status status = err == 0 ? LIBUSB_TRANSFER_COMPLETED
                                             : err == LIBUSB_ERROR_NO_DEVICE ? LIBUSB_TRANSFER_NO_DEVICE
                                             : err == LIBUSB_ERROR_PIPE      ? LIBUSB_TRANSFER_STALL
                                                                             : LIBUSB_TRANSFER_ERROR;
        reply_status(RET_SUBMIT, seqnum, linux_status(status));
    }
    return ok;
}

static void *handle_events(void *arg) {
    (void)arg;
    for (;;) libusb_handle_events(NULL);
    return NULL;
}

static void on_signal(int signal) {
    (void)signal;
    shutdown(sock, SHUT_RDWR);
}

static void name(libusb_device *device, libusb_device_handle *h, char *out, size_t size) {
    struct libusb_device_descriptor d;
    libusb_get_device_descriptor(device, &d);
    unsigned char product[128] = "";
    if (h && d.iProduct) libusb_get_string_descriptor_ascii(h, d.iProduct, product, sizeof(product));
    snprintf(out, size, "%04x:%04x %s", d.idVendor, d.idProduct, product);
}

int main(int argc, char **argv) {
    unsigned vendor, product;
    if (argc > 2 || (argc == 2 && sscanf(argv[1], "%4x:%4x", &vendor, &product) != 2)) {
        fprintf(stderr, "usage: %s [VENDOR:PRODUCT]\nWithout an argument, lists the devices.\n", argv[0]);
        return 2;
    }
    int err = libusb_init(NULL);
    if (err) fail("libusb", err);

    char text[160];
    if (argc == 1) {
        libusb_device **devices;
        ssize_t count = libusb_get_device_list(NULL, &devices);
        for (ssize_t i = 0; i < count; i++) {
            libusb_device_handle *h = NULL;
            libusb_open(devices[i], &h); // for the name
            name(devices[i], h, text, sizeof(text));
            puts(text);
            if (h) libusb_close(h);
        }
        return 0;
    }

    handle = libusb_open_device_with_vid_pid(NULL, vendor, product);
    if (!handle) {
        fprintf(stderr, "vm-usb: no device %s, or no permission to open it\n", argv[1]);
        return 1;
    }
    name(libusb_get_device(handle), handle, text, sizeof(text));

    signal(SIGPIPE, SIG_IGN);
    sock = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = SOCK};
    if (connect(sock, (struct sockaddr *)&address, sizeof(address)) < 0) {
        fprintf(stderr, "vm-usb: %s: %s. Is the VM running?\n", SOCK, strerror(errno));
        return 1;
    }

    libusb_set_auto_detach_kernel_driver(handle, 1);
    err = claim_interfaces(true);
    if (err == LIBUSB_ERROR_ACCESS || err == LIBUSB_ERROR_BUSY)
        fprintf(stderr, "vm-usb: the host uses this device, taking it needs sudo\n");
    if (err) fail("claiming the device", err);

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    pthread_t events;
    if (pthread_create(&events, NULL, handle_events, NULL)) abort();

    // The guest wants a device number (any) and the speed in Linux's numbers.
    int speed = libusb_get_device_speed(libusb_get_device(handle));
    dprintf(sock, "1 %d\n", speed >= LIBUSB_SPEED_SUPER ? 5 : speed);
    printf("%s is in the VM until Ctrl-C\n", text);
    fflush(stdout);

    struct header h;
    while (read_all(&h, sizeof(h))) {
        uint32_t command = ntohl(h.command);
        if (command == CMD_UNLINK)
            unlink_urb(ntohl(h.seqnum), ntohl(h.unlink_seqnum));
        else if (command != CMD_SUBMIT || !submit(&h))
            break;
    }

    // The guest drops the device when the connection closes.
    shutdown(sock, SHUT_RDWR);
    for (int i = 0; i < 100; i++) {
        pthread_mutex_lock(&lock);
        for (struct urb *urb = urbs; urb; urb = urb->next) libusb_cancel_transfer(urb->transfer);
        bool idle = !urbs;
        pthread_mutex_unlock(&lock);
        if (idle) break;
        usleep(10000);
    }
    claim_interfaces(false); // back to the host's drivers
    libusb_close(handle);
    puts("the VM no longer has the device");
    return 0;
}
