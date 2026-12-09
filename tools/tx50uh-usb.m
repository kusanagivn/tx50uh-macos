// SPDX-License-Identifier: BSD-3-Clause
// Realtek ZeroCD to Wi-Fi with the standard SCSI removable-media eject sequence.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#import <IOUSBHost/IOUSBHost.h>
#include <inttypes.h>
#include <libusb.h>
#include <libproc.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

enum { REALTEK = 0x0bda, ZERO_CD = 0x1a2b, TP_LINK = 0x35bc, TX50UH = 0x0101 };

typedef int (*bulk_transfer)(void *, uint8_t, uint8_t *, int, int *);

static int libusb_transfer(void *handle, uint8_t endpoint, uint8_t *data, int capacity, int *size)
{
    return libusb_bulk_transfer(handle, endpoint, data, capacity, size, 1500);
}

static int write_command(void *handle, bulk_transfer transfer, uint8_t out, uint8_t in,
                         uint8_t command, uint8_t argument)
{
    uint8_t cbw[31] = {0x55, 0x53, 0x42, 0x43, command, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 6, command, 0, 0, 0, argument, 0};
    uint8_t csw[512];
    int transferred;
    int error = transfer(handle, out, cbw, sizeof(cbw), &transferred);
    if (error || transferred != sizeof(cbw))
        return error ? error : LIBUSB_ERROR_IO;

    error = transfer(handle, in, csw, sizeof(csw), &transferred);
    if (error)
        return error;
    if (transferred != 13 || memcmp(csw, "USBS", 4) ||
        memcmp(csw + 4, cbw + 4, 4) || csw[12] != 0)
        return LIBUSB_ERROR_IO;
    return 0;
}

static int eject_virtual_cd(libusb_device *device, int *allow_error)
{
    struct libusb_config_descriptor *config;
    int error = libusb_get_active_config_descriptor(device, &config);
    if (error)
        return error;

    int interface_number = -1;
    uint8_t in = 0;
    uint8_t out = 0;
    for (int i = 0; i < config->bNumInterfaces && interface_number < 0; ++i) {
        const struct libusb_interface *iface = &config->interface[i];
        if (!iface->num_altsetting)
            continue;
        const struct libusb_interface_descriptor *desc = &iface->altsetting[0];
        if (desc->bInterfaceClass != LIBUSB_CLASS_MASS_STORAGE ||
            desc->bInterfaceSubClass != 0x06 || desc->bInterfaceProtocol != 0x50)
            continue;
        interface_number = desc->bInterfaceNumber;
        for (int j = 0; j < desc->bNumEndpoints; ++j) {
            const struct libusb_endpoint_descriptor *ep = &desc->endpoint[j];
            if ((ep->bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) != LIBUSB_TRANSFER_TYPE_BULK)
                continue;
            if (ep->bEndpointAddress & LIBUSB_ENDPOINT_IN)
                in = ep->bEndpointAddress;
            else
                out = ep->bEndpointAddress;
        }
    }
    libusb_free_config_descriptor(config);
    if (interface_number < 0 || !in || !out)
        return LIBUSB_ERROR_NOT_SUPPORTED;

    libusb_device_handle *handle;
    error = libusb_open(device, &handle);
    if (error)
        return error;

    error = libusb_set_auto_detach_kernel_driver(handle, 1);
    if (!error)
        error = libusb_claim_interface(handle, interface_number);
    if (!error) {
        // The eject may disconnect the USB device before its status arrives.
        *allow_error = write_command(handle, libusb_transfer, out, in, 0x1e, 0);
        error = write_command(handle, libusb_transfer, out, in, 0x1b, 2);
        libusb_release_interface(handle, interface_number);
    }
    libusb_close(handle);
    return error;
}

enum adapter_mode { ABSENT, WIFI, STORAGE, STORAGE_ACCESS, RESTRICTED, MULTIPLE, ENUMERATION_ERROR };
struct adapter_usb {
    enum adapter_mode mode;
    uint64_t id;
    unsigned location;
};

static unsigned property_number(io_service_t device, CFStringRef key)
{
    CFTypeRef property = IORegistryEntryCreateCFProperty(device, key, NULL, 0);
    int value = 0;
    if (property) {
        if (CFGetTypeID(property) == CFNumberGetTypeID())
            CFNumberGetValue(property, kCFNumberIntType, &value);
        CFRelease(property);
    }
    return value;
}

static struct adapter_usb detect_adapter(void)
{
    io_iterator_t devices;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                     &devices) != KERN_SUCCESS)
        return (struct adapter_usb){ .mode = ENUMERATION_ERROR };

    struct adapter_usb wifi = {0}, storage = {0};
    int wifi_count = 0, storage_count = 0;
    io_service_t device;
    while ((device = IOIteratorNext(devices))) {
        unsigned vendor = property_number(device, CFSTR("idVendor"));
        unsigned product = property_number(device, CFSTR("idProduct"));
        bool is_wifi = vendor == TP_LINK && product == TX50UH;
        bool is_storage = vendor == REALTEK && product == ZERO_CD;
        if (is_wifi || is_storage) {
            struct adapter_usb *entry = is_wifi ? &wifi : &storage;
            int *count = is_wifi ? &wifi_count : &storage_count;
            ++*count;
            if (IORegistryEntryGetRegistryEntryID(device, &entry->id) == KERN_SUCCESS) {
                entry->location = property_number(device, CFSTR("locationID"));
                CFTypeRef restricted = IORegistryEntryCreateCFProperty(device,
                    CFSTR("NeedsDeviceAccessEntitlement"), NULL, 0);
                bool blocked = restricted && CFEqual(restricted, kCFBooleanTrue);
                if (restricted) CFRelease(restricted);
                if (is_wifi)
                    entry->mode = blocked ? RESTRICTED : WIFI;
                else
                    entry->mode = blocked ? STORAGE_ACCESS : STORAGE;
            } else {
                entry->mode = ENUMERATION_ERROR;
            }
        }
        IOObjectRelease(device);
    }
    IOObjectRelease(devices);
    if (wifi_count == 1) return wifi;
    if (wifi_count > 1 || storage_count > 1) return (struct adapter_usb){ .mode = MULTIPLE };
    return storage;
}

static int report(struct adapter_usb device, bool machine)
{
    const char *token, *description;
    int status;
    switch (device.mode) {
    case WIFI:
        token = "wifi"; description = "35bc:0101 — Archer TX50UH in Wi-Fi mode."; status = 0; break;
    case STORAGE:
        token = "storage"; description = "0bda:1a2b — Realtek virtual driver CD."; status = 2; break;
    case STORAGE_ACCESS:
        token = "storage-access"; description = "0bda:1a2b — Opening the Realtek virtual CD requires administrator access."; status = 6; break;
    case RESTRICTED:
        token = "restricted"; description = "macOS is currently restricting access to the USB accessory."; status = 3; break;
    case MULTIPLE:
        token = "multiple"; description = "Multiple compatible USB devices are attached."; status = 4; break;
    case ENUMERATION_ERROR:
        token = "error"; description = "IOKit could not enumerate the USB device."; status = 5; break;
    default:
        token = "absent"; description = "No Archer TX50UH or Realtek virtual CD detected."; status = 1; break;
    }
    if (machine)
        printf("%s %" PRIu64 " %u\n", token, device.id, device.location);
    else
        fprintf(status <= 2 ? stdout : stderr, "%s\n", description);
    return status;
}

static bool is_storage(struct adapter_usb current, uint64_t registry_id)
{
    return current.id == registry_id &&
           (current.mode == STORAGE || current.mode == STORAGE_ACCESS);
}

static bool wait_for_wifi(int attempts)
{
    for (int i = 0; i < attempts; ++i) {
        struct adapter_usb device = detect_adapter();
        if (device.mode == WIFI) return true;
        if (device.mode == RESTRICTED) break;
        usleep(250000);
    }
    return false;
}

struct native_pipes {
    __unsafe_unretained IOUSBHostPipe *in;
    __unsafe_unretained IOUSBHostPipe *out;
};

static int native_transfer(void *context, uint8_t endpoint, uint8_t *data, int capacity, int *size)
{
    struct native_pipes *pipes = context;
    bool incoming = (endpoint & LIBUSB_ENDPOINT_IN) != 0;
    NSMutableData *buffer = incoming ? [NSMutableData dataWithLength:capacity] :
                                       [NSMutableData dataWithBytes:data length:capacity];
    IOUSBHostPipe *pipe = incoming ? pipes->in : pipes->out;
    NSError *error = nil;
    NSUInteger transferred = 0;
    if (![pipe sendIORequestWithData:buffer bytesTransferred:&transferred completionTimeout:1.5 error:&error]) {
        fprintf(stderr, "IOUSBHost bulk transfer: %s (%ld)\n",
                error.localizedDescription.UTF8String, (long)error.code);
        return LIBUSB_ERROR_IO;
    }
    if (transferred > (NSUInteger)capacity) return LIBUSB_ERROR_OVERFLOW;
    if (incoming) memcpy(data, buffer.bytes, transferred);
    *size = (int)transferred;
    return 0;
}

static io_service_t storage_interface(io_service_t device)
{
    io_iterator_t children;
    if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) != KERN_SUCCESS)
        return IO_OBJECT_NULL;
    io_service_t child;
    while ((child = IOIteratorNext(children))) {
        if (IOObjectConformsTo(child, "IOUSBHostInterface") &&
            property_number(child, CFSTR("bInterfaceClass")) == LIBUSB_CLASS_MASS_STORAGE &&
            property_number(child, CFSTR("bInterfaceSubClass")) == 0x06 &&
            property_number(child, CFSTR("bInterfaceProtocol")) == 0x50)
            break;
        IOObjectRelease(child);
    }
    IOObjectRelease(children);
    return child;
}

// Opening the storage interface is what macOS guards with the Removable Volumes permission. Ask before
// capturing the device: a capture that is then denied only resets the adapter.
static bool storage_access_denied(uint64_t registry_id)
{
    io_service_t device = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registry_id));
    if (!device) return false;
    io_service_t interface = storage_interface(device);
    IOObjectRelease(device);
    if (!interface) return false;
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t result = IOServiceOpen(interface, mach_task_self(), 0, &connection);
    IOObjectRelease(interface);
    if (result == KERN_SUCCESS) IOServiceClose(connection);
    return result == kIOReturnNotPermitted;
}

static bool eject_with_iousbhost(uint64_t registry_id)
{
    if (geteuid() != 0 || !is_storage(detect_adapter(), registry_id))
        return false;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registry_id));
    if (!service) return false;

    NSError *error = nil;
    IOUSBHostDevice *device = [[IOUSBHostDevice alloc] initWithIOService:service
        options:IOUSBHostObjectInitOptionsDeviceCapture queue:nil error:&error interestHandler:nil];
    IOObjectRelease(service);
    if (!device) {
        fprintf(stderr, "IOUSBHost could not open the adapter: %s (%ld)\n",
                error.localizedDescription.UTF8String, (long)error.code);
        return false;
    }

    bool wifi = false;
    IOUSBHostInterface *interface = nil;
    // Capture terminates the interface clients. Select the current USB configuration
    // again so the matching interface exists while this process owns the device.
    const IOUSBConfigurationDescriptor *previous = device.configurationDescriptor;
    NSUInteger configuration = previous ? previous->bConfigurationValue : 1;
    if (![device configureWithValue:configuration matchInterfaces:NO error:&error]) {
        fprintf(stderr, "IOUSBHost configure: %s (%ld)\n",
                error.localizedDescription.UTF8String, (long)error.code);
        goto finished;
    }

    for (int attempt = 0; attempt < 12 && !interface; ++attempt) {
        io_service_t child = storage_interface(device.ioService);
        if (child) {
            interface = [[IOUSBHostInterface alloc] initWithIOService:child
                options:IOUSBHostObjectInitOptionsNone queue:nil error:&error interestHandler:nil];
            IOObjectRelease(child);
        }
        if (!interface) usleep(100000);
    }
    if (!interface) {
        fprintf(stderr, "IOUSBHost could not open the virtual CD interface: %s (%ld).\n",
                error ? error.localizedDescription.UTF8String : "interface service missing", (long)error.code);
        goto finished;
    }

    const IOUSBConfigurationDescriptor *config = interface.configurationDescriptor;
    const IOUSBInterfaceDescriptor *descriptor = interface.interfaceDescriptor;
    uint8_t in = 0, out = 0;
    if (!config || !descriptor) goto finished;
    const IOUSBEndpointDescriptor *endpoint = NULL;
    while ((endpoint = IOUSBGetNextEndpointDescriptor(config, descriptor,
                                    (const IOUSBDescriptorHeader *)endpoint))) {
        if ((endpoint->bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) == LIBUSB_TRANSFER_TYPE_BULK) {
            if (endpoint->bEndpointAddress & LIBUSB_ENDPOINT_IN) in = endpoint->bEndpointAddress;
            else out = endpoint->bEndpointAddress;
        }
    }
    if (in && out) {
        IOUSBHostPipe *in_pipe = [interface copyPipeWithAddress:in error:&error];
        IOUSBHostPipe *out_pipe = [interface copyPipeWithAddress:out error:&error];
        if (in_pipe && out_pipe) {
            struct native_pipes pipes = { .in = in_pipe, .out = out_pipe };
            write_command(&pipes, native_transfer, out, in, 0x1e, 0);
            write_command(&pipes, native_transfer, out, in, 0x1b, 2);
            wifi = wait_for_wifi(12);
        }
    }

finished:
    [interface destroy];
    [device destroy];
    return wifi || wait_for_wifi(16);
}

// A transfer can block forever once the eject removes the virtual CD from the bus. Finish from another
// thread: succeed as soon as the Wi-Fi device stays up for a second, give up after 30 seconds.
static void *switch_watchdog(void *unused)
{
    (void)unused;
    int stable = 0;
    for (int i = 0; i < 120; ++i) {
        struct adapter_usb device = detect_adapter();
        stable = device.mode == WIFI ? stable + 1 : 0;
        if (stable >= 4) {
            report(device, false);
            fflush(NULL);
            _exit(0);
        }
        usleep(250000);
    }
    fputs("TIMEOUT: switching did not finish in 30 seconds.\n", stderr);
    _exit(1);
}

static int switch_adapter(struct adapter_usb original)
{
    if (geteuid() != 0) {
        fputs("Opening the virtual CD requires administrator permission.\n", stderr);
        return 77;
    }

    if (storage_access_denied(original.id)) {
        fputs("REMOVABLE_VOLUMES_DENIED: macOS denied access to the virtual CD.\n", stderr);
        return 78;
    }

    pthread_t watchdog;
    if (!pthread_create(&watchdog, NULL, switch_watchdog, NULL)) pthread_detach(watchdog);

    int allow_error = 0, error = LIBUSB_ERROR_NO_DEVICE;
    bool tried_libusb = false;
    if (original.mode == STORAGE) {
        libusb_context *context = NULL;
        error = libusb_init_context(&context, NULL, 0);
        if (!error) {
            libusb_device **devices;
            ssize_t count = libusb_get_device_list(context, &devices);
            if (count >= 0) {
                libusb_device *storage = NULL;
                int matches = 0;
                for (ssize_t i = 0; i < count; ++i) {
                    struct libusb_device_descriptor descriptor;
                    if (!libusb_get_device_descriptor(devices[i], &descriptor) &&
                        descriptor.idVendor == REALTEK && descriptor.idProduct == ZERO_CD) {
                        storage = devices[i];
                        ++matches;
                    }
                }
                error = LIBUSB_ERROR_NO_DEVICE;
                if (matches == 1 && is_storage(detect_adapter(), original.id)) {
                    tried_libusb = true;
                    error = eject_virtual_cd(storage, &allow_error);
                }
                libusb_free_device_list(devices, 1);
            } else {
                error = (int)count;
            }
            libusb_exit(context);
        }
        if (error != LIBUSB_ERROR_NO_DEVICE && wait_for_wifi(16))
            return report(detect_adapter(), false);
    }

    struct adapter_usb current = detect_adapter();
    if (current.mode == WIFI) return report(current, false);
    bool same_device = current.id == original.id ||
                       (tried_libusb && original.location && current.location == original.location);
    if (same_device && is_storage(current, current.id) && eject_with_iousbhost(current.id))
        return report(detect_adapter(), false);

    if (allow_error)
        fprintf(stderr, "SCSI ALLOW MEDIUM REMOVAL: %s\n", libusb_error_name(allow_error));
    if (error && original.mode == STORAGE)
        fprintf(stderr, "USB eject: %s\n", libusb_error_name(error));
    fputs("Archer TX50UH did not re-enumerate as 35bc:0101.\n", stderr);
    return 1;
}

// True when pid runs one of the app's privileged helpers: "tx50uh-usb switch" or "tx50uh gui-session".
// Terminal sessions (tx50uh connect/scan) never match.
static bool is_app_helper(pid_t pid)
{
    int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
    static char buffer[1 << 20];
    size_t size = sizeof(buffer) - 1;
    if (sysctl(mib, 3, buffer, &size, NULL, 0) || size < sizeof(int)) return false;
    buffer[size] = '\0';
    int argc;
    memcpy(&argc, buffer, sizeof(argc));
    if (argc < 2) return false;
    const char *end = buffer + size, *path = buffer + sizeof(int), *cursor = path + strlen(path);
    while (cursor < end && !*cursor) ++cursor;          // padding before argv[0]
    cursor += strlen(cursor) + 1;                       // argv[1]
    if (cursor >= end) return false;
    const char *name = strrchr(path, '/');
    name = name ? name + 1 : path;
    return (!strcmp(name, "tx50uh-usb") && !strcmp(cursor, "switch")) ||
           (!strcmp(name, "tx50uh") && !strcmp(cursor, "gui-session"));
}

static int cleanup_stale(bool list_only)
{
    static pid_t pids[8192], stale[64];
    int bytes = proc_listallpids(pids, sizeof(pids)), count = 0;
    for (int i = 0; i < bytes && count < 64; ++i)
        if (pids[i] > 1 && pids[i] != getpid() && is_app_helper(pids[i])) stale[count++] = pids[i];
    for (int i = 0; i < count; ++i) {
        printf("stale %d\n", stale[i]);
        if (!list_only) kill(stale[i], SIGTERM);
    }
    if (list_only) return 0;
    // SIGTERM lets the driver remove its routes before the forced kill.
    for (int tries = 0; tries < 24; ++tries) {
        int alive = 0;
        for (int i = 0; i < count; ++i) alive += is_app_helper(stale[i]);
        if (!alive) return 0;
        usleep(250000);
    }
    int failed = 0;
    for (int i = 0; i < count; ++i)
        if (is_app_helper(stale[i])) failed |= kill(stale[i], SIGKILL);
    return failed ? 1 : 0;
}

static int check_libusb(void)
{
    libusb_context *context = NULL;
    int error = libusb_init_context(&context, NULL, 0);
    if (error) {
        fprintf(stderr, "libusb initialization failed: %s\n", libusb_error_name(error));
        return 1;
    }

    libusb_exit(context);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "Usage: %s status|detect|switch|check-libusb\n", argv[0]);
        return 64;
    }
    if (!strcmp(argv[1], "check-libusb")) return check_libusb();
    if (!strcmp(argv[1], "cleanup")) return cleanup_stale(false);
    if (!strcmp(argv[1], "stale")) return cleanup_stale(true);
    struct adapter_usb device = detect_adapter();
    if (!strcmp(argv[1], "status") || !strcmp(argv[1], "detect"))
        return report(device, !strcmp(argv[1], "detect"));
    if (!strcmp(argv[1], "switch")) {
        @autoreleasepool {
            return is_storage(device, device.id) ? switch_adapter(device) : report(device, false);
        }
    }

    fprintf(stderr, "Usage: %s status|detect|switch|check-libusb\n", argv[0]);
    return 64;
}
