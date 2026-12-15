#include "P09USB.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <string.h>
#include <unistd.h>

// Control requests go to extension unit 10 on interface 0: wIndex = 0x0A00, wValue = selector << 8.
#define WINDEX 0x0A00
typedef IOUSBDeviceInterface **Dev;

static IOReturn req(Dev d, uint8_t type, uint8_t request, uint8_t sel, void *buf, uint16_t len, uint32_t *done) {
    IOUSBDevRequestTO r = {0};
    r.bmRequestType = type; r.bRequest = request; r.wValue = (uint16_t)(sel << 8); r.wIndex = WINDEX;
    r.wLength = len; r.pData = buf; r.noDataTimeout = 5000; r.completionTimeout = 5000;
    IOReturn kr = (*d)->DeviceRequestTO(d, &r);
    if (done) *done = r.wLenDone;
    return kr;
}
static int getlen(Dev d, uint8_t sel, int fallback) {
    uint8_t b[2] = {0}; uint32_t n = 0;
    if (req(d, 0xA1, 0x85, sel, b, 2, &n) != kIOReturnSuccess || n < 2) return fallback;
    int v = b[0] | b[1] << 8; return v > 0 ? v : fallback;
}
static int status(Dev d) {
    for (int i = 0; i < 300; i++) {
        uint8_t b[64] = {0}; int len = getlen(d, 6, 1); if (len > 64) len = 1;
        if (req(d, 0xA1, 0x81, 6, b, (uint16_t)len, NULL) != kIOReturnSuccess) return -1;
        if (b[0] != 1) return b[0];
        usleep(10000);
    }
    return -2;
}
static int select_cmd(Dev d, uint8_t sel, uint8_t sub) {
    uint8_t b[64] = {0}; int len = getlen(d, 5, 4); if (len < 4 || len > 64) len = 4;
    b[0] = sel; b[1] = sub; b[2] = 1;
    return req(d, 0x21, 0x01, 5, b, (uint16_t)len, NULL) == kIOReturnSuccess ? 0 : -1;
}

static long download(Dev d, uint8_t type, uint8_t *out, size_t cap) {
    uint8_t b[1024]; uint32_t n = 0;
    // Protocol must be "2.0".
    memset(b, 0, sizeof b);
    int vlen = getlen(d, 4, 4); if (vlen < 1 || vlen > (int)sizeof b) vlen = 4;   /* device-reported length: cap to b */
    if (req(d, 0xA1, 0x81, 4, b, (uint16_t)vlen, NULL) != kIOReturnSuccess || b[0] != '2') return -10;
    if (select_cmd(d, 0x1A, 1)) return -11;
    int len = getlen(d, 0x1A, 5); if (len > 512) len = 5;
    memset(b, 0, sizeof b); b[0] = 1; b[1] = 2;
    if (req(d, 0x21, 0x01, 0x1A, b, (uint16_t)len, NULL) != kIOReturnSuccess) return -12;
    memset(b, 0, sizeof b); b[0] = 2; b[1] = 1; b[5] = type; b[6] = 1;
    if (req(d, 0x21, 0x01, 0x1A, b, 13, NULL) != kIOReturnSuccess) return -13;
    int st = status(d); if (st != 0) return -100 - st;
    if (select_cmd(d, 0x1A, 2)) return -14;
    len = getlen(d, 0x1A, 5); if (len > 512) len = 5;
    if (req(d, 0xA1, 0x81, 0x1A, b, (uint16_t)len, &n) != kIOReturnSuccess || n < 5) return -15;
    uint32_t size = b[1] | b[2] << 8 | b[3] << 16 | (uint32_t)b[4] << 24;
    if (size == 0 || size > cap) return -16;
    uint32_t got = 0;
    while (got < size) {
        len = getlen(d, 0x1A, 0x200); if (len <= 5 || len > 1024) len = 0x200;
        if (req(d, 0xA1, 0x81, 0x1A, b, (uint16_t)len, &n) != kIOReturnSuccess || n <= 5) return -17;
        uint32_t k = n - 5; if (got + k > size) k = size - got;
        memcpy(out + got, b + 5, k); got += k;
    }
    return got;
}

static long set_stream_type(Dev d, uint8_t type) {
    if (select_cmd(d, 0x03, 0x05)) return -20;
    int len = getlen(d, 0x03, 20); if (len < 2 || len > 64) len = 20;
    uint8_t b[64] = {0}; b[0] = 1; b[1] = type;
    if (req(d, 0x21, 0x01, 0x03, b, (uint16_t)len, NULL) != kIOReturnSuccess) return -21;
    return status(d) == 0 ? 0 : -22;
}

/// Command 2054 (class 3, sub 0x0E): thermometry calibration ("TMMODULE"). First GET: [01][u32 size];
/// then GETs [02][u32 seq][data] until size bytes.
static long read_thermometry(Dev d, uint8_t *out, size_t cap) {
    uint8_t b[1024]; uint32_t n = 0;
    if (select_cmd(d, 0x03, 0x0E)) return -30;
    int len = getlen(d, 0x03, 5); if (len > 1024) len = 5;
    if (req(d, 0xA1, 0x81, 0x03, b, (uint16_t)len, &n) != kIOReturnSuccess || n < 5) return -31;
    uint32_t size = b[1] | b[2] << 8 | b[3] << 16 | (uint32_t)b[4] << 24;
    if (size == 0 || size > cap) return -32;
    uint32_t got = 0; int k = 0;
    while (got < size && k++ < 4000) {
        len = getlen(d, 0x03, 512); if (len <= 5 || len > 1024) len = 512;
        if (req(d, 0xA1, 0x81, 0x03, b, (uint16_t)len, &n) != kIOReturnSuccess || n <= 5) return -33;
        uint32_t m = n - 5; if (got + m > size) m = size - got;
        memcpy(out + got, b + 5, m); got += m;
    }
    return got == size ? (long)got : -34;
}

/// Payload transfer used by the configuration commands: SET [01][u32 len], then SET [02][u32 seq=1][data].
static int send_payload(Dev d, uint8_t sel, const uint8_t *data, int n) {
    uint8_t b[600] = {0}; int len = getlen(d, sel, 5); if (len < 5 || len > 64) len = 5;
    b[0] = 1; b[1] = (uint8_t)n; b[2] = (uint8_t)(n >> 8);
    if (req(d, 0x21, 0x01, sel, b, (uint16_t)len, NULL) != kIOReturnSuccess) return -1;
    memset(b, 0, sizeof b); b[0] = 2; b[1] = 1; memcpy(b + 5, data, (size_t)n);
    if (req(d, 0x21, 0x01, sel, b, (uint16_t)(5 + n), NULL) != kIOReturnSuccess) return -2;
    return status(d) == 0 ? 0 : -3;
}
/// GET [01][u32 size], then GETs [02][u32 seq][data].
static int recv_payload(Dev d, uint8_t sel, uint8_t *out, int cap) {
    uint8_t b[1024]; uint32_t n = 0; int len = getlen(d, sel, 5); if (len < 5 || len > 1024) len = 5;
    if (req(d, 0xA1, 0x81, sel, b, (uint16_t)len, &n) != kIOReturnSuccess || n < 5) return -1;
    int size = b[1] | b[2] << 8, got = 0;
    for (int k = 0; got < size && k < 50; k++) {
        len = getlen(d, sel, 512); if (len <= 5 || len > 1024) len = 512;
        if (req(d, 0xA1, 0x81, sel, b, (uint16_t)len, &n) != kIOReturnSuccess || n <= 5) return -2;
        int m = (int)n - 5; if (got + m > size) m = size - got; if (got + m > cap) m = cap - got;
        memcpy(out + got, b + 5, (size_t)m); got += m;
    }
    return got;
}

typedef long (*DevOp)(Dev d, void *ctx);

static long with_device(uint32_t locationID, DevOp op, void *ctx) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    int32_t vid = 0x2bdf, pid = 0x0183;
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberSInt32Type, &vid), p = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid);
    CFDictionarySetValue(match, CFSTR("idVendor"), v); CFDictionarySetValue(match, CFSTR("idProduct"), p);
    CFRelease(v); CFRelease(p);
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS) return -1;
    long result = -2;
    io_service_t svc;
    while ((svc = IOIteratorNext(it))) {
        uint32_t loc = 0;
        CFNumberRef l = IORegistryEntryCreateCFProperty(svc, CFSTR("locationID"), NULL, 0);
        if (l) { CFNumberGetValue(l, kCFNumberSInt32Type, &loc); CFRelease(l); }
        if (loc == locationID) {
            IOCFPlugInInterface **plug = NULL; SInt32 score;
            if (IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score) == KERN_SUCCESS && plug) {
                Dev d = NULL;
                (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&d);
                IODestroyPlugInInterface(plug);
                if (d) {
                    // Opening is not required for control requests; the UVC driver keeps the interfaces.
                    result = op(d, ctx);
                    (*d)->Release(d);
                } else result = -4;
            } else result = -3;
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);
    return result;
}

struct ReadCtx { uint8_t type; uint8_t *out; size_t cap; };
static long read_op(Dev d, void *c) { struct ReadCtx *x = c; return download(d, x->type, x->out, x->cap); }
static long stream_op(Dev d, void *c) { return set_stream_type(d, *(uint8_t *)c); }

long p09_read_file(uint32_t locationID, uint8_t fileType, uint8_t *out, size_t capacity) {
    struct ReadCtx x = { fileType, out, capacity };
    return with_device(locationID, read_op, &x);
}

long p09_set_stream_type(uint32_t locationID, uint8_t streamType) {
    return with_device(locationID, stream_op, &streamType);
}

struct ThermCtx { uint8_t *out; size_t cap; };
static long therm_op(Dev d, void *c) {
    struct ThermCtx *x = c; long r = -1;
    for (int attempt = 0; attempt < 4; attempt++) {
        if (attempt) usleep(250000);
        status(d);   // wait while the camera is busy with a previous command
        r = read_thermometry(d, x->out, x->cap);
        if (r > 0) return r;
    }
    return r;
}

long p09_read_thermometry(uint32_t locationID, uint8_t *out, size_t capacity) {
    struct ThermCtx x = { out, capacity };
    return with_device(locationID, therm_op, &x);
}

/* Sensor configuration as the vendor app does it (HCUSBSDK commands 2148 SMARTDATA register write =
   class 2 / sub 0x2D, payload u32 register, u32 value, 48 zero bytes; 2150 NUC_PARAM = class 2 / sub 0x2E,
   request u32 type, reply 10 x f32). */
struct RegCtx { int reg, val; };
static long reg_op(Dev d, void *c) {
    struct RegCtx *x = c; uint8_t b[56] = {0};
    b[0] = (uint8_t)x->reg; b[4] = (uint8_t)x->val; b[5] = (uint8_t)(x->val >> 8);
    status(d);
    if (select_cmd(d, 0x02, 0x2D)) return -40;
    return send_payload(d, 0x02, b, 56);
}
long p09_set_register(uint32_t locationID, int reg, int value) {
    struct RegCtx x = { reg, value };
    return with_device(locationID, reg_op, &x);
}
struct ParamCtx { uint32_t type; float *out; };
static long param_op(Dev d, void *c) {
    struct ParamCtx *x = c; uint8_t q[4] = { (uint8_t)x->type, 0, 0, 0 }, a[64] = {0};
    status(d);
    if (select_cmd(d, 0x02, 0x2E)) return -50;
    if (send_payload(d, 0x02, q, 4)) return -51;
    int n = recv_payload(d, 0x02, a, sizeof a);
    if (n < 40) return -52;
    memcpy(x->out, a, 40);
    return 10;
}
long p09_read_nuc_param(uint32_t locationID, uint32_t type, float *out10) {
    struct ParamCtx x = { type, out10 };
    return with_device(locationID, param_op, &x);
}
