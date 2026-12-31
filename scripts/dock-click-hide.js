// 功能：点击 Dock 中「当前前台应用」的图标时，隐藏该应用（与 ⌘H 等效）
toolbox.registerFeature({
  id: 'dock-click-hide',
  name: '点 Dock 图标隐藏应用',
  description: '点击 Dock 中当前前台应用的图标时隐藏该应用（与 ⌘H 同效果：窗口收走，应用留在 Dock，再点图标恢复）。与「最小化窗口」互斥。',
  group: 'dock-click',
  defaultEnabled: true,
  on: {
    dockItemClick: function (e) {
      if (!e.matchesFrontmost) return;
      var ok = toolbox.hideApp(e.frontApp.pid);
      toolbox.log('dock-click-hide: ' + e.frontApp.name + ' pid=' + e.frontApp.pid + ' -> ' + (ok ? 'hidden' : 'failed'));
    }
  }
});
