// CoreBluetooth behind blocking calls. One operation at a time: the caller
// starts a step on Bluetooth's queue and waits for the delegate to finish it.
#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#include <string.h>
#include "ble.h"

// macOS asks for this text before a program may use Bluetooth. A command-line
// program has no bundle, so the list is carried in the binary itself.
__attribute__((used, section("__TEXT,__info_plist"))) static const char info_plist[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
    "<plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>si.gweyn.blemcp</string>"
    "<key>CFBundleName</key><string>blemcp</string>"
    "<key>NSBluetoothAlwaysUsageDescription</key>"
    "<string>blemcp reads and writes the Bluetooth devices listed in its device file.</string>"
    "</dict></plist>";

enum { WAIT_NONE = 0, WAIT_STATE, WAIT_CONNECT, WAIT_DISCOVER, WAIT_VALUE, WAIT_WRITE, WAIT_NOTIFY };

static const double connect_s = 8, step_s = 8, idle_s = 5;

@interface Sighting : NSObject
@property int rssi;
@property double at;
@property(copy) NSString *name;
@end
@implementation Sighting
@end

// A characteristic the device was asked to send on its own.
@interface Watch : NSObject
@property(copy) NSData *value;
@property unsigned long long seq;
@property BOOL dropped;
@end
@implementation Watch
@end

@interface BleMacImpl : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property(strong) CBCentralManager *central;
@property(strong) dispatch_queue_t queue;
@property(strong) NSSet<NSString *> *allowed;
@property BOOL all;
@property(strong) NSMutableDictionary<NSString *, CBPeripheral *> *peripherals;
@property(strong) NSMutableDictionary<NSString *, Sighting *> *sightings;
@property(strong) NSMutableArray<NSString *> *order;
@property(strong) NSLock *one;
// "device|characteristic" for each watch; touched on the queue only
@property(strong) NSMutableDictionary<NSString *, Watch *> *watches;
// the characteristic a read is waiting for
@property(strong) CBCharacteristic *waitingFor;
// the step being waited for; touched on the queue only
@property int waiting;
@property int failed;
@property int pendingServices;
@property(strong) dispatch_semaphore_t sem;
@property double lastUse;
@end

static NSString *lower(NSUUID *u) { return u.UUIDString.lowercaseString; }

// "2A19" and the 128-bit form name the same characteristic.
static NSString *full(CBUUID *u) {
    NSString *s = u.UUIDString.lowercaseString;
    if (s.length == 4) return [NSString stringWithFormat:@"0000%@-0000-1000-8000-00805f9b34fb", s];
    if (s.length == 8) return [NSString stringWithFormat:@"%@-0000-1000-8000-00805f9b34fb", s];
    return s;
}

static NSString *watchKey(NSString *id, NSString *uuid) { return [NSString stringWithFormat:@"%@|%@", id, uuid]; }

static void put(char *dst, int cap, NSString *s) {
    if (cap <= 0) return;
    const char *u = s ? s.UTF8String : "";
    if (!u) u = "";
    strncpy(dst, u, (size_t)cap - 1);
    dst[cap - 1] = 0;
}

@implementation BleMacImpl

- (void)finish:(int)step failed:(int)failed {
    if (self.waiting != step) return;
    self.waiting = WAIT_NONE;
    self.failed = failed;
    dispatch_semaphore_signal(self.sem);
}

// Runs `start` on the queue and waits until the delegate finishes `step`.
- (int)wait:(int)step seconds:(double)seconds start:(void (^)(void))start {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_sync(self.queue, ^{
        self.sem = sem;
        self.waiting = step;
        self.failed = 0;
        start();
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) != 0) {
        __block BOOL late = NO;
        dispatch_sync(self.queue, ^{
            if (self.waiting == step) self.waiting = WAIT_NONE; else late = YES;
        });
        if (!late) return BLE_TIMEOUT;
    }
    __block int failed = 0;
    dispatch_sync(self.queue, ^{ failed = self.failed; });
    return failed ? BLE_FAILED : BLE_OK;
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state == CBManagerStatePoweredOn)
        [central scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey : @YES}];
    if (central.state != CBManagerStateUnknown && central.state != CBManagerStateResetting) [self finish:WAIT_STATE failed:0];
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    NSString *id = lower(peripheral.identifier);
    // Nothing is kept about a device the file doesn't list.
    if (!self.all && ![self.allowed containsObject:id]) return;
    Sighting *s = self.sightings[id];
    if (!s) {
        s = [Sighting new];
        self.sightings[id] = s;
        [self.order addObject:id];
        self.peripherals[id] = peripheral;
    }
    // 127 means the radio had no reading for this advertisement
    if (RSSI.intValue != 127) s.rssi = RSSI.intValue;
    s.at = CFAbsoluteTimeGetCurrent();
    NSString *name = advertisementData[CBAdvertisementDataLocalNameKey] ?: peripheral.name;
    if (name.length > 0) s.name = name;
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    [self finish:WAIT_CONNECT failed:0];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    [self finish:WAIT_CONNECT failed:1];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error || peripheral.services.count == 0) return [self finish:WAIT_DISCOVER failed:error != nil];
    self.pendingServices = (int)peripheral.services.count;
    for (CBService *s in peripheral.services) [peripheral discoverCharacteristics:nil forService:s];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    self.pendingServices -= 1;
    if (self.pendingServices <= 0) [self finish:WAIT_DISCOVER failed:0];
}

// The answer to a read, and what a watched characteristic sends on its own.
- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    Watch *w = self.watches[watchKey(lower(peripheral.identifier), full(characteristic.UUID))];
    if (w && !error && characteristic.value) {
        w.value = characteristic.value;
        w.seq += 1;
    }
    if (characteristic == self.waitingFor) [self finish:WAIT_VALUE failed:error != nil];
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateNotificationStateForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    [self finish:WAIT_NOTIFY failed:error != nil];
}

// A device that left takes its watches with it.
- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    NSString *prefix = [lower(peripheral.identifier) stringByAppendingString:@"|"];
    for (NSString *key in self.watches)
        if ([key hasPrefix:prefix]) self.watches[key].dropped = YES;
}

- (BOOL)watched:(CBPeripheral *)p {
    NSString *prefix = [lower(p.identifier) stringByAppendingString:@"|"];
    for (NSString *key in self.watches)
        if ([key hasPrefix:prefix] && !self.watches[key].dropped) return YES;
    return NO;
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    [self finish:WAIT_WRITE failed:error != nil];
}

// The listed device, connected and with its characteristics known.
- (int)reach:(NSString *)id into:(CBPeripheral **)out {
    __block CBPeripheral *p = nil;
    dispatch_sync(self.queue, ^{
        p = self.peripherals[id];
        if (!p) {
            NSUUID *u = [[NSUUID alloc] initWithUUIDString:id];
            if (u) p = [self.central retrievePeripheralsWithIdentifiers:@[ u ]].firstObject;
            if (p) self.peripherals[id] = p;
        }
        p.delegate = self;
    });
    if (!p) return BLE_NOT_IN_RANGE;
    if (p.state != CBPeripheralStateConnected) {
        int r = [self wait:WAIT_CONNECT seconds:connect_s start:^{ [self.central connectPeripheral:p options:nil]; }];
        if (r != BLE_OK) {
            dispatch_sync(self.queue, ^{ [self.central cancelPeripheralConnection:p]; });
            return r == BLE_TIMEOUT ? BLE_NOT_IN_RANGE : r;
        }
        r = [self wait:WAIT_DISCOVER seconds:step_s start:^{ [p discoverServices:nil]; }];
        if (r != BLE_OK) return r;
    }
    *out = p;
    return BLE_OK;
}

- (CBCharacteristic *)find:(NSString *)uuid on:(CBPeripheral *)p {
    __block CBCharacteristic *found = nil;
    dispatch_sync(self.queue, ^{
        for (CBService *s in p.services)
            for (CBCharacteristic *c in s.characteristics)
                if (!found && [full(c.UUID) isEqualToString:uuid]) found = c;
    });
    return found;
}

// Lets go of every device a while after the last call, so that others can
// connect to them and they can advertise again.
- (void)used {
    dispatch_async(self.queue, ^{ self.lastUse = CFAbsoluteTimeGetCurrent(); });
    __weak BleMacImpl *me = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((idle_s + 0.1) * NSEC_PER_SEC)), self.queue, ^{
        BleMacImpl *s = me;
        if (!s || CFAbsoluteTimeGetCurrent() - s.lastUse < idle_s) return;
        for (CBPeripheral *p in s.peripherals.allValues) {
            // a watched device stays connected: that is how it sends
            if ([s watched:p]) continue;
            if (p.state == CBPeripheralStateConnected || p.state == CBPeripheralStateConnecting) [s.central cancelPeripheralConnection:p];
        }
    });
}

@end

struct BleMac {
    void *impl;
};

static BleMacImpl *of(BleMac *h) { return (__bridge BleMacImpl *)h->impl; }

BleMac *ble_mac_start(const char *const *ids, int n, int all, char *err, int errlen) {
    @autoreleasepool {
        BleMacImpl *b = [BleMacImpl new];
        NSMutableSet *allowed = [NSMutableSet set];
        for (int i = 0; i < n; i++) [allowed addObject:[NSString stringWithUTF8String:ids[i]].lowercaseString];
        b.allowed = allowed;
        b.all = all != 0;
        b.peripherals = [NSMutableDictionary dictionary];
        b.sightings = [NSMutableDictionary dictionary];
        b.order = [NSMutableArray array];
        b.one = [NSLock new];
        b.watches = [NSMutableDictionary dictionary];
        b.queue = dispatch_queue_create("si.gweyn.blemcp", DISPATCH_QUEUE_SERIAL);
        int r = [b wait:WAIT_STATE seconds:6 start:^{
            b.central = [[CBCentralManager alloc] initWithDelegate:b queue:b.queue options:nil];
        }];
        __block CBManagerState state = CBManagerStateUnknown;
        dispatch_sync(b.queue, ^{ state = b.central.state; });
        NSString *why = nil;
        CBManagerAuthorization auth = CBManager.authorization;
        if (auth == CBManagerAuthorizationDenied || auth == CBManagerAuthorizationRestricted)
            why = @"the program that started blemcp may not use Bluetooth (System Settings, Privacy & Security, Bluetooth)";
        else if (r != BLE_OK && auth == CBManagerAuthorizationNotDetermined)
            why = @"macOS has not been told whether the program that started blemcp may use Bluetooth. If it is asking on screen, answer and run this again";
        else if (r != BLE_OK) why = @"Bluetooth did not answer";
        else if (state == CBManagerStateUnauthorized) why = @"the program that started blemcp may not use Bluetooth (System Settings, Privacy & Security, Bluetooth)";
        else if (state == CBManagerStatePoweredOff) why = @"Bluetooth is off";
        else if (state == CBManagerStateUnsupported) why = @"this Mac has no Bluetooth Low Energy";
        else if (state != CBManagerStatePoweredOn) why = @"Bluetooth is not ready";
        if (why) {
            put(err, errlen, why);
            return NULL;
        }
        BleMac *h = malloc(sizeof *h);
        h->impl = (__bridge_retained void *)b;
        return h;
    }
}

void ble_mac_stop(BleMac *h) {
    if (!h) return;
    @autoreleasepool {
        BleMacImpl *b = (__bridge_transfer BleMacImpl *)h->impl;
        dispatch_sync(b.queue, ^{
            [b.central stopScan];
            for (CBPeripheral *p in b.peripherals.allValues)
                if (p.state != CBPeripheralStateDisconnected) [b.central cancelPeripheralConnection:p];
        });
        free(h);
    }
}

static int sighting(BleMacImpl *b, NSString *id, int *rssi, double *age_s, char *name, int namelen) {
    __block int found = 0;
    dispatch_sync(b.queue, ^{
        Sighting *s = b.sightings[id];
        if (!s) return;
        found = 1;
        *rssi = s.rssi;
        // a connected device has stopped advertising and is plainly here
        CBPeripheral *p = b.peripherals[id];
        *age_s = p.state == CBPeripheralStateConnected ? 0 : CFAbsoluteTimeGetCurrent() - s.at;
        put(name, namelen, s.name);
    });
    return found;
}

int ble_mac_seen(BleMac *h, const char *id, int *rssi, double *age_s, char *name, int namelen) {
    @autoreleasepool {
        return sighting(of(h), [NSString stringWithUTF8String:id].lowercaseString, rssi, age_s, name, namelen);
    }
}

int ble_mac_nth(BleMac *h, int i, char *id, int idlen, int *rssi, double *age_s, char *name, int namelen) {
    @autoreleasepool {
        BleMacImpl *b = of(h);
        __block NSString *key = nil;
        dispatch_sync(b.queue, ^{ if (i >= 0 && (NSUInteger)i < b.order.count) key = b.order[(NSUInteger)i]; });
        if (!key) return 0;
        put(id, idlen, key);
        return sighting(b, key, rssi, age_s, name, namelen);
    }
}

int ble_mac_read(BleMac *h, const char *id, const char *uuid, unsigned char *buf, int cap, int *len) {
    @autoreleasepool {
        BleMacImpl *b = of(h);
        [b.one lock];
        int r;
        CBPeripheral *p = nil;
        r = [b reach:[NSString stringWithUTF8String:id].lowercaseString into:&p];
        if (r == BLE_OK) {
            CBCharacteristic *c = [b find:[NSString stringWithUTF8String:uuid] on:p];
            if (!c) r = BLE_NO_CHARACTERISTIC;
            else {
                r = [b wait:WAIT_VALUE seconds:step_s start:^{
                    b.waitingFor = c;
                    [p readValueForCharacteristic:c];
                }];
                dispatch_sync(b.queue, ^{ b.waitingFor = nil; });
                if (r == BLE_OK) {
                    __block NSData *d = nil;
                    dispatch_sync(b.queue, ^{ d = [c.value copy]; });
                    if ((int)d.length > cap) r = BLE_TOO_LONG;
                    else {
                        memcpy(buf, d.bytes, d.length);
                        *len = (int)d.length;
                    }
                }
            }
        }
        [b used];
        [b.one unlock];
        return r;
    }
}

int ble_mac_write(BleMac *h, const char *id, const char *uuid, const unsigned char *bytes, int len) {
    @autoreleasepool {
        BleMacImpl *b = of(h);
        [b.one lock];
        CBPeripheral *p = nil;
        int r = [b reach:[NSString stringWithUTF8String:id].lowercaseString into:&p];
        if (r == BLE_OK) {
            CBCharacteristic *c = [b find:[NSString stringWithUTF8String:uuid] on:p];
            NSData *d = [NSData dataWithBytes:bytes length:(NSUInteger)len];
            if (!c) r = BLE_NO_CHARACTERISTIC;
            else if (c.properties & CBCharacteristicPropertyWrite)
                r = [b wait:WAIT_WRITE seconds:step_s start:^{ [p writeValue:d forCharacteristic:c type:CBCharacteristicWriteWithResponse]; }];
            else if (c.properties & CBCharacteristicPropertyWriteWithoutResponse)
                dispatch_sync(b.queue, ^{ [p writeValue:d forCharacteristic:c type:CBCharacteristicWriteWithoutResponse]; });
            else r = BLE_FAILED;
        }
        [b used];
        [b.one unlock];
        return r;
    }
}

int ble_mac_watch(BleMac *h, const char *id, const char *uuid) {
    @autoreleasepool {
        BleMacImpl *b = of(h);
        NSString *dev = [NSString stringWithUTF8String:id].lowercaseString;
        NSString *key = watchKey(dev, [NSString stringWithUTF8String:uuid]);
        [b.one lock];
        CBPeripheral *p = nil;
        int r = [b reach:dev into:&p];
        if (r == BLE_OK) {
            CBCharacteristic *c = [b find:[NSString stringWithUTF8String:uuid] on:p];
            if (!c) r = BLE_NO_CHARACTERISTIC;
            else if (!(c.properties & (CBCharacteristicPropertyNotify | CBCharacteristicPropertyIndicate))) r = BLE_NOT_OFFERED;
            else {
                // in place before the first value can come
                dispatch_sync(b.queue, ^{ b.watches[key] = [Watch new]; });
                r = [b wait:WAIT_NOTIFY seconds:step_s start:^{ [p setNotifyValue:YES forCharacteristic:c]; }];
                if (r != BLE_OK) dispatch_sync(b.queue, ^{ [b.watches removeObjectForKey:key]; });
            }
        }
        [b used];
        [b.one unlock];
        return r;
    }
}

int ble_mac_latest(BleMac *h, const char *id, const char *uuid, unsigned char *buf, int cap, int *len, unsigned long long *seq) {
    @autoreleasepool {
        BleMacImpl *b = of(h);
        NSString *key = watchKey([NSString stringWithUTF8String:id].lowercaseString, [NSString stringWithUTF8String:uuid]);
        __block int r = BLE_OK;
        dispatch_sync(b.queue, ^{
            Watch *w = b.watches[key];
            if (!w) {
                r = BLE_NOT_WATCHED;
            } else if (w.dropped) {
                [b.watches removeObjectForKey:key];
                r = BLE_NOT_IN_RANGE;
            } else if ((int)w.value.length > cap) {
                r = BLE_TOO_LONG;
            } else {
                *seq = w.seq;
                *len = (int)w.value.length;
                if (w.value.length > 0) memcpy(buf, w.value.bytes, w.value.length);
            }
        });
        return r;
    }
}

void ble_mac_unwatch(BleMac *h, const char *id, const char *uuid) {
    @autoreleasepool {
        BleMacImpl *b = of(h);
        NSString *dev = [NSString stringWithUTF8String:id].lowercaseString;
        NSString *u = [NSString stringWithUTF8String:uuid];
        [b.one lock];
        dispatch_sync(b.queue, ^{
            if (!b.watches[watchKey(dev, u)]) return;
            [b.watches removeObjectForKey:watchKey(dev, u)];
            CBPeripheral *p = b.peripherals[dev];
            if (p.state != CBPeripheralStateConnected) return;
            for (CBService *sv in p.services)
                for (CBCharacteristic *c in sv.characteristics)
                    if ([full(c.UUID) isEqualToString:u]) [p setNotifyValue:NO forCharacteristic:c];
        });
        // nothing else may be holding the device: let it go after a while
        [b used];
        [b.one unlock];
    }
}
