// 关闭应用的最后一个窗口后，退出该应用（类似 Windows 的行为）。
// macOS 本身没有这个全局开关（系统设置里只有方向相反的「退出应用时关闭窗口」），
// 因此由工具箱监听窗口关闭并代为退出。Finder 等系统常驻程序保持运行。

var EXCLUDE_BUNDLE_IDS = {
  'com.apple.finder': true,
  'com.apple.dock': true,
  'com.apple.systemuiserver': true,
  'com.apple.controlcenter': true,
  'com.apple.WindowManager': true,
  'com.apple.notificationcenterui': true,
  'com.apple.Spotlight': true,
  'com.apple.loginwindow': true,
  'com.apple.ScreenSaver.Engine': true,
  'com.apple.UserNotificationCenter': true,
  'com.apple.CoreServicesUIAgent': true
};

var EXCLUDE_PROC_NAMES = {
  'Finder': true,
  'Dock': true,
  'SystemUIServer': true,
  'Control Center': true,
  'WindowManager': true,
  'Spotlight': true,
  'ToolboxAgent': true
};

toolbox.registerFeature({
  id: 'quit-on-last-window-close',
  name: '关闭最后窗口即退出',
  description: '应用的最后一个窗口关闭后自动退出该应用（Finder 等系统常驻程序除外）',
  defaultEnabled: true,
  on: {
    lastWindowClosed: function (e) {
      var app = (e && e.app) || {};
      if (!app.pid) return;
      if (EXCLUDE_BUNDLE_IDS[app.bundleId] || EXCLUDE_PROC_NAMES[app.proc]) return;
      // 再确认一次：若延迟期间应用又打开了新窗口，则放弃退出
      if (toolbox.windowCount(app.pid) !== 0) return;
      toolbox.quitApp(app.pid);
    }
  }
});
