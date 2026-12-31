// Toolbox Agent
// 常驻后台宿主：只编译/授权一次；具体功能由 ~/.config/toolbox/scripts/*.js 提供，
// 在宿主进程内用 JavaScriptCore 执行，共享宿主的辅助功能权限。
// 事件：CGEventTap(listenOnly) 监听鼠标左/右键、键盘按下，按需分发到已启用脚本。
// 日志：~/Library/Logs/Toolbox.log

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <JavaScriptCore/JavaScriptCore.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static FILE *gLog = NULL;
static NSString *gConfigDir = nil;
static NSString *gScriptsDir = nil;
static dispatch_queue_t gWorkQueue = NULL;

static AXUIElementRef gDockApp = NULL;
static pid_t gDockPID = 0;
static CFMachPortRef gTap = NULL;
static CFRunLoopSourceRef gTapSource = NULL;

// 键盘锁定（清洁模式）状态
static CFMachPortRef gKbTap = NULL;
static CFRunLoopSourceRef gKbTapSource = NULL;
static bool gKbLocked = false;
static NSString *gKbLockOwner = nil;
static bool gKbEscDown = false;
static double gKbEscDownAt = 0;
static NSString *gCurrentFeatureId = nil;

static void reloadOnMainThread(void);

static JSContext *gCtx = nil;

// 在后方定义（窗口监听部分），供 JS API 注入使用
static bool quitApp(pid_t pid);
static int windowCountForPid(pid_t pid);

// 鼠标按下时记录的上下文（此时点击尚未被 Dock 处理，前台应用即被点击图标对应的应用）
static bool gPendingValid = false;
static double gPendingX = 0, gPendingY = 0;
static NSDictionary *gPendingFront = nil;

// 鼠标松开后稍等片刻再处理，确保 Dock 已完成本次点击的原生处理
static const double kPostClickDelay = 0.05;

// ---------------------------------------------------------------------------
// 日志与路径

static void logmsg(const char *fmt, ...) {
    if (!gLog) return;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tmv;
    localtime_r(&ts.tv_sec, &tmv);
    char tbuf[32];
    strftime(tbuf, sizeof(tbuf), "%H:%M:%S", &tmv);
    fprintf(gLog, "%s.%03ld ", tbuf, ts.tv_nsec / 1000000);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(gLog, fmt, ap);
    va_end(ap);
    fputc('\n', gLog);
    fflush(gLog);
}

static void openLog(void) {
    const char *home = getenv("HOME");
    if (!home) home = "/tmp";
    char path[1024];
    snprintf(path, sizeof(path), "%s/Library/Logs/Toolbox.log", home);
    gLog = fopen(path, "a");
    if (!gLog) gLog = fopen("/tmp/Toolbox.log", "a");
}

static void writeStatus(bool trusted, bool ready) {
    NSDictionary *d = @{ @"pid": @(getpid()), @"trusted": @(trusted), @"ready": @(ready),
                         @"time": @([[NSDate date] timeIntervalSince1970]) };
    NSData *jd = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    [jd writeToFile:[gConfigDir stringByAppendingPathComponent:@"status.json"] atomically:YES];
}

// ---------------------------------------------------------------------------
// 辅助功能（AX）工具

static CFStringRef copyStringAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef v = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &v) == kAXErrorSuccess && v) {
        if (CFGetTypeID(v) == CFStringGetTypeID()) return (CFStringRef)v;
        CFRelease(v);
    }
    return NULL;
}

static void copyStringAttrC(AXUIElementRef el, CFStringRef attr, char *buf, size_t n) {
    buf[0] = '\0';
    CFStringRef s = copyStringAttr(el, attr);
    if (!s) return;
    CFStringGetCString(s, buf, (CFIndex)n, kCFStringEncodingUTF8);
    CFRelease(s);
}

static bool copyFrame(AXUIElementRef el, CGRect *out) {
    CFTypeRef pv = NULL, sv = NULL;
    CGPoint p = {0, 0};
    CGSize s = {0, 0};
    bool ok = false;
    if (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pv) == kAXErrorSuccess && pv) {
        AXValueGetValue((AXValueRef)pv, kAXValueCGPointType, &p);
        CFRelease(pv);
        if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &sv) == kAXErrorSuccess && sv) {
            AXValueGetValue((AXValueRef)sv, kAXValueCGSizeType, &s);
            CFRelease(sv);
            *out = CGRectMake(p.x, p.y, s.width, s.height);
            ok = true;
        }
    }
    return ok;
}

static pid_t findDockPID(void) {
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes <= 0) return 0;
    pid_t *pids = malloc((size_t)bytes);
    if (!pids) return 0;
    bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, bytes);
    if (bytes <= 0) { free(pids); return 0; }
    int count = bytes / (int)sizeof(pid_t);
    pid_t dock = 0;
    for (int i = 0; i < count; i++) {
        if (pids[i] <= 0) continue;
        char name[64] = {0};
        if (proc_name(pids[i], name, sizeof(name)) <= 0) continue;
        if (strcmp(name, "Dock") == 0) { dock = pids[i]; break; }
    }
    free(pids);
    return dock;
}

static bool setupDockElement(void) {
    pid_t pid = findDockPID();
    if (pid <= 0) return false;
    if (gDockApp) { CFRelease(gDockApp); gDockApp = NULL; }
    gDockPID = pid;
    gDockApp = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(gDockApp, 0.25f);
    return gDockApp != NULL;
}

static void collectDockItems(AXUIElementRef el, int depth, CFMutableArrayRef out) {
    if (depth > 6) return;
    CFStringRef role = copyStringAttr(el, kAXRoleAttribute);
    bool isItem = role && CFEqual(role, CFSTR("AXDockItem"));
    if (role) CFRelease(role);
    if (isItem) { CFArrayAppendValue(out, el); return; }
    CFTypeRef children = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children) == kAXErrorSuccess && children) {
        if (CFGetTypeID(children) == CFArrayGetTypeID()) {
            CFIndex n = CFArrayGetCount(children);
            for (CFIndex i = 0; i < n; i++) {
                AXUIElementRef c = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
                if (c) collectDockItems(c, depth + 1, out);
            }
        }
        CFRelease(children);
    }
}

// 返回点击坐标命中的 Dock 项信息；未命中返回 nil
static NSDictionary *dockItemAtPoint(double x, double y) {
    if (!gDockApp && !setupDockElement()) return nil;

    AXUIElementRef item = NULL;   // owned
    AXUIElementRef el = NULL;
    AXError he = AXUIElementCopyElementAtPosition(gDockApp, (float)x, (float)y, &el);
    if (he == kAXErrorSuccess && el) {
        AXUIElementRef cur = CFRetain(el);
        CFRelease(el);
        for (int depth = 0; depth < 5; depth++) {
            char role[64];
            copyStringAttrC(cur, kAXRoleAttribute, role, sizeof(role));
            if (strcmp(role, "AXDockItem") == 0) { item = cur; break; }
            CFTypeRef parent = NULL;
            if (AXUIElementCopyAttributeValue(cur, kAXParentAttribute, &parent) != kAXErrorSuccess || !parent) {
                CFRelease(cur);
                cur = NULL;
                break;
            }
            CFRelease(cur);
            cur = (AXUIElementRef)parent;
        }
        if (!item && cur) CFRelease(cur);
    }

    if (!item) {
        CFMutableArrayRef items = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        collectDockItems(gDockApp, 0, items);
        CFIndex n = CFArrayGetCount(items);
        for (CFIndex i = 0; i < n; i++) {
            AXUIElementRef it = (AXUIElementRef)CFArrayGetValueAtIndex(items, i);
            CGRect f;
            if (!copyFrame(it, &f)) continue;
            if (x >= f.origin.x && x <= f.origin.x + f.size.width &&
                y >= f.origin.y && y <= f.origin.y + f.size.height) {
                item = (AXUIElementRef)CFRetain(it);
                break;
            }
        }
        CFRelease(items);
    }
    if (!item) return nil;

    char title[256], sub[64], role[64];
    copyStringAttrC(item, kAXTitleAttribute, title, sizeof(title));
    copyStringAttrC(item, kAXSubroleAttribute, sub, sizeof(sub));
    copyStringAttrC(item, kAXRoleAttribute, role, sizeof(role));
    CGRect f = CGRectZero;
    copyFrame(item, &f);
    CFRelease(item);

    return @{ @"role": [NSString stringWithUTF8String:role] ?: @"",
              @"subrole": [NSString stringWithUTF8String:sub] ?: @"",
              @"title": [NSString stringWithUTF8String:title] ?: @"",
              @"x": @(f.origin.x), @"y": @(f.origin.y),
              @"width": @(f.size.width), @"height": @(f.size.height) };
}

static NSDictionary *appInfoFor(NSRunningApplication *ra) {
    if (!ra) return @{ @"pid": @0, @"name": @"", @"proc": @"", @"bundleId": @"" };
    pid_t pid = ra.processIdentifier;
    char pbuf[64] = {0};
    if (pid > 0) proc_name(pid, pbuf, sizeof(pbuf));
    return @{ @"pid": @(pid),
              @"name": ra.localizedName ?: @"",
              @"proc": [NSString stringWithUTF8String:pbuf] ?: @"",
              @"bundleId": ra.bundleIdentifier ?: @"" };
}

static NSDictionary *frontAppInfo(void) {
    return appInfoFor([[NSWorkspace sharedWorkspace] frontmostApplication]);
}

// 隐藏整个应用（与 ⌘H 等效）；返回是否成功
static bool hideApp(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (app) {
        AXUIElementSetMessagingTimeout(app, 0.25f);
        AXError he = AXUIElementSetAttributeValue(app, kAXHiddenAttribute, kCFBooleanTrue);
        CFRelease(app);
        if (he == kAXErrorSuccess) { logmsg("hideApp pid=%d ok", pid); return true; }
        logmsg("hideApp pid=%d AXHidden err=%d, fallback", pid, (int)he);
    }
    NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    BOOL ok = ra ? [ra hide] : NO;
    logmsg("hideApp pid=%d fallback=%d", pid, (int)ok);
    return ok == YES;
}

// 最小化应用所有可见、非全屏窗口；返回最小化数量，失败 -1
static int minimizeApp(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return -1;
    AXUIElementSetMessagingTimeout(app, 0.25f);
    CFTypeRef windows = NULL;
    AXError we = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows);
    if (we != kAXErrorSuccess || !windows) {
        logmsg("minimizeApp pid=%d AXWindows err=%d", pid, (int)we);
        CFRelease(app);
        return -1;
    }
    int n = 0;
    if (CFGetTypeID(windows) == CFArrayGetTypeID()) {
        CFIndex cnt = CFArrayGetCount(windows);
        for (CFIndex i = 0; i < cnt; i++) {
            AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(windows, i);
            if (!w) continue;
            CFTypeRef mv = NULL, fv = NULL;
            bool isMin = false, isFull = false;
            if (AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute, &mv) == kAXErrorSuccess && mv) {
                if (CFGetTypeID(mv) == CFBooleanGetTypeID()) isMin = CFBooleanGetValue((CFBooleanRef)mv);
                CFRelease(mv);
            }
            if (AXUIElementCopyAttributeValue(w, CFSTR("AXFullScreen"), &fv) == kAXErrorSuccess && fv) {
                if (CFGetTypeID(fv) == CFBooleanGetTypeID()) isFull = CFBooleanGetValue((CFBooleanRef)fv);
                CFRelease(fv);
            }
            if (isMin || isFull) continue;
            if (AXUIElementSetAttributeValue(w, kAXMinimizedAttribute, kCFBooleanTrue) == kAXErrorSuccess) n++;
        }
    }
    CFRelease(windows);
    CFRelease(app);
    logmsg("minimizeApp pid=%d minimized=%d", pid, n);
    return n;
}

// ---------------------------------------------------------------------------
// 蓝牙电源控制
// 通过 LaunchServices 启动辅助应用 ToolboxBT.app 执行 IOBluetooth 私有接口；
// 本进程不是 LaunchServices 启动的，直接调用会被系统以 SIGABRT 中止。

static NSString *bluetoothHelperPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Toolbox/ToolboxBT.app"];
}

static NSString *bluetoothResultPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".config/toolbox/bt_result.json"];
}

// cmd: @"get" 或 @"set"；value: 0/1；返回蓝牙状态 0/1，失败 -1
static int runBluetoothHelper(NSString *cmd, int value, double timeoutSec) {
    static NSLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [[NSLock alloc] init]; });
    if (![lock lockBeforeDate:[NSDate dateWithTimeIntervalSinceNow:timeoutSec + 1.0]]) return -1;
    int result = -1;
    @try {
        NSString *helper = bluetoothHelperPath();
        NSString *resPath = bluetoothResultPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:helper]) {
            logmsg("bluetooth helper missing: %s", helper.UTF8String);
            return -1;
        }
        [fm removeItemAtPath:resPath error:nil];
        // 用命令文件传参（macOS 26 上 open --args 的参数不会传给被启动的应用）
        NSString *cmdPath = [NSHomeDirectory() stringByAppendingPathComponent:@".config/toolbox/bt_cmd.json"];
        NSDictionary *cmdObj = @{ @"cmd": cmd, @"value": @(value) };
        NSData *cmdData = [NSJSONSerialization dataWithJSONObject:cmdObj options:0 error:nil];
        if (![cmdData writeToFile:cmdPath atomically:YES]) {
            logmsg("bluetooth cmd file write failed");
            return -1;
        }
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
        task.arguments = @[ @"-g", @"-n", helper ];
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            logmsg("bluetooth helper launch failed: %s", err.localizedDescription.UTF8String ?: "");
            return -1;
        }
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSec];
        while ([deadline timeIntervalSinceNow] > 0) {
            if ([fm fileExistsAtPath:resPath]) {
                NSData *d = [NSData dataWithContentsOfFile:resPath];
                id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"ok"] boolValue]) {
                    result = [obj[@"power"] intValue];
                }
                break;
            }
            usleep(50000);
        }
    } @finally {
        [lock unlock];
    }
    return result;
}

// 返回 1=开, 0=关, -1=不可用
static int bluetoothPower(void) {
    return runBluetoothHelper(@"get", 0, 2.5);
}

// 设置蓝牙电源并等待状态生效；返回是否达到目标状态
static bool setBluetoothPower(bool on) {
    int target = on ? 1 : 0;
    return runBluetoothHelper(@"set", target, 4.5) == target;
}

// ---------------------------------------------------------------------------
// 键盘锁定（清洁模式）
// 开启时创建一个 active 的 CGEventTap，吞掉全部键盘事件（keyDown/keyUp/flagsChanged）；
// 鼠标/触控板事件不受影响，用于在面板中关闭开关解锁。
// 紧急解锁：长按 Esc 3 秒（期间键盘事件仍被吞掉，但第三个秒数会被检测到）。

static void keyboardLockTeardown(void) {
    if (gKbTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), gKbTapSource, kCFRunLoopCommonModes);
        CFRelease(gKbTapSource);
        gKbTapSource = NULL;
    }
    if (gKbTap) {
        CGEventTapEnable(gKbTap, false);
        CFMachPortInvalidate(gKbTap);
        CFRelease(gKbTap);
        gKbTap = NULL;
    }
}

// 把 features.json 中某项写为指定开关状态（紧急解锁用）
static void setFeatureEnabledInConfig(NSString *featureId, bool enabled) {
    if (!featureId.length) return;
    NSString *path = [gConfigDir stringByAppendingPathComponent:@"features.json"];
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    NSData *d = [NSData dataWithContentsOfFile:path];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if ([obj isKindOfClass:[NSDictionary class]]) dict = [obj mutableCopy];
    dict[featureId] = @(enabled);
    NSData *out = [NSJSONSerialization dataWithJSONObject:dict
                                                  options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys)
                                                    error:nil];
    [out writeToFile:path atomically:YES];
}

static void keyboardEmergencyUnlock(void) {
    if (!gKbLocked) return;
    gKbLocked = false;
    gKbEscDown = false;
    NSString *owner = gKbLockOwner;
    gKbLockOwner = nil;
    logmsg("cleaning mode: emergency unlock (Esc held 3s)");
    dispatch_async(dispatch_get_main_queue(), ^{
        keyboardLockTeardown();
        if (owner.length) setFeatureEnabledInConfig(owner, false);
        reloadOnMainThread();
    });
}

static CGEventRef kbLockCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *userInfo) {
    (void)proxy; (void)userInfo;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        logmsg("keyboard lock tap disabled (type=%d), re-enabling", (int)type);
        if (gKbTap) CGEventTapEnable(gKbTap, true);
        return NULL;
    }
    if ((type == kCGEventKeyDown || type == kCGEventKeyUp) && event) {
        int64_t code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (code == 53) { // Esc
            double now = CFAbsoluteTimeGetCurrent();
            if (type == kCGEventKeyDown) {
                BOOL repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
                if (!repeat) {
                    gKbEscDown = true;
                    gKbEscDownAt = now;
                } else if (gKbEscDown && now - gKbEscDownAt >= 3.0) {
                    keyboardEmergencyUnlock();
                }
            } else if (gKbEscDown) {
                if (now - gKbEscDownAt >= 3.0) keyboardEmergencyUnlock();
                gKbEscDown = false;
            }
        }
    }
    return NULL; // 吞掉所有键盘事件
}

static bool setKeyboardLocked(bool on) {
    if (on == gKbLocked) return true;
    if (!on) {
        gKbLocked = false;
        gKbEscDown = false;
        gKbLockOwner = nil;
        keyboardLockTeardown();
        logmsg("keyboard lock: off");
        return true;
    }
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
                       CGEventMaskBit(kCGEventFlagsChanged);
    CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
                                         kCGEventTapOptionDefault, mask, kbLockCallback, NULL);
    if (!tap) {
        logmsg("keyboard lock: CGEventTapCreate failed");
        return false;
    }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    gKbTap = tap;
    gKbTapSource = src;
    gKbLocked = true;
    gKbEscDown = false;
    gKbLockOwner = gCurrentFeatureId ? [gCurrentFeatureId copy] : nil;
    logmsg("keyboard lock: on (owner=%s)", gKbLockOwner.UTF8String ?: "");
    return true;
}

// ---------------------------------------------------------------------------
// JS 引擎：加载脚本、注册功能、分发事件

static const char *kBootstrapJS =
    "var __registry = [];\n"
    "var __enabled = {};\n"
    "var toolbox = toolbox || {};\n"
    "toolbox.registerFeature = function (def) {\n"
    "  if (!def || typeof def.id !== 'string' || !def.id) { toolbox.log('registerFeature: missing id'); return; }\n"
    "  __registry.push(def);\n"
    "};\n"
    "function __dispatch(name, payload) {\n"
    "  for (var i = 0; i < __registry.length; i++) {\n"
    "    var f = __registry[i];\n"
    "    if (!__enabled[f.id]) continue;\n"
    "    var fn = f.on && f.on[name];\n"
    "    if (typeof fn !== 'function') continue;\n"
    "    try { fn(payload || {}); }\n"
    "    catch (e) { toolbox.log('feature ' + f.id + ' error: ' + e + (e && e.stack ? ' | ' + e.stack : '')); }\n"
    "  }\n"
    "}\n"
    "function __dispatchFeature(id, name) {\n"
    "  for (var i = 0; i < __registry.length; i++) {\n"
    "    var f = __registry[i];\n"
    "    if (f.id !== id) continue;\n"
    "    var fn = f.on && f.on[name];\n"
    "    if (typeof fn !== 'function') return;\n"
    "    try { fn({}); }\n"
    "    catch (e) { toolbox.log('feature ' + f.id + ' ' + name + ' error: ' + e); }\n"
    "    return;\n"
    "  }\n"
    "}\n"
    "function __registryJSON() {\n"
    "  return JSON.stringify(__registry.map(function (f) {\n"
    "    return { id: f.id, name: f.name || f.id, description: f.description || '', group: f.group || '', defaultEnabled: !!f.defaultEnabled };\n"
    "  }));\n"
    "}\n";

static void dispatchEvent(NSString *name, NSDictionary *payload) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gCtx) return;
        JSValue *fn = gCtx[@"__dispatch"];
        if (!fn || fn.isUndefined) return;
        [fn callWithArguments:@[ name, payload ?: @{} ]];
    });
}

// 仅在主线程调用：立即执行脚本（用于系统即将睡眠等必须同步完成的场景）
static void dispatchEventSync(NSString *name, NSDictionary *payload) {
    if (!gCtx) return;
    JSValue *fn = gCtx[@"__dispatch"];
    if (!fn || fn.isUndefined) return;
    [fn callWithArguments:@[ name, payload ?: @{} ]];
}

static void loadFeatures(void) {
    // 每次重建 JSContext（脚本重载 = 重新执行全部脚本）
    // 注意：AX/Dock 相关查询仍由各监听器在后台队列完成；JS 一律在主线程执行。
    JSContext *ctx = [[JSContext alloc] init];
    gCtx = ctx;
    __weak JSContext *weakCtx = ctx;
    ctx.exceptionHandler = ^(JSContext *c, JSValue *e) {
        (void)weakCtx;
        logmsg("JS exception: %s", [[e toString] UTF8String]);
    };

    [ctx evaluateScript:[NSString stringWithUTF8String:kBootstrapJS]];

    JSValue *tb = ctx[@"toolbox"];
    tb[@"log"] = ^(NSString *s) { logmsg("JS: %s", s.UTF8String ?: ""); };
    tb[@"hideApp"] = ^BOOL(NSNumber *p) { return hideApp(p.intValue); };
    tb[@"minimizeApp"] = ^NSNumber *(NSNumber *p) { return @(minimizeApp(p.intValue)); };
    tb[@"quitApp"] = ^BOOL(NSNumber *p) { return quitApp(p.intValue); };
    tb[@"windowCount"] = ^NSNumber *(NSNumber *p) { return @(windowCountForPid(p.intValue)); };
    tb[@"bluetoothPower"] = ^NSNumber *{ return @(bluetoothPower()); };
    tb[@"setBluetoothPower"] = ^BOOL(NSNumber *p) { return setBluetoothPower(p.boolValue); };
    tb[@"setKeyboardLocked"] = ^BOOL(NSNumber *p) { return setKeyboardLocked(p.boolValue); };
    tb[@"keyboardLocked"] = ^NSNumber *{ return @(gKbLocked); };
    tb[@"frontApp"] = ^NSDictionary *{ return frontAppInfo(); };
    tb[@"dockItemAt"] = ^NSDictionary *(NSNumber *x, NSNumber *y) {
        return dockItemAtPoint(x.doubleValue, y.doubleValue);
    };
    ctx[@"__configDir"] = gConfigDir;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *files = [fm contentsOfDirectoryAtPath:gScriptsDir error:nil];
    files = [files sortedArrayUsingSelector:@selector(compare:)];
    int loaded = 0;
    for (NSString *f in files) {
        if (![f.pathExtension isEqualToString:@"js"]) continue;
        NSString *path = [gScriptsDir stringByAppendingPathComponent:f];
        NSError *err = nil;
        NSString *src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err];
        if (!src) {
            logmsg("script read failed %s: %s", f.UTF8String, err.localizedDescription.UTF8String);
            continue;
        }
        [ctx evaluateScript:src withSourceURL:[NSURL fileURLWithPath:path]];
        loaded++;
    }

    // 读取 features.json（id -> bool），未列出的用 defaultEnabled
    NSMutableDictionary *featuresDict = [NSMutableDictionary dictionary];
    NSData *fd = [NSData dataWithContentsOfFile:[gConfigDir stringByAppendingPathComponent:@"features.json"]];
    if (fd) {
        id obj = [NSJSONSerialization JSONObjectWithData:fd options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) featuresDict = [obj mutableCopy];
    }

    NSString *regJSON = [[ctx evaluateScript:@"__registryJSON()"] toString];
    NSArray *reg = @[];
    if (regJSON.length) {
        id obj = [NSJSONSerialization JSONObjectWithData:[regJSON dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if ([obj isKindOfClass:[NSArray class]]) reg = obj;
    }

    NSMutableDictionary *enabled = [NSMutableDictionary dictionary];
    NSMutableArray *merged = [NSMutableArray array];
    NSMutableSet *groupOn = [NSMutableSet set];
    BOOL mutated = NO;
    for (NSDictionary *d in reg) {
        NSString *fid = d[@"id"];
        if (![fid isKindOfClass:[NSString class]] || fid.length == 0) continue;
        NSString *grp = [d[@"group"] isKindOfClass:[NSString class]] ? d[@"group"] : @"";
        BOOL on = featuresDict[fid] ? [featuresDict[fid] boolValue] : [d[@"defaultEnabled"] boolValue];
        // 互斥组：同一 group 内只允许一项开启（按注册顺序保留第一个）
        if (on && grp.length > 0) {
            if ([groupOn containsObject:grp]) { on = NO; mutated = YES; }
            else [groupOn addObject:grp];
        }
        enabled[fid] = @(on);
        [merged addObject:@{ @"id": fid,
                             @"name": d[@"name"] ?: fid,
                             @"description": d[@"description"] ?: @"",
                             @"group": grp,
                             @"enabled": @(on) }];
    }
    ctx[@"__enabled"] = enabled;

    // 生命周期回调：按最终开关状态通知每个功能（enable / disable）
    JSValue *dispatchFeature = ctx[@"__dispatchFeature"];
    for (NSDictionary *d in reg) {
        NSString *fid = d[@"id"];
        if (![fid isKindOfClass:[NSString class]] || fid.length == 0) continue;
        BOOL on = [enabled[fid] boolValue];
        gCurrentFeatureId = fid;
        [dispatchFeature callWithArguments:@[ fid, on ? @"enable" : @"disable" ]];
        gCurrentFeatureId = nil;
    }

    if (mutated) {
        NSMutableDictionary *fixed = [featuresDict mutableCopy];
        for (NSDictionary *m in merged) fixed[m[@"id"]] = m[@"enabled"];
        NSData *fd2 = [NSJSONSerialization dataWithJSONObject:fixed options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys) error:nil];
        [fd2 writeToFile:[gConfigDir stringByAppendingPathComponent:@"features.json"] atomically:YES];
        logmsg("normalized mutually-exclusive features in features.json");
    }

    NSData *jd = [NSJSONSerialization dataWithJSONObject:merged options:NSJSONWritingPrettyPrinted error:nil];
    [jd writeToFile:[gConfigDir stringByAppendingPathComponent:@"registry.json"] atomically:YES];

    NSUInteger onCount = 0;
    for (NSNumber *v in enabled.allValues) if (v.boolValue) onCount++;
    logmsg("loaded %d script file(s), %lu feature(s), %lu enabled", loaded, (unsigned long)merged.count, (unsigned long)onCount);
}

static void reloadOnMainThread(void) {
    // 触发重载前清除旧上下文，避免在旧 JS 执行栈内重复创建
    gCtx = nil;
    loadFeatures();
}

// ---------------------------------------------------------------------------
// 应用窗口监听：检测「最后一个窗口被关闭」并派发 lastWindowClosed 事件

@interface AppWatch : NSObject {
@public
    pid_t _pid;
    AXUIElementRef _app;
    AXObserverRef _observer;
}
@property (atomic, assign) BOOL reportedClosed;
@end
@implementation AppWatch
@end

static NSMutableDictionary<NSNumber *, AppWatch *> *gWatches = nil;
static NSMutableArray *gWorkspaceTokens = nil;

// 查询应用的窗口数量（AXWindows 数组长度）；失败返回 -1
static int windowCountForPid(pid_t pid) {
    if (pid <= 0) return -1;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return -1;
    AXUIElementSetMessagingTimeout(app, 0.25f);
    CFTypeRef windows = NULL;
    AXError e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows);
    CFRelease(app);
    if (e != kAXErrorSuccess || !windows) return -1;
    int n = -1;
    if (CFGetTypeID(windows) == CFArrayGetTypeID()) n = (int)CFArrayGetCount(windows);
    CFRelease(windows);
    return n;
}

// 在辅助功能菜单树里找「退出」项（⌘Q，仅 Command 修饰键）
static AXUIElementRef findQuitMenuItem(AXUIElementRef el, int depth) {
    if (depth > 6) return NULL;
    CFStringRef role = copyStringAttr(el, kAXRoleAttribute);
    bool isItem = role && CFEqual(role, CFSTR("AXMenuItem"));
    if (role) CFRelease(role);
    if (isItem) {
        bool match = false;
        CFStringRef ch = copyStringAttr(el, kAXMenuItemCmdCharAttribute);
        if (ch) {
            if (CFStringGetLength(ch) == 1) {
                UniChar c = CFStringGetCharacterAtIndex(ch, 0);
                if (c == 'q' || c == 'Q') match = true;
            }
            CFRelease(ch);
        }
        if (match) {
            int mods = -1;
            CFTypeRef mv = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXMenuItemCmdModifiersAttribute, &mv) == kAXErrorSuccess && mv) {
                if (CFGetTypeID(mv) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)mv, kCFNumberIntType, &mods);
                CFRelease(mv);
            }
            // modifiers == 0 表示只有 Command（kAXMenuItemModifierNoCommand = 1 等其他值均不算）
            if (mods == 0) return (AXUIElementRef)CFRetain(el);
        }
    }
    AXUIElementRef found = NULL;
    CFTypeRef children = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children) == kAXErrorSuccess && children) {
        if (CFGetTypeID(children) == CFArrayGetTypeID()) {
            CFIndex n = CFArrayGetCount(children);
            for (CFIndex i = 0; i < n && !found; i++) {
                AXUIElementRef c = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
                if (c) found = findQuitMenuItem(c, depth + 1);
            }
        }
        CFRelease(children);
    }
    return found;
}

// 优雅退出应用：优先通过辅助功能点击菜单「退出」（等效 ⌘Q 菜单，不依赖 Apple Events 自动化权限），
// 失败时回退到 NSRunningApplication terminate。返回是否已发出。
static bool quitApp(pid_t pid) {
    if (pid <= 0 || pid == getpid()) return false;
    NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!ra || ra.isTerminated) return false;

    AXUIElementRef app = AXUIElementCreateApplication(pid);
    bool pressed = false;
    if (app) {
        AXUIElementSetMessagingTimeout(app, 0.25f);
        CFTypeRef mb = NULL;
        if (AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &mb) == kAXErrorSuccess && mb) {
            AXUIElementRef item = findQuitMenuItem((AXUIElementRef)mb, 0);
            if (item) {
                AXError ae = AXUIElementPerformAction(item, kAXPressAction);
                if (ae == kAXErrorSuccess) pressed = true;
                CFRelease(item);
            }
            CFRelease(mb);
        }
        CFRelease(app);
    }
    if (pressed) {
        logmsg("quitApp pid=%d name=%s via AX menu", pid, ra.localizedName.UTF8String ?: "");
        return true;
    }
    BOOL ok = [ra terminate];
    logmsg("quitApp pid=%d name=%s fallback terminate ok=%d", pid, ra.localizedName.UTF8String ?: "", (int)ok);
    return ok == YES;
}

static void registerWindowNotifications(AppWatch *w) {
    if (!w || !w->_app || !w->_observer) return;
    CFTypeRef windows = NULL;
    if (AXUIElementCopyAttributeValue(w->_app, kAXWindowsAttribute, &windows) != kAXErrorSuccess || !windows) return;
    if (CFGetTypeID(windows) == CFArrayGetTypeID()) {
        CFIndex n = CFArrayGetCount(windows);
        for (CFIndex i = 0; i < n; i++) {
            AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(windows, i);
            if (!win) continue;
            // 同一个窗口重复注册会返回 kAXErrorNotificationAlreadyRegistered，忽略即可
            AXError de = AXObserverAddNotification(w->_observer, win, kAXUIElementDestroyedNotification, (__bridge void *)w);
            if (de != kAXErrorSuccess && de != kAXErrorNotificationAlreadyRegistered) {
                logmsg("registerWindowNotifications pid=%d win=%ld destroyedAdd err=%d", w->_pid, (long)i, (int)de);
            }
        }
    }
    CFRelease(windows);
}

static void appAXObserverCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)observer; (void)element;
    AppWatch *w = (__bridge AppWatch *)refcon;
    if (!w || !notification) return;
    if (CFEqual(notification, kAXWindowCreatedNotification)) {
        w.reportedClosed = NO;
        registerWindowNotifications(w);
        return;
    }
    if (CFEqual(notification, kAXUIElementDestroyedNotification)) {
        pid_t pid = w->_pid;
        // 窗口销毁后稍等片刻，排除「关旧窗、开新窗」的切换过程
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), gWorkQueue, ^{
            @autoreleasepool {
                if (gWatches[@(pid)] != w) return;
                NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (!ra || ra.isTerminated) return;
                int n = windowCountForPid(pid);
                if (n != 0) return;           // 还有窗口（或查询失败）
                if (w.reportedClosed) return;
                w.reportedClosed = YES;
                logmsg("last window closed: pid=%d name=%s", pid, ra.localizedName.UTF8String ?: "");
                dispatchEvent(@"lastWindowClosed", @{ @"app": appInfoFor(ra) });
            }
        });
    }
}

static void watchAppForPid(pid_t pid) {
    if (pid <= 0 || pid == getpid() || !gWatches) return;
    // 已监听的应用：每次激活/再次通知时补扫窗口，防止漏掉启动瞬间创建的窗口
    AppWatch *existing = gWatches[@(pid)];
    if (existing) {
        registerWindowNotifications(existing);
        return;
    }
    NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!ra || ra.isTerminated) return;
    // 只关注普通前台应用（菜单栏/后台辅助应用不算）
    if (ra.activationPolicy != NSApplicationActivationPolicyRegular) return;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return;
    AXUIElementSetMessagingTimeout(app, 0.25f);
    AXObserverRef obs = NULL;
    if (AXObserverCreate(pid, appAXObserverCallback, &obs) != kAXErrorSuccess || !obs) {
        CFRelease(app);
        return;
    }
    AppWatch *w = [[AppWatch alloc] init];
    w->_pid = pid;
    w->_app = app;          // 持有，unwatch 时释放
    w->_observer = obs;
    w.reportedClosed = NO;
    AXObserverAddNotification(obs, app, kAXWindowCreatedNotification, (__bridge void *)w);
    registerWindowNotifications(w);
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);
    gWatches[@(pid)] = w;
    logmsg("watch app pid=%d name=%s", pid, ra.localizedName.UTF8String ?: "");
}

static void unwatchApp(pid_t pid) {
    if (!gWatches) return;
    AppWatch *w = gWatches[@(pid)];
    if (!w) return;
    if (w->_observer) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(w->_observer), kCFRunLoopCommonModes);
        CFRelease(w->_observer);
        w->_observer = NULL;
    }
    if (w->_app) {
        CFRelease(w->_app);
        w->_app = NULL;
    }
    [gWatches removeObjectForKey:@(pid)];
}

static void setupAppWatches(void) {
    if (gWatches) return;
    gWatches = [NSMutableDictionary dictionary];
    gWorkspaceTokens = [NSMutableArray array];
    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    NSOperationQueue *mq = [NSOperationQueue mainQueue];

    [gWorkspaceTokens addObject:[nc addObserverForName:NSWorkspaceDidLaunchApplicationNotification object:nil queue:mq
                                            usingBlock:^(NSNotification *n) {
        NSRunningApplication *ra = n.userInfo[NSWorkspaceApplicationKey];
        if (!ra) return;
        pid_t pid = ra.processIdentifier;
        watchAppForPid(pid);
        // 新启动应用的窗口可能稍后才上屏，延时补扫一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            AppWatch *w = gWatches[@(pid)];
            if (w) registerWindowNotifications(w);
        });
    }]];
    [gWorkspaceTokens addObject:[nc addObserverForName:NSWorkspaceDidTerminateApplicationNotification object:nil queue:mq
                                            usingBlock:^(NSNotification *n) {
        NSRunningApplication *ra = n.userInfo[NSWorkspaceApplicationKey];
        if (ra) unwatchApp(ra.processIdentifier);
    }]];
    [gWorkspaceTokens addObject:[nc addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:mq
                                            usingBlock:^(NSNotification *n) {
        NSRunningApplication *ra = n.userInfo[NSWorkspaceApplicationKey];
        if (ra) watchAppForPid(ra.processIdentifier);
    }]];

    // 系统睡眠 / 唤醒：睡眠通知同步派发，保证脚本能在系统真正睡下前完成操作
    [gWorkspaceTokens addObject:[nc addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:mq
                                            usingBlock:^(NSNotification *n) {
        (void)n;
        logmsg("system will sleep");
        dispatchEventSync(@"systemSleep", @{});
    }]];
    [gWorkspaceTokens addObject:[nc addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:mq
                                            usingBlock:^(NSNotification *n) {
        (void)n;
        logmsg("system did wake");
        // 唤醒后稍等蓝牙控制器就绪再派发
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            dispatchEvent(@"systemWake", @{});
        });
    }]];

    for (NSRunningApplication *ra in [NSWorkspace sharedWorkspace].runningApplications) {
        watchAppForPid(ra.processIdentifier);
    }
    logmsg("app watches installed: %lu", (unsigned long)gWatches.count);
}

// ---------------------------------------------------------------------------
// 事件监听

static void handleClick(double x, double y, NSDictionary *front) {
    NSDictionary *item = dockItemAtPoint(x, y);
    dispatchEvent(@"mouseUp", @{ @"x": @(x), @"y": @(y), @"frontApp": front ?: @{} });
    if (!item) return;

    NSString *subrole = item[@"subrole"] ?: @"";
    NSString *title = item[@"title"] ?: @"";
    BOOL isAppItem = (subrole.length == 0) || [subrole isEqualToString:@"AXApplicationDockItem"];
    NSString *fname = front[@"name"] ?: @"";
    NSString *fproc = front[@"proc"] ?: @"";
    BOOL match = isAppItem && ((fname.length && [title isEqualToString:fname]) ||
                               (fproc.length && [title isEqualToString:fproc]));
    if (match) {
        logmsg("dockItemClick matched='%s' front=%s(%d)", title.UTF8String, fname.UTF8String, [front[@"pid"] intValue]);
    }
    dispatchEvent(@"dockItemClick", @{ @"x": @(x), @"y": @(y),
                                       @"item": item, @"frontApp": front ?: @{},
                                       @"matchesFrontmost": @(match) });
}

static CGEventRef tapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *userInfo) {
    (void)proxy; (void)userInfo;
    @autoreleasepool {
        if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
            logmsg("tap disabled (type=%d), re-enabling", (int)type);
            if (gTap) CGEventTapEnable(gTap, true);
            return event;
        }
        if (type == kCGEventLeftMouseDown) {
            CGPoint p = CGEventGetLocation(event);
            gPendingX = p.x;
            gPendingY = p.y;
            gPendingFront = frontAppInfo();
            gPendingValid = true;
            return event;
        }
        if (type == kCGEventLeftMouseUp && gPendingValid) {
            gPendingValid = false;
            double x = gPendingX, y = gPendingY;
            NSDictionary *front = gPendingFront;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPostClickDelay * NSEC_PER_SEC)),
                           gWorkQueue, ^{ handleClick(x, y, front); });
            return event;
        }
        if (type == kCGEventKeyDown) {
            CGEventFlags f = CGEventGetFlags(event);
            int64_t code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            BOOL repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
            dispatchEvent(@"keyDown", @{ @"keyCode": @(code),
                                         @"cmd": @((f & kCGEventFlagMaskCommand) != 0),
                                         @"shift": @((f & kCGEventFlagMaskShift) != 0),
                                         @"alt": @((f & kCGEventFlagMaskAlternate) != 0),
                                         @"ctrl": @((f & kCGEventFlagMaskControl) != 0),
                                         @"repeat": @(repeat) });
            return event;
        }
    }
    return event;
}

// ---------------------------------------------------------------------------
// 授权与进程模型（AXIsProcessTrusted 在进程内被缓存，授权后须由新进程判断）

static bool isTrusted(bool prompt) {
    const void *keys[] = { kAXTrustedCheckOptionPrompt };
    const void *values[] = { prompt ? kCFBooleanTrue : kCFBooleanFalse };
    CFDictionaryRef opts = CFDictionaryCreate(NULL, keys, values, 1,
                                              &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    Boolean trusted = AXIsProcessTrustedWithOptions(opts);
    CFRelease(opts);
    return trusted;
}

static void configChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                  const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        logmsg("config changed, reloading features");
        reloadOnMainThread();
    });
}

static int runAgent(void) {
    logmsg("agent start (pid %d)", getpid());
    gWorkQueue = dispatch_queue_create("local.toolbox.work", DISPATCH_QUEUE_SERIAL);

    if (!setupDockElement()) logmsg("warning: Dock process not found yet");
    else logmsg("dock pid=%d", gDockPID);

    loadFeatures();
    setupAppWatches();
    logmsg("bluetooth initial power=%d", bluetoothPower());
    writeStatus(true, true);

    CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), NULL,
                                    configChangedCallback, CFSTR("local.toolbox.configChanged"),
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventLeftMouseUp) |
                       CGEventMaskBit(kCGEventKeyDown);
    gTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly,
                            mask, tapCallback, NULL);
    if (!gTap) {
        logmsg("CGEventTapCreate failed");
        return 1;
    }
    gTapSource = CFMachPortCreateRunLoopSource(NULL, gTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), gTapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(gTap, true);

    logmsg("ready");
    CFRunLoopRun();
    return 0;
}

static pid_t spawnCheckChild(void) {
    char exe[4096];
    uint32_t sz = sizeof(exe);
    if (_NSGetExecutablePath(exe, &sz) != 0) return -1;

    size_t envCount = 0;
    while (environ[envCount]) envCount++;
    char **envp = calloc(envCount + 2, sizeof(char *));
    if (!envp) return -1;
    for (size_t i = 0; i < envCount; i++) envp[i] = environ[i];
    envp[envCount] = "TOOLBOX_CHECK_CHILD=1";
    envp[envCount + 1] = NULL;

    char *argv[] = { exe, NULL };
    pid_t pid = -1;
    int rc = posix_spawn(&pid, exe, NULL, NULL, argv, envp);
    free(envp);
    if (rc != 0) {
        logmsg("posix_spawn failed rc=%d", rc);
        return -1;
    }
    return pid;
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        gConfigDir = [NSHomeDirectory() stringByAppendingPathComponent:@".config/toolbox"];
        gScriptsDir = [gConfigDir stringByAppendingPathComponent:@"scripts"];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:gScriptsDir withIntermediateDirectories:YES attributes:nil error:nil];
        openLog();

        if (!getenv("TOOLBOX_CHECK_CHILD")) {
            // 单实例：同一时刻只允许一个后台宿主（辅助功能权限只应归属一个进程）
            NSString *lockPath = [gConfigDir stringByAppendingPathComponent:@"agent.lock"];
            int lockFd = open(lockPath.UTF8String, O_CREAT | O_RDWR, 0644);
            if (lockFd >= 0 && flock(lockFd, LOCK_EX | LOCK_NB) != 0) {
                close(lockFd);
                return 0; // 已有宿主在运行
            }
        }

        if (getenv("TOOLBOX_CHECK_CHILD")) {
            if (isTrusted(false)) {
                unsetenv("TOOLBOX_CHECK_CHILD");
                return runAgent();
            }
            _exit(77);
        }

        logmsg("=== Toolbox start (pid %d) ===", getpid());
        if (isTrusted(false)) return runAgent();

        isTrusted(true);   // 弹出系统授权提示
        writeStatus(false, false);
        logmsg("not trusted yet: prompt shown, waiting for grant...");

        for (;;) {
            pid_t child = spawnCheckChild();
            if (child > 0) {
                int status = 0;
                while (waitpid(child, &status, 0) < 0) {
                    if (errno != EINTR) break;
                }
            }
            sleep(1);
        }
    }
    return 0;
}
