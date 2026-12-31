// 系统睡眠前关闭蓝牙，唤醒后恢复开启（仅当睡前蓝牙原本是开启的；原本关闭则保持不变）。
// macOS 没有这个全局开关，由工具箱监听系统睡眠/唤醒并调用蓝牙电源控制接口实现。

var pendingRestore = false;   // 是否由我们在睡前关掉了蓝牙、醒来需要恢复

toolbox.registerFeature({
  id: 'bluetooth-off-on-sleep',
  name: '睡眠时关蓝牙，唤醒恢复',
  description: '系统睡眠前关闭蓝牙，唤醒后若睡前是开启状态则重新打开（原本关闭则保持不变）',
  defaultEnabled: true,
  on: {
    systemSleep: function () {
      var p = toolbox.bluetoothPower();
      if (p === 1) {
        pendingRestore = toolbox.setBluetoothPower(false);
        toolbox.log('sleep: bluetooth off ' + (pendingRestore ? 'ok' : 'failed'));
      } else {
        pendingRestore = false;
        toolbox.log('sleep: bluetooth state=' + p + ', leave as is');
      }
    },
    systemWake: function () {
      if (!pendingRestore) return;
      pendingRestore = false;
      var ok = toolbox.setBluetoothPower(true);
      toolbox.log('wake: bluetooth restore ' + (ok ? 'ok' : 'failed'));
    }
  }
});
