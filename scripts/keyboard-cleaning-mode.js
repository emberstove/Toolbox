// 清洁模式：锁定键盘，防止擦屏幕 / 清洁键盘时误触按键。
// 开启后鼠标与触控板仍可用（用来在面板里关闭本开关解锁）；另可长按 Esc 3 秒紧急解锁。
// 注意：锁定状态以宿主为准（toolbox.keyboardLocked()），脚本重载后仍能正确解锁。

function log(s) { toolbox.log('cleaning mode: ' + s); }

toolbox.registerFeature({
  id: 'keyboard-cleaning-mode',
  name: '清洁模式（锁定键盘）',
  description: '开启后锁定全部键盘按键，方便擦屏幕 / 清洁键盘时防止误触；鼠标和触控板仍可用。关闭此开关即可解锁，也可长按 Esc 3 秒紧急解锁。默认关闭。',
  defaultEnabled: false,
  on: {
    enable: function () {
      if (toolbox.keyboardLocked()) return;
      var ok = toolbox.setKeyboardLocked(true);
      log(ok ? 'keyboard locked' : 'lock failed');
    },
    disable: function () {
      if (!toolbox.keyboardLocked()) return;
      toolbox.setKeyboardLocked(false);
      log('keyboard unlocked');
    }
  }
});
