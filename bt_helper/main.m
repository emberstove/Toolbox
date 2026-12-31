// ToolboxBT —— 蓝牙电源控制辅助应用
// 必须由 LaunchServices（open）启动：直接执行进程调用 IOBluetooth 私有接口会被系统中止（SIGABRT）。
// 命令来源（二者其一，优先命令文件）：
//   1) ~/.config/toolbox/bt_cmd.json：{"cmd":"get"|"set","value":0|1}
//      （macOS 26 上 LaunchServices 不再把 open --args 的参数传给应用，故改用命令文件）
//   2) 启动参数：ToolboxBT get | ToolboxBT set 0|1（保留兼容）
// 结果写入 ~/.config/toolbox/bt_result.json：{"ok":true,"power":1}

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>

typedef int (*BTGetPowerFn)(void);
typedef void (*BTSetPowerFn)(int);

static NSString *configPath(NSString *name) {
    return [[NSHomeDirectory() stringByAppendingPathComponent:@".config/toolbox"] stringByAppendingPathComponent:name];
}

static void writeResult(NSDictionary *d) {
    NSData *jd = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    [jd writeToFile:configPath(@"bt_result.json") atomically:YES];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *cmd = @"get";
        int value = 0;

        // 1) 命令文件
        NSData *cd = [NSData dataWithContentsOfFile:configPath(@"bt_cmd.json")];
        id obj = cd ? [NSJSONSerialization JSONObjectWithData:cd options:0 error:nil] : nil;
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSString *c = obj[@"cmd"];
            if ([c isKindOfClass:[NSString class]]) cmd = c;
            id v = obj[@"value"];
            if ([v respondsToSelector:@selector(intValue)]) value = [v intValue];
        } else if (argc > 1) {
            // 2) 启动参数（兼容旧调用方式）
            cmd = [NSString stringWithUTF8String:argv[1]];
            if (argc > 2) value = atoi(argv[2]);
        }

        void *h = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY);
        BTGetPowerFn get = h ? (BTGetPowerFn)dlsym(h, "IOBluetoothPreferenceGetControllerPowerState") : NULL;
        BTSetPowerFn set = h ? (BTSetPowerFn)dlsym(h, "IOBluetoothPreferenceSetControllerPowerState") : NULL;
        if (!get || !set) {
            writeResult(@{ @"ok": @NO, @"power": @-1, @"error": @"unavailable" });
            return 2;
        }

        int power = get() ? 1 : 0;
        if ([cmd isEqualToString:@"set"]) {
            int target = value ? 1 : 0;
            if (power != target) {
                set(target);
                // 最多等 0.8 秒确认；系统睡眠时可能来不及等满，但设置请求已发出
                for (int i = 0; i < 8; i++) {
                    usleep(100000);
                    power = get() ? 1 : 0;
                    if (power == target) break;
                }
            }
        }
        writeResult(@{ @"ok": @YES, @"power": @(power) });
    }
    return 0;
}
