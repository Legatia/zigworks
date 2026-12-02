// The Mac's Bluetooth, as plain C calls that block until there is an answer.
#ifndef BLEMCP_MAC_BLE_H
#define BLEMCP_MAC_BLE_H

typedef struct BleMac BleMac;

enum {
    BLE_OK = 0,
    BLE_NOT_IN_RANGE = 1,
    BLE_NO_CHARACTERISTIC = 2,
    BLE_TIMEOUT = 3,
    BLE_FAILED = 4,
    BLE_TOO_LONG = 5,
    BLE_NOT_OFFERED = 6,
    BLE_NOT_WATCHED = 7,
};

// Starts scanning. `ids` are the system's identifiers of the devices that may
// be kept track of; with `all` set, every device in range is (for `discover`).
// NULL when Bluetooth can't be used, with why in `err`.
BleMac *ble_mac_start(const char *const *ids, int n, int all, char *err, int errlen);
void ble_mac_stop(BleMac *h);

// 1 when the device has been heard: its signal, how long ago, and its name.
int ble_mac_seen(BleMac *h, const char *id, int *rssi, double *age_s, char *name, int namelen);
// The `i`th device heard so far; 0 past the end.
int ble_mac_nth(BleMac *h, int i, char *id, int idlen, int *rssi, double *age_s, char *name, int namelen);

int ble_mac_read(BleMac *h, const char *id, const char *uuid, unsigned char *buf, int cap, int *len);
int ble_mac_write(BleMac *h, const char *id, const char *uuid, const unsigned char *bytes, int len);

// Asks the device to send the characteristic whenever it changes, and keeps
// the connection for it. BLE_NOT_OFFERED when it neither notifies nor indicates.
int ble_mac_watch(BleMac *h, const char *id, const char *uuid);
// What a watched characteristic last sent, and how many values have come
// (`seq` 0: none yet). BLE_NOT_IN_RANGE once the connection is gone: the
// watch is over.
int ble_mac_latest(BleMac *h, const char *id, const char *uuid, unsigned char *buf, int cap, int *len, unsigned long long *seq);
void ble_mac_unwatch(BleMac *h, const char *id, const char *uuid);

#endif
