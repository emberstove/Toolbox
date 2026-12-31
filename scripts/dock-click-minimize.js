// 功能（示例/备选，默认关闭）：点击 Dock 中「当前前台应用」的图标时，最小化其可见窗口
// 与「点 Dock 图标隐藏应用」互斥使用：同时开启时隐藏会先生效。
toolbox.registerFeature({
  id: 'dock-click-minimize',
  name: '点 Dock 图标最小化窗口',
  description: '点击 Dock 中当前前台应用的图标时，逐个最小化其可见窗口（缩进 Dock 右侧）。与「隐藏应用」互斥。',
  group: 'dock-click',
  defaultEnabled: false,
  on: {
    dockItemClick: function (e) {
      if (!e.matchesFrontmost) return;
      var n = toolbox.minimizeApp(e.frontApp.pid);
      toolbox.log('dock-click-minimize: ' + e.frontApp.name + ' minimized=' + n);
    }
  }
});
