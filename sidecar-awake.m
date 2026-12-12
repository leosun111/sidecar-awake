// sidecar-awake
//
// 让 iPad 当 Mac 的随航（Sidecar）屏幕：iPad 亮屏时自动连上；iPad 灭屏时不去连，
// 所以不会把一台黑着的 iPad 重新点亮。
//
// Auto-connect Sidecar when the iPad screen turns on, and never connect to an iPad whose
// screen is off (connecting is what lights a dark iPad back up).
//
// How it knows the iPad screen state: macOS's SidecarCore lists nearby iPads, and each one
// carries a `status` word of discovery flags. Bit 39 is set while the iPad screen is on and
// clears within about a second of the screen going off (unlocking does not change it).
//
// Rules
//   - iPad screen turns on (or the iPad comes into range with its screen on), not connected
//       -> connect. Failed attempts retry after 10 s, 20 s, 40 s ... up to 6 tries.
//   - iPad screen off -> never connect. A live session is left alone.
//   - The session ends while the iPad screen stays on:
//       - this Mac has no other screen -> reconnect (otherwise there is no screen left to fix it from).
//         A session that keeps dropping within a minute backs off and gives up after 6 tries.
//       - this Mac has another screen -> treat it as your own disconnect and leave it.
//         Lock the iPad and wake it again, or plug/unplug the cable, to reconnect.
//   - The USB cable is plugged in or pulled out while the iPad screen is on -> connect again
//     over the new route (cable, or Wi-Fi without it).
//   - After such a drop the iPad may need 20-30 s before it accepts a wireless session, while a
//     locked iPad's lock screen goes dark on its own about 10 s after the drop. The iPad was on
//     when the session was lost, so retries continue every 5 s for 90 s even if it goes dark
//     meanwhile. An iPad you turned off yourself before a drop is still never reconnected.
//   - Another iPad is already connected -> do nothing.
//   - Every drop or failed attempt makes macOS pop up a "connection interrupted" notice (a
//     CFUserNotification shown by UserNotificationCenter) that only an OK click closes. Once the
//     session is back, those notices are closed by restarting UserNotificationCenter, which macOS
//     relaunches on demand. Only when every notice on screen appeared after the drop; if another
//     system dialog was already there, nothing is touched.
//   - No other screen on this Mac (a Mac mini with only the iPad): macOS closes a Sidecar
//     session that would be the last online display, so a hidden virtual screen is created
//     first and mirrored to the iPad. It goes away when the session ends.
//
// Uses Apple's private SidecarCore framework that ships with macOS. Not affiliated with Apple.
// A macOS update can change it; run `sidecar-awake --watch` to check it still sees the screen.
//
//   sidecar-awake               run (normally started by launchd, see install.sh)
//   sidecar-awake --watch       show iPad screen / connection changes live; never connects
//   sidecar-awake --list        list nearby iPads
//   sidecar-awake --use N       only follow iPad number N from --list (--use auto: follow the only iPad)
//   sidecar-awake --status      one-shot status
//   sidecar-awake --selftest    check the decision rules
//
// MIT License.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <libproc.h>
#import <signal.h>
#import <stdarg.h>

#define VERSION "1.3.0"

static NSString *const Domain = @"local.sidecar-awake";
static const unsigned long long ScreenOnBit = 1ULL << 39;
static const double UnseenResetsAfter = 30;   // iPad out of sight this long: its next screen-on counts as new
static const int MaxTries = 6;
static const double ConnectTimeout = 60;
static const double SteadySession = 60;     // a session that lasted this long counts as working
static const double SettleTime = 3;         // let macOS settle after a session ends or the cable changes
static const double CableWindow = 10;       // a session that ends this soon after a cable change was ended by it
static const double RescueWindow = 90;      // keep reconnecting this long after losing a session the iPad was on for
static const double RescueRetry = 5;
// After a session ends, a locked iPad shows its lock screen for about 8 s and then goes dark, and a dark
// iPad is never connected. So the first reconnect has to happen within that window.

typedef NS_ENUM(int, Screen) { ScreenUnknown = 0, ScreenOff, ScreenOn };

#pragma mark - decision rules (pure, covered by --selftest)

typedef struct {
    Screen lastKnown;     // last on/off seen; unknown at start
    double unseenSince;   // when the iPad dropped out of sight, 0 while seen
    BOOL armed;           // should connect once nextTry has passed
    int tries;
    double nextTry;
    BOOL inSession;       // a session was seen on the last poll
    double sessionSince;  // when that session was first seen
    double cableAt;       // when the cable was last plugged or pulled
    double rescueUntil;   // reconnecting after a lost session, even if the iPad screen goes dark meanwhile
} Machine;

typedef struct {
    Screen screen;
    BOOL connected, otherConnected, busy;
    BOOL noOtherScreen;   // the iPad is (or was) this Mac's only screen
    BOOL cableChanged;    // the iPad's USB cable was plugged in or pulled out since the last poll
    double now;
} Input;

static void Backoff(Machine *m, double now, double first) {
    if (++m->tries >= MaxTries) { m->armed = NO; return; }
    double wait = first;
    for (int i = 1; i < m->tries; i++) wait *= 2;
    m->nextTry = now + (wait > 300 ? 300 : wait);
}

// A connection attempt failed: retry after 10 s, 20 s, 40 s ...
static void Failed(Machine *m, double now) { Backoff(m, now, 10); }

static void Arm(Machine *m, double at) { m->armed = YES; m->tries = 0; m->nextTry = at; }

// A connection attempt failed: while rescuing a lost session retry every 5 s, otherwise back off.
static void AttemptFailed(Machine *m, double now) {
    if (now < m->rescueUntil) m->nextTry = now + RescueRetry;
    else Failed(m, now);
}

static BOOL Step(Machine *m, Input in) {
    if (in.screen == ScreenUnknown) {
        if (m->unseenSince == 0) m->unseenSince = in.now;
        if (in.now - m->unseenSince >= UnseenResetsAfter) { m->lastKnown = ScreenUnknown; m->armed = NO; }
        return NO;
    }
    m->unseenSince = 0;
    if (in.cableChanged) m->cableAt = in.now;
    if (in.screen == ScreenOn && m->lastKnown != ScreenOn) Arm(m, in.now);
    if (in.screen == ScreenOn && in.cableChanged) Arm(m, in.now + SettleTime);
    if (in.screen == ScreenOff && in.now >= m->rescueUntil) m->armed = NO;
    m->lastKnown = in.screen;
    if (in.connected) {
        if (!m->inSession) { m->inSession = YES; m->sessionSince = in.now; }
        m->armed = NO;
        m->rescueUntil = 0;
        return NO;
    }
    if (m->inSession) {   // the session just ended
        double lasted = in.now - m->sessionSince;
        m->inSession = NO;
        if (lasted >= SteadySession) m->tries = 0;
        if (in.screen == ScreenOn) {
            BOOL byCable = m->cableAt && in.now - m->cableAt <= CableWindow;
            if (byCable && !m->armed) Arm(m, in.now + SettleTime);
            else if (!byCable && in.noOtherScreen && !m->armed) {
                m->armed = YES;
                if (lasted < SteadySession) Backoff(m, in.now, SettleTime);   // 3 s, then 6, 12, 24 ... if it keeps dropping
                else m->nextTry = in.now + SettleTime;
            }
            if (m->armed) m->rescueUntil = in.now + RescueWindow;
        }
    }
    return m->armed && !in.otherConnected && !in.busy && in.now >= m->nextTry;
}

static void Succeeded(Machine *m, double now) { m->nextTry = now + 15; }   // give the session time to show up

// Display kinds that do not count as "another screen".
static const uint32_t PlaceholderVendor = 0x756e6b6e, PlaceholderModel = 0x76697274;   // 'unkn' 'virt': macOS headless stand-in
static const uint32_t SidecarVendor = 0x6161706c, SidecarModel = 0x69506164;           // 'aapl' 'iPad': a Sidecar screen
static const uint32_t AnchorVendor = 0x5341, AnchorModel = 0x5741;                     // ours

typedef struct { uint32_t vendor, model; } DisplayKind;

static BOOL NeedsAnchor(const DisplayKind *displays, int count) {
    for (int i = 0; i < count; i++) {
        DisplayKind d = displays[i];
        if (d.vendor == PlaceholderVendor && d.model == PlaceholderModel) continue;
        if (d.vendor == SidecarVendor && d.model == SidecarModel) continue;
        if (d.vendor == AnchorVendor && d.model == AnchorModel) continue;
        return NO;
    }
    return YES;
}

#pragma mark - log

static BOOL LogToFile = YES;

static void Log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void Log(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [f stringFromDate:[NSDate date]], message];
    fputs(line.UTF8String, stdout); fflush(stdout);
    if (!LogToFile) return;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/sidecar-awake.log"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([[fm attributesOfItemAtPath:path error:NULL] fileSize] > 256 * 1024) {
        NSString *old = [path stringByAppendingString:@".1"];
        [fm removeItemAtPath:old error:NULL];
        [fm moveItemAtPath:path toPath:old error:NULL];
    }
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    [h seekToEndOfFile]; [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [h closeFile];
}

#pragma mark - Sidecar

@protocol AwakeManager <NSObject>
+ (id)sharedManager;
- (NSArray *)devices;
- (NSArray *)connectedDevices;
- (void)connectToDevice:(id)device completion:(void (^)(NSError *))done;
- (void)connectToDevice:(id)device withConfig:(id)config completion:(void (^)(NSError *))done;
@end

@protocol AwakeConfig <NSObject>
- (void)setTransport:(NSInteger)transport;
- (void)setShowSideBar:(NSNumber *)show;
- (void)setShowTouchBar:(NSNumber *)show;
@end

static id<AwakeManager> Manager(void) {
    static id<AwakeManager> manager;
    if (!manager && dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_LAZY | RTLD_LOCAL)) {
        Class cls = NSClassFromString(@"SidecarDisplayManager");
        if ([cls respondsToSelector:@selector(sharedManager)]) manager = [(id<AwakeManager>)cls sharedManager];
    }
    return [manager respondsToSelector:@selector(devices)] && [manager respondsToSelector:@selector(connectedDevices)] ? manager : nil;
}

static NSString *DeviceID(id device) {
    id value = [device respondsToSelector:@selector(identifier)] ? [device valueForKey:@"identifier"] : nil;
    if ([value isKindOfClass:NSUUID.class]) return [value UUIDString];
    return [value isKindOfClass:NSString.class] ? value : nil;
}
static NSString *DeviceName(id device) {
    id value = [device respondsToSelector:@selector(name)] ? [device valueForKey:@"name"] : nil;
    return [value isKindOfClass:NSString.class] ? value : @"iPad";
}

static NSArray *IPads(NSArray *list) {
    NSMutableArray *out = [NSMutableArray array];
    for (id d in list) {
        id model = [d respondsToSelector:@selector(model)] ? [d valueForKey:@"model"] : nil;
        if ([model isKindOfClass:NSString.class] && [model hasPrefix:@"iPad"] && DeviceID(d).length) [out addObject:d];
    }
    return out;
}

static NSArray *AllIPads(id<AwakeManager> manager) {
    NSMutableArray *all = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id d in [IPads([manager devices]) arrayByAddingObjectsFromArray:IPads([manager connectedDevices])])
        if (![seen containsObject:DeviceID(d)]) { [seen addObject:DeviceID(d)]; [all addObject:d]; }
    return [all sortedArrayUsingComparator:^NSComparisonResult(id a, id b) { return [DeviceID(a) compare:DeviceID(b)]; }];
}

static NSString *SavedTarget(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)Domain);
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("Target"), (__bridge CFStringRef)Domain));
    return [v isKindOfClass:NSString.class] && [v length] ? v : nil;
}
static void SaveTarget(NSString *target) {
    CFPreferencesSetAppValue(CFSTR("Target"), (__bridge CFStringRef)target, (__bridge CFStringRef)Domain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)Domain);
}

// An iPad on a USB cable: connect over the cable, otherwise over Wi-Fi.
static BOOL IPadOnUSB(void) {
    BOOL found = NO;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) != KERN_SUCCESS) return NO;
    io_registry_entry_t device;
    while ((device = IOIteratorNext(it))) {
        NSNumber *vendor = CFBridgingRelease(IORegistryEntryCreateCFProperty(device, CFSTR("idVendor"), kCFAllocatorDefault, 0));
        NSString *product = CFBridgingRelease(IORegistryEntryCreateCFProperty(device, CFSTR("USB Product Name"), kCFAllocatorDefault, 0));
        if (vendor.unsignedIntValue == 0x05ac && [product isKindOfClass:NSString.class] && [product containsString:@"iPad"]) found = YES;
        IOObjectRelease(device);
    }
    IOObjectRelease(it);
    return found;
}

// Full screen (no Sidecar sidebar or Touch Bar), over the cable when there is one.
static id FullScreenConfig(BOOL usb) {
    id<AwakeConfig> config = [NSClassFromString(@"SidecarDisplayConfig") new];
    if (![config respondsToSelector:@selector(setTransport:)] || ![config respondsToSelector:@selector(setShowSideBar:)]
        || ![config respondsToSelector:@selector(setShowTouchBar:)]) return nil;
    [config setTransport:usb ? 2 : 1];
    [config setShowSideBar:@NO];
    [config setShowTouchBar:@NO];
    return config;
}

static Screen ScreenOf(id device, unsigned long long *raw, BOOL *apiOK) {
    *raw = 0;
    *apiOK = device && [device respondsToSelector:NSSelectorFromString(@"status")];
    if (!*apiOK) return ScreenUnknown;
    *raw = [[device valueForKey:@"status"] unsignedLongLongValue];
    return *raw == 0 ? ScreenUnknown : ((*raw & ScreenOnBit) ? ScreenOn : ScreenOff);
}

typedef struct {
    id pad;
    BOOL found, ambiguous, apiOK, connected, otherConnected;
    Screen screen;
    unsigned long long raw;
} Reading;

static Reading Read(id<AwakeManager> manager) {
    Reading r = { nil, NO, NO, YES, NO, NO, ScreenUnknown, 0 };
    NSArray *all = AllIPads(manager), *connected = IPads([manager connectedDevices]);
    NSString *target = SavedTarget();
    id pad = nil;
    if (target) { for (id d in all) if ([DeviceID(d) isEqualToString:target]) pad = d; }
    else if (all.count == 1) pad = all.firstObject;
    else r.ambiguous = all.count > 1;
    for (id d in connected) {
        if (pad && [DeviceID(d) isEqualToString:DeviceID(pad)]) r.connected = YES;
        else r.otherConnected = YES;
    }
    if (!pad) return r;
    r.pad = pad; r.found = YES;
    r.screen = ScreenOf(pad, &r.raw, &r.apiOK);
    return r;
}

#pragma mark - virtual screen for a Mac with no other display

@protocol AwakeVirtualDisplay <NSObject>
- (id)initWithDescriptor:(id)descriptor;
- (id)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
- (void)setName:(NSString *)name;
- (void)setVendorID:(uint32_t)value;
- (void)setProductID:(uint32_t)value;
- (void)setSerialNum:(uint32_t)value;
- (void)setMaxPixelsWide:(uint32_t)value;
- (void)setMaxPixelsHigh:(uint32_t)value;
- (void)setSizeInMillimeters:(CGSize)value;
- (void)setRedPrimary:(CGPoint)value;
- (void)setGreenPrimary:(CGPoint)value;
- (void)setBluePrimary:(CGPoint)value;
- (void)setWhitePoint:(CGPoint)value;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setHiDPI:(unsigned int)value;
- (void)setModes:(NSArray *)modes;
@end

static int OnlineDisplays(CGDirectDisplayID *ids, DisplayKind *kinds, int max) {
    uint32_t count = 0;
    if (CGGetOnlineDisplayList((uint32_t)max, ids, &count) != kCGErrorSuccess) return -1;
    for (uint32_t i = 0; i < count; i++) kinds[i] = (DisplayKind){ CGDisplayVendorNumber(ids[i]), CGDisplayModelNumber(ids[i]) };
    return (int)count;
}

static BOOL MacHasNoOtherScreen(void) {
    CGDirectDisplayID ids[32]; DisplayKind kinds[32];
    int n = OnlineDisplays(ids, kinds, 32);
    return n >= 0 && NeedsAnchor(kinds, n);
}

static CGDirectDisplayID SidecarDisplay(void) {
    CGDirectDisplayID ids[32]; DisplayKind kinds[32];
    int n = OnlineDisplays(ids, kinds, 32);
    for (int i = 0; i < n; i++) if (kinds[i].vendor == SidecarVendor && kinds[i].model == SidecarModel) return ids[i];
    return 0;
}

// A 1366x1024 point (2732x2048 pixel) screen nobody sees. It only gives macOS another display,
// and is mirrored to the iPad so nothing can be left on it.
static id CreateAnchor(void) {
    id<AwakeVirtualDisplay> descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    id<AwakeVirtualDisplay> settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    Class displayClass = NSClassFromString(@"CGVirtualDisplay"), modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    SEL needed[] = { @selector(setName:), @selector(setVendorID:), @selector(setProductID:), @selector(setSerialNum:),
                     @selector(setMaxPixelsWide:), @selector(setMaxPixelsHigh:), @selector(setSizeInMillimeters:), @selector(setQueue:) };
    for (size_t i = 0; i < sizeof needed / sizeof needed[0]; i++) if (![descriptor respondsToSelector:needed[i]]) return nil;
    if (![settings respondsToSelector:@selector(setModes:)] || ![settings respondsToSelector:@selector(setHiDPI:)]
        || ![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)]
        || ![displayClass instancesRespondToSelector:@selector(applySettings:)]
        || ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) return nil;
    [descriptor setName:@"sidecar-awake"];
    [descriptor setVendorID:AnchorVendor]; [descriptor setProductID:AnchorModel]; [descriptor setSerialNum:1];
    [descriptor setMaxPixelsWide:2732]; [descriptor setMaxPixelsHigh:2048];
    [descriptor setSizeInMillimeters:CGSizeMake(263, 197)];
    if ([descriptor respondsToSelector:@selector(setWhitePoint:)]) {
        [descriptor setRedPrimary:CGPointMake(.64, .33)]; [descriptor setGreenPrimary:CGPointMake(.30, .60)];
        [descriptor setBluePrimary:CGPointMake(.15, .06)]; [descriptor setWhitePoint:CGPointMake(.3127, .3290)];
    }
    [descriptor setQueue:dispatch_get_main_queue()];
    id<AwakeVirtualDisplay> display = [(id<AwakeVirtualDisplay>)[displayClass alloc] initWithDescriptor:descriptor];
    id mode = [(id<AwakeVirtualDisplay>)[modeClass alloc] initWithWidth:1366 height:1024 refreshRate:60];
    if (!display || !mode) return nil;
    [settings setHiDPI:1];
    [settings setModes:@[mode]];
    return [display applySettings:settings] ? display : nil;
}

static BOOL MirrorAnchorTo(id anchor, CGDirectDisplayID pad) {
    CGDirectDisplayID own = [(id<AwakeVirtualDisplay>)anchor displayID];
    if (!own || !pad) return NO;
    if (CGDisplayMirrorsDisplay(own) == pad) return YES;
    CGDisplayConfigRef config = NULL;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) return NO;
    if (CGConfigureDisplayMirrorOfDisplay(config, own, pad) != kCGErrorSuccess) { CGCancelDisplayConfiguration(config); return NO; }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess;
}

#pragma mark - "connection interrupted" notices

static const char *NoticeServer = "/System/Library/CoreServices/UserNotificationCenter.app/Contents/MacOS/UserNotificationCenter";

// On-screen windows of macOS's notice dialog server, by window number.
static NSSet *NoticeWindows(pid_t *server) {
    NSMutableSet *ids = [NSMutableSet set];
    *server = 0;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (NSDictionary *w in windows) {
        if (![w[(id)kCGWindowOwnerName] isEqual:@"UserNotificationCenter"]) continue;
        pid_t pid = [w[(id)kCGWindowOwnerPID] intValue];
        char path[PROC_PIDPATHINFO_MAXSIZE] = { 0 };
        if (proc_pidpath(pid, path, sizeof path) <= 0 || strcmp(path, NoticeServer) != 0) continue;
        *server = pid;
        [ids addObject:w[(id)kCGWindowNumber]];
    }
    return ids;
}

// Close the notices that appeared since `before`, if nothing else is on screen. Returns how many were closed.
static NSUInteger CloseNewNotices(NSSet *before, BOOL *blocked) {
    pid_t server = 0;
    NSSet *now = NoticeWindows(&server);
    NSMutableSet *fresh = [now mutableCopy];
    [fresh minusSet:before ?: [NSSet set]];
    *blocked = fresh.count < now.count;
    if (!fresh.count || *blocked || !server) return 0;
    return kill(server, SIGTERM) == 0 ? fresh.count : 0;
}

static NSString *ScreenName(Screen s) { return s == ScreenOn ? @"亮屏" : s == ScreenOff ? @"灭屏" : @"未知"; }

static void Settle(double seconds) { [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]]; }

#pragma mark - run

static void Run(BOOL dryRun) {
    id<AwakeManager> manager = Manager();
    if (!manager) { Log(@"这台 Mac 上找不到随航接口（SidecarCore），不做任何事"); for (;;) sleep(86400); }
    BOOL canConnect = [manager respondsToSelector:@selector(connectToDevice:withConfig:completion:)]
        || [manager respondsToSelector:@selector(connectToDevice:completion:)];
    Log(@"sidecar-awake %s %@：iPad 亮屏自动连随航，灭屏不连%@", VERSION, dryRun ? @"观察模式（只看不连）" : @"已启动",
        canConnect || dryRun ? @"" : @"（但系统缺少连接接口，只能观察）");

    __block Machine m = { 0 };
    __block BOOL busy = NO;
    __block double busySince = 0, anchorUntil = 0;
    id anchor = nil;
    BOOL mirrored = NO;
    pid_t noticeServer = 0;
    NSSet *noticesBefore = NoticeWindows(&noticeServer);   // dialogs already up are never touched
    BOOL dropped = NO, warnedBlocked = NO, wasConnected = NO;
    double tidyAt[2] = { 0, 0 };
    BOOL lastFound = NO, lastConnected = NO, warnedAPI = NO, warnedMany = NO, lastUSB = IPadOnUSB();
    Screen lastScreen = (Screen)-1;
    NSString *lastName = nil;

    for (;;) {
        @autoreleasepool {
            Settle(1.0);
            double now = NSProcessInfo.processInfo.systemUptime;
            Reading r = Read(manager);

            if (r.ambiguous && !warnedMany) {
                Log(@"附近有多台 iPad，请运行 sidecar-awake --list 选一台：sidecar-awake --use 编号");
                warnedMany = YES;
            }
            if (!r.ambiguous) warnedMany = NO;
            if (r.found && !r.apiOK) {
                if (!warnedAPI) { Log(@"读不到 iPad 的亮灭屏状态（系统接口可能变了），为了不误点亮 iPad，暂停自动连接"); warnedAPI = YES; }
                continue;
            }
            warnedAPI = NO;

            if (r.found != lastFound || r.screen != lastScreen || r.connected != lastConnected) {
                if (r.found) {
                    lastName = DeviceName(r.pad);
                    Log(@"%@ %@，随航%@", lastName, ScreenName(r.screen), r.connected ? @"已连接" : @"未连接");
                } else if (lastFound) {
                    Log(@"%@ 不在附近了", lastName ?: @"iPad");
                }
                lastFound = r.found; lastScreen = r.screen; lastConnected = r.connected;
            }

            if (busy && now - busySince > ConnectTimeout) { busy = NO; AttemptFailed(&m, now); Log(@"连接没有回应，稍后重试"); }

            if (!r.connected) mirrored = NO;
            if (anchor && r.connected && !mirrored) {
                CGDirectDisplayID pad = SidecarDisplay();
                if (pad && MirrorAnchorTo(anchor, pad)) { mirrored = YES; Log(@"虚拟屏已镜像到 iPad，iPad 成为主屏"); }
            }
            if (anchor && !r.connected && !busy && now > anchorUntil) { anchor = nil; Log(@"随航已断开，移除虚拟屏"); }

            // Close the "connection interrupted" notices once the session is back (2 s and 10 s after).
            if (!dryRun) {
                if (wasConnected && !r.connected) dropped = YES;
                wasConnected = r.connected;
                if (r.connected && dropped && !tidyAt[0]) { tidyAt[0] = now + 2; tidyAt[1] = now + 10; dropped = NO; warnedBlocked = NO; }
                for (int i = 0; i < 2; i++) {
                    if (!tidyAt[i] || now < tidyAt[i]) continue;
                    tidyAt[i] = 0;
                    if (!r.connected) continue;
                    BOOL blocked = NO;
                    NSUInteger closed = CloseNewNotices(noticesBefore, &blocked);
                    if (closed) Log(@"随航已连回，关掉 %lu 个系统弹出的「连接中断」提示", (unsigned long)closed);
                    else if (blocked && !warnedBlocked) { warnedBlocked = YES; Log(@"屏幕上还有断开之前就在的系统对话框，提示留着不动"); }
                }
                if (r.connected && !dropped && !tidyAt[0] && !tidyAt[1]) noticesBefore = NoticeWindows(&noticeServer);
            }

            BOOL usbNow = IPadOnUSB(), cableChanged = usbNow != lastUSB;
            if (cableChanged) Log(@"iPad 数据线%@", usbNow ? @"插上了" : @"拔掉了");
            lastUSB = usbNow;
            Input in = { .screen = r.found ? r.screen : ScreenUnknown, .connected = r.connected, .otherConnected = r.otherConnected,
                         .busy = busy, .noOtherScreen = MacHasNoOtherScreen(), .cableChanged = cableChanged, .now = now };
            if (!Step(&m, in)) continue;

            NSString *name = DeviceName(r.pad);
            if (dryRun || !canConnect) {
                Log(@"→ 此时会自动连接 %@（观察模式，没有真的连）", name);
                m.armed = NO;
                continue;
            }
            if (!anchor && MacHasNoOtherScreen()) {
                anchor = CreateAnchor();
                Log(anchor ? @"这台 Mac 没有别的屏幕：先建一块看不见的虚拟屏垫底（macOS 不让 iPad 当唯一的屏幕）"
                           : @"这台 Mac 没有别的屏幕，但建虚拟屏失败，随航可能会被系统立刻断开");
            }
            anchorUntil = now + ConnectTimeout;
            BOOL usb = IPadOnUSB();
            id config = [manager respondsToSelector:@selector(connectToDevice:withConfig:completion:)] ? FullScreenConfig(usb) : nil;
            Log(@"%@ %@ → 连接随航（%@）%@", name, r.screen == ScreenOn ? @"亮屏且没连" : @"刚断开（断开时亮着）",
                config ? (usb ? @"有线" : @"无线") : @"系统默认方式",
                m.tries ? [NSString stringWithFormat:@"，第 %d 次", m.tries + 1] : @"");
            busy = YES; busySince = now;
            void (^done)(NSError *) = ^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!busy) return;   // already timed out
                    busy = NO;
                    double t = NSProcessInfo.processInfo.systemUptime;
                    if (error) {
                        AttemptFailed(&m, t);
                        Log(@"连接失败：%@%@", error.localizedDescription,
                            m.armed ? [NSString stringWithFormat:@"，%.0f 秒后重试", m.nextTry - t] : @"，先不试了，下次 iPad 亮屏再连");
                    } else {
                        Succeeded(&m, t);
                        anchorUntil = t + 15;
                        Log(@"已发起连接");
                    }
                });
            };
            if (config) [manager connectToDevice:r.pad withConfig:config completion:done];
            else [manager connectToDevice:r.pad completion:done];
        }
    }
}

#pragma mark - commands

static int List(void) {
    id<AwakeManager> manager = Manager();
    if (!manager) { puts("这台 Mac 上找不到随航接口（SidecarCore）"); return 3; }
    Settle(2.0);
    NSArray *all = AllIPads(manager), *connected = IPads([manager connectedDevices]);
    NSString *target = SavedTarget();
    if (!all.count) { puts("附近没有发现 iPad。确认两台设备登录同一 Apple 账户，并打开 Wi-Fi、蓝牙和「接力」。"); return 1; }
    for (NSUInteger i = 0; i < all.count; i++) {
        id d = all[i];
        unsigned long long raw; BOOL apiOK;
        Screen s = ScreenOf(d, &raw, &apiOK);
        BOOL on = NO;
        for (id c in connected) if ([DeviceID(c) isEqualToString:DeviceID(d)]) on = YES;
        printf("%lu. %s（%s）%s%s%s\n", (unsigned long)i + 1, DeviceName(d).UTF8String, [[d valueForKey:@"model"] UTF8String],
               ScreenName(s).UTF8String, on ? "，随航已连接" : "", [DeviceID(d) isEqualToString:target] ? "  ← 当前跟随" : "");
    }
    if (!target) printf(all.count == 1 ? "只有一台 iPad，会自动跟随它。\n" : "有多台 iPad，用 --use 编号 选一台。\n");
    return 0;
}

static int Use(const char *arg) {
    if (!strcmp(arg, "auto")) { SaveTarget(nil); puts("已改为：自动跟随附近唯一的那台 iPad"); return 0; }
    id<AwakeManager> manager = Manager();
    if (!manager) { puts("这台 Mac 上找不到随航接口（SidecarCore）"); return 3; }
    Settle(2.0);
    NSArray *all = AllIPads(manager);
    long n = strtol(arg, NULL, 10);
    if (n < 1 || n > (long)all.count) { printf("没有编号 %s，先运行 --list 看编号\n", arg); return 2; }
    SaveTarget(DeviceID(all[n - 1]));
    printf("已改为只跟随：%s\n", DeviceName(all[n - 1]).UTF8String);
    return 0;
}

static int Status(void) {
    id<AwakeManager> manager = Manager();
    if (!manager) { puts("这台 Mac 上找不到随航接口（SidecarCore）"); return 3; }
    Settle(2.0);
    Reading r = Read(manager);
    if (r.ambiguous) puts("附近有多台 iPad，还没选跟随哪台（--list / --use）");
    else if (!r.found) puts("附近没有发现要跟随的 iPad");
    else printf("%s：%s，随航%s%s\n", DeviceName(r.pad).UTF8String, ScreenName(r.screen).UTF8String, r.connected ? "已连接" : "未连接",
                r.apiOK ? "" : "（读不到亮灭屏状态，不会自动连接）");
    return 0;
}

static int SelfTest(void) {
    int failed = 0, checks = 0;
#define EXPECT(cond, why) do { checks++; if (!(cond)) { failed++; printf("FAIL %s\n", why); } } while (0)
    Input in;
#define ON(...) ((Input){ .screen = ScreenOn, __VA_ARGS__ })

    // A Mac with another screen (a MacBook, or a monitor attached).
    Machine m = { 0 };
    in = ON(.now = 0);                         EXPECT(Step(&m, in), "start with screen on, not connected: connect");
    Succeeded(&m, 0);
    in.now = 2;                                EXPECT(!Step(&m, in), "connect in progress window: wait");
    in.connected = YES; in.now = 3;            EXPECT(!Step(&m, in), "connected: nothing to do");
    in.connected = NO; in.now = 100;           EXPECT(!Step(&m, in), "other screen, dropped while on: leave it (your own disconnect)");
    in.now = 200;                              EXPECT(!Step(&m, in), "and keep leaving it");
    in.screen = ScreenUnknown; in.now = 201;   EXPECT(!Step(&m, in), "brief loss of sight: nothing");
    in.screen = ScreenOn; in.now = 205;        EXPECT(!Step(&m, in), "seen again after 4 s, still on: no reconnect");
    in.screen = ScreenOff; in.now = 210;       EXPECT(!Step(&m, in), "screen off: never connect");
    in.now = 4000;                             EXPECT(!Step(&m, in), "screen still off an hour later: never connect");
    in.screen = ScreenOn; in.now = 4001;       EXPECT(Step(&m, in), "screen turns on: connect");

    m = (Machine){ 0 };
    in = (Input){ .screen = ScreenOff };       EXPECT(!Step(&m, in), "start with screen off: no");
    in.screen = ScreenOn; in.now = 5;          EXPECT(Step(&m, in), "off -> on: connect");
    Failed(&m, 5);
    in.now = 10;                               EXPECT(!Step(&m, in), "after a failure wait 10 s");
    in.now = 15;                               EXPECT(Step(&m, in), "retry after 10 s");
    for (int i = 0; i < MaxTries; i++) Failed(&m, 15);
    in.now = 10000;                            EXPECT(!Step(&m, in), "give up after max tries");
    in.screen = ScreenOff; in.now = 10001; Step(&m, in);
    in.screen = ScreenOn;  in.now = 10002;     EXPECT(Step(&m, in), "next screen-on starts over");

    m = (Machine){ 0 };
    in = ON(.otherConnected = YES);            EXPECT(!Step(&m, in), "another iPad is connected: no");
    in = ON(.busy = YES, .now = 1);            EXPECT(!Step(&m, in), "connection already in flight: no");
    in = ON(.now = 2);                         EXPECT(Step(&m, in), "then free: connect");

    m = (Machine){ 0 };
    in = ON(.connected = YES);                 EXPECT(!Step(&m, in), "start already connected: no");
    in.connected = NO; in.now = 5;             EXPECT(!Step(&m, in), "other screen, manual disconnect: no");
    in.screen = ScreenUnknown;
    for (double t = 6; t <= 50; t += 1) { in.now = t; Step(&m, in); }
    in.screen = ScreenOn; in.now = 51;         EXPECT(Step(&m, in), "out of range 45 s, back with screen on: connect");

    // The iPad is the only screen (Mac mini): a drop while the iPad is on must reconnect.
    m = (Machine){ 0 };
    in = ON(.noOtherScreen = YES);             EXPECT(Step(&m, in), "only screen, start on: connect");
    Succeeded(&m, 0);
    in.connected = YES; in.now = 3;            Step(&m, in);
    in.connected = NO; in.now = 100;           EXPECT(!Step(&m, in), "only screen, dropped: settle for 3 s");
    in.now = 103;                              EXPECT(Step(&m, in), "only screen, dropped while on: reconnect");
    in.screen = ScreenOff; in.now = 104;       EXPECT(Step(&m, in), "only screen, lock screen went dark right after the drop: still reconnect");
    m = (Machine){ 0 };
    in = ON(.connected = YES, .noOtherScreen = YES); Step(&m, in);
    in.connected = NO; in.now = 10;            EXPECT(!Step(&m, in), "only screen, a 10 s session dropped: settle");
    in.now = 13;                               EXPECT(Step(&m, in), "only screen, short session dropped: first retry within the lock-screen window");

    // Cable pulled out during a session (the 2026-12-12 13:12 case): reconnect over Wi-Fi.
    m = (Machine){ 0 };
    in = ON(.connected = YES);                 Step(&m, in);
    in.cableChanged = YES; in.now = 100;       EXPECT(!Step(&m, in), "cable pulled, session not gone yet: wait");
    in.cableChanged = NO; in.connected = NO; in.now = 102;
                                               EXPECT(!Step(&m, in), "session ended by the cable: settle first");
    in.now = 105;                              EXPECT(Step(&m, in), "session ended by the cable: reconnect the other way");
    in.noOtherScreen = YES; m = (Machine){ 0 };
    in = ON(.connected = YES, .noOtherScreen = YES); Step(&m, in);
    in.cableChanged = YES; in.connected = NO; in.now = 50;
                                               EXPECT(!Step(&m, in), "only screen, cable pulled and dropped in one poll: settle");
    in.cableChanged = NO; in.now = 53;         EXPECT(Step(&m, in), "only screen, cable pulled: reconnect over Wi-Fi");

    // Cable pulled (2026-12-12 13:27): the iPad needs ~30 s before it takes a wireless session and its
    // lock screen goes dark ~14 s after the drop. Keep retrying for 90 s anyway.
    m = (Machine){ 0 };
    in = ON(.connected = YES, .noOtherScreen = YES); Step(&m, in);
    in.cableChanged = YES; in.now = 100;       Step(&m, in);
    in.cableChanged = NO; in.connected = NO; in.now = 103;
                                               Step(&m, in);
    in.now = 106;                              EXPECT(Step(&m, in), "cable pulled: first wireless try");
    AttemptFailed(&m, 107);
    in.screen = ScreenOff; in.now = 117;       EXPECT(Step(&m, in), "lock screen went dark by itself after the drop: keep retrying");
    AttemptFailed(&m, 118);
    in.now = 123;                              EXPECT(Step(&m, in), "retry every 5 s while rescuing");
    AttemptFailed(&m, 124);
    in.now = 200;                              EXPECT(!Step(&m, in), "90 s after the drop, a dark iPad is left alone");
    in.connected = YES; in.screen = ScreenOn; in.now = 300; Step(&m, in);
    EXPECT(m.rescueUntil == 0, "a working session ends the rescue");

    // You turned the iPad off yourself, then the session dropped (the overnight case): never relight it.
    m = (Machine){ 0 };
    in = ON(.connected = YES, .noOtherScreen = YES); Step(&m, in);
    in.screen = ScreenOff; in.now = 10;        Step(&m, in);
    in.connected = NO; in.now = 5000;          EXPECT(!Step(&m, in), "dark when the session dropped: no reconnect");
    in.now = 5010;                             EXPECT(!Step(&m, in), "and still none later");

    // Cable plugged back in while the iPad is on and not connected: connect.
    m = (Machine){ 0 };
    in = ON(.connected = YES);                 Step(&m, in);
    in.connected = NO; in.now = 100;           EXPECT(!Step(&m, in), "other screen, manual disconnect: leave it");
    in.cableChanged = YES; in.now = 150;       EXPECT(!Step(&m, in), "cable plugged in: settle first");
    in.cableChanged = NO; in.now = 153;        EXPECT(Step(&m, in), "cable plugged in while on: connect");
    m = (Machine){ 0 };
    in = (Input){ .screen = ScreenOff, .cableChanged = YES, .now = 10 };
                                               EXPECT(!Step(&m, in), "cable plugged into a dark iPad: never connect");

    // Only screen, but the session keeps dying right after connecting: back off and give up.
    m = (Machine){ 0 };
    int attempts = 0; double t = 0;
    in = ON(.noOtherScreen = YES);
    if (Step(&m, in)) attempts++;
    for (int i = 0; i < 20; i++) {
        in.connected = YES; in.now = t + 1; Step(&m, in);
        in.connected = NO;  in.now = t + 6; Step(&m, in);
        if (!m.armed) break;
        t = m.nextTry; in.now = t;
        if (Step(&m, in)) attempts++;
    }
    EXPECT(!m.armed && attempts <= MaxTries + 1, "only screen, session keeps dropping: back off, then give up");
#undef ON

    DisplayKind headless[] = { { PlaceholderVendor, PlaceholderModel } };
    DisplayKind padOnly[] = { { SidecarVendor, SidecarModel } };
    DisplayKind padAndOurs[] = { { SidecarVendor, SidecarModel }, { AnchorVendor, AnchorModel } };
    DisplayKind withMonitor[] = { { PlaceholderVendor, PlaceholderModel }, { 0x10ac, 0xa0c4 } };
    DisplayKind laptop[] = { { 0x610, 0xa053 }, { SidecarVendor, SidecarModel } };
    EXPECT(NeedsAnchor(NULL, 0), "no display at all: needs a virtual screen");
    EXPECT(NeedsAnchor(headless, 1), "headless stand-in only: needs a virtual screen");
    EXPECT(NeedsAnchor(padOnly, 1), "only the iPad: needs a virtual screen");
    EXPECT(NeedsAnchor(padAndOurs, 2), "iPad plus our own virtual screen: still counts as none");
    EXPECT(!NeedsAnchor(withMonitor, 2), "a real monitor: no virtual screen");
    EXPECT(!NeedsAnchor(laptop, 2), "a built-in screen: no virtual screen");

    // Values read from a real iPad: screen off 0x880302, on 0x8000880302, on with USB 0x8001880306.
    EXPECT(!(0x880302ULL & ScreenOnBit) && (0x8000880302ULL & ScreenOnBit) && (0x8001880306ULL & ScreenOnBit), "screen bit");
#undef EXPECT
    printf("selftest: %s (%d checks)\n", failed ? "FAILED" : "ok", checks);
    return failed ? 1 : 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        NSString *mode = argc > 1 ? @(argv[1]) : @"";
        if ([mode isEqual:@"--selftest"]) return SelfTest();
        if ([mode isEqual:@"--status"]) return Status();
        if ([mode isEqual:@"--list"]) return List();
        if ([mode isEqual:@"--use"] && argc > 2) return Use(argv[2]);
        if ([mode isEqual:@"--version"]) { puts(VERSION); return 0; }
        if ([mode isEqual:@"--watch"]) { LogToFile = NO; Run(YES); }
        if (!mode.length) Run(NO);
        fprintf(stderr, "用法：%s [--watch | --list | --use 编号|auto | --status | --selftest | --version]\n", argv[0]);
        return 2;
    }
}
