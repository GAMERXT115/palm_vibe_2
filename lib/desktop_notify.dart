import 'platform_env.dart';
import 'dart:convert';
import 'io_compat.dart';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:local_notifier/local_notifier.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';

class DesktopNotify with WindowListener {
  DesktopNotify._();
  static final DesktopNotify instance = DesktopNotify._();

  static bool _nativeSetupDone = false;
  static const String _appName = 'Palm Vibe';

  bool _ready = false;
  bool _mobileReady = false;
  int _mobileId = 100;
  final FlutterLocalNotificationsPlugin _mobile =
      FlutterLocalNotificationsPlugin();
  bool _highlighted = false;
  VoidCallback? _lastOnClick;

  Future<void> init() async {
    if (PlatformEnv.isIOS || PlatformEnv.isAndroid) {
      if (_mobileReady) return;
      try {
        const android = AndroidInitializationSettings('@mipmap/ic_launcher');
        const ios = DarwinInitializationSettings(
          requestAlertPermission: true,
          requestBadgePermission: true,
          requestSoundPermission: true,
        );
        await _mobile.initialize(
          const InitializationSettings(android: android, iOS: ios),
        );
        await _mobile
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.requestNotificationsPermission();
        _mobileReady = true;
      } catch (e) {
        debugPrint('[PalmVibe] Mobile notify init warning: $e');
      }
      return;
    }
    if (!PlatformEnv.isDesktop) return;
    if (_ready) return;
    if (_nativeSetupDone) {
      windowManager.removeListener(this);
      windowManager.addListener(this);
      _ready = true;
      return;
    }
    try {
      await localNotifier.setup(
        appName: _appName,
        shortcutPolicy: ShortcutPolicy.requireCreate,
      );
    } catch (e) {
      debugPrint('[PalmVibe] localNotifier setup warning: $e');
    }
    try {
      await _syncReplyConfig();
      await _registerSilentReplyProtocol();
      windowManager.addListener(this);
      _nativeSetupDone = true;
      _ready = true;
    } catch (e) {
      debugPrint('[PalmVibe] DesktopNotify init failed: $e');
      _ready = Platform.isWindows;
    }
  }

  @override
  void onWindowFocus() {
    clearTaskbarHighlight();
  }

  Future<void> clearTaskbarHighlight() async {
    if (!_highlighted) return;
    _highlighted = false;
    try {
      await windowManager.setProgressBar(-1);
    } catch (_) {}
    if (Platform.isWindows) {
      try {
        await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-WindowStyle',
          'Hidden',
          '-Command',
          r'''
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class WinFlashStop {
  [StructLayout(LayoutKind.Sequential)]
  public struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
  [DllImport("user32.dll")] public static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
}
"@
$p = Get-Process | Where-Object { $_.MainWindowTitle -like '*Palm Vibe*' -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if ($p) {
  $f = New-Object WinFlashStop+FLASHWINFO
  $f.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($f)
  $f.hwnd = $p.MainWindowHandle
  $f.dwFlags = 0
  $f.uCount = 0
  $f.dwTimeout = 0
  [WinFlashStop]::FlashWindowEx([ref]$f) | Out-Null
}
'''
        ]);
      } catch (_) {}
    }
  }

  Future<void> _highlightTaskbar() async {
    _highlighted = true;
    try {
      await windowManager.setProgressBar(1.0);
    } catch (_) {}
    if (Platform.isWindows) {
      try {
        await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-WindowStyle',
          'Hidden',
          '-Command',
          r'''
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class WinFlashStart {
  [StructLayout(LayoutKind.Sequential)]
  public struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
  [DllImport("user32.dll")] public static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
}
"@
$p = Get-Process | Where-Object { $_.MainWindowTitle -like '*Palm Vibe*' -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if ($p) {
  $f = New-Object WinFlashStart+FLASHWINFO
  $f.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($f)
  $f.hwnd = $p.MainWindowHandle
  $f.dwFlags = 15
  $f.uCount = 0
  $f.dwTimeout = 0
  [WinFlashStart]::FlashWindowEx([ref]$f) | Out-Null
}
'''
        ]);
      } catch (_) {}
    }
  }

  Future<bool> _isBackgroundOrMinimized() async {
    try {
      final focused = await windowManager.isFocused();
      final minimized = await windowManager.isMinimized();
      return !focused || minimized;
    } catch (_) {
      return false;
    }
  }

  String _xmlEscape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  Directory _configDir() {
    final base =
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
    final dir = Directory('$base${Platform.pathSeparator}PalmVibe');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  Future<void> _syncReplyConfig() async {
    if (!Platform.isWindows) return;
    try {
      final cfgFile =
          File('${_configDir().path}${Platform.pathSeparator}reply_cfg.json');
      final payload = jsonEncode({
        'url': Api.instance.baseUrl,
        'auth': Api.instance.authToken,
      });
      await cfgFile.writeAsString(payload, flush: true);
    } catch (e) {
      debugPrint('[PalmVibe] Reply config sync failed: $e');
    }
  }

  Future<void> _registerSilentReplyProtocol() async {
    if (!Platform.isWindows) return;
    try {
      final dir = _configDir();
      final psScript =
          File('${dir.path}${Platform.pathSeparator}pv_toast_handler.ps1');

      await psScript.writeAsString(r'''
param([string]$uri)
try {
  if ([string]::IsNullOrWhiteSpace($uri)) { exit 0 }
  Add-Type -AssemblyName System.Web
  $u = [System.Uri]$uri
  if ($u.Host -eq 'open') {
    Add-Type @"
      using System;
      using System.Runtime.InteropServices;
      public class WinFocus {
        [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
      }
"@
    $proc = Get-Process | Where-Object { $_.MainWindowTitle -like '*Palm Vibe*' -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($proc) {
      [WinFocus]::ShowWindowAsync($proc.MainWindowHandle, 9) | Out-Null
      [WinFocus]::SetForegroundWindow($proc.MainWindowHandle) | Out-Null
    }
    exit 0
  }

  $q = [System.Web.HttpUtility]::ParseQueryString($u.Query)
  $to = $q['to']
  $text = $q['replyBox']
  if ([string]::IsNullOrWhiteSpace($text) -or [string]::IsNullOrWhiteSpace($to)) { exit 0 }

  $cfgPath = Join-Path $env:LOCALAPPDATA 'PalmVibe\reply_cfg.json'
  if (-not (Test-Path $cfgPath)) { exit 0 }
  $cfg = Get-Content -Raw -Path $cfgPath | ConvertFrom-Json
  $baseUrl = $cfg.url
  $auth = $cfg.auth
  if ([string]::IsNullOrWhiteSpace($baseUrl) -or [string]::IsNullOrWhiteSpace($auth)) { exit 0 }

  $headers = @{
    'Authorization' = "Basic $auth"
    'ngrok-skip-browser-warning' = 'true'
    'Content-Type' = 'application/json; charset=utf-8'
  }
  $body = (@{ to = $to; text = $text } | ConvertTo-Json -Compress)
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
  Invoke-RestMethod -Uri "$baseUrl/api/social/messages" -Method Post -Headers $headers -Body $bytes | Out-Null
} catch {}
''', flush: true);

      final cmd =
          'powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "${psScript.path}" "%1"';
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\palmvibe-reply',
        '/ve',
        '/d',
        'URL:PalmVibe Reply',
        '/f'
      ]);
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\palmvibe-reply',
        '/v',
        'URL Protocol',
        '/d',
        '',
        '/f'
      ]);
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\palmvibe-reply\shell\open\command',
        '/ve',
        '/d',
        cmd,
        '/f'
      ]);
    } catch (e) {
      debugPrint('[PalmVibe] Protocol register failed: $e');
    }
  }

  Future<String?> _fetchAvatarFile(String username) async {
    if (username.trim().isEmpty) return null;
    try {
      final safe = username.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final file = File(
          '${Directory.systemTemp.path}${Platform.pathSeparator}pv_av_$safe.png');

      if (file.existsSync()) {
        final age = DateTime.now().difference(file.lastModifiedSync());
        if (age < const Duration(hours: 1) && file.lengthSync() > 0) {
          return file.path;
        }
      }

      final uri = Api.instance
          .uri('/api/social/avatar/${Uri.encodeComponent(username)}');
      final res = await http
          .get(uri, headers: Api.instance.headers)
          .timeout(const Duration(seconds: 5));
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        await file.writeAsBytes(res.bodyBytes, flush: true);
        return file.path;
      }
    } catch (_) {}
    return null;
  }

  Future<bool> _showWinRtToast({
    required String title,
    required String body,
    String? heroPath,
    String? avatarPath,
    String? replyUser,
  }) async {
    if (!Platform.isWindows) return false;
    try {
      await _syncReplyConfig();

      final hero = (heroPath != null && heroPath.isNotEmpty)
          ? '<image placement="hero" src="${_xmlEscape(Uri.file(heroPath).toString())}"/>'
          : '';
      final avatar = (avatarPath != null && avatarPath.isNotEmpty)
          ? '<image placement="appLogoOverride" hint-crop="circle" src="${_xmlEscape(Uri.file(avatarPath).toString())}"/>'
          : '';
      final protoUrl = (replyUser != null && replyUser.isNotEmpty)
          ? 'palmvibe-reply://send?to=${Uri.encodeComponent(replyUser)}'
          : '';
      final actions = protoUrl.isNotEmpty
          ? '<actions><input id="replyBox" type="text" placeHolderContent="Type a reply" /><action content="Send" arguments="${_xmlEscape(protoUrl)}" activationType="protocol" hint-inputId="replyBox" /></actions>'
          : '';

      final xml =
          '<toast activationType="protocol" launch="palmvibe-reply://open">'
          '<visual><binding template="ToastGeneric">'
          '<text>${_xmlEscape(title)}</text>'
          '<text>${_xmlEscape(body)}</text>'
          '$avatar$hero'
          '</binding></visual>$actions</toast>';

      final b64 = base64Encode(utf8.encode(xml));
      final appId = _appName.replaceAll("'", "''");
      final ps = '''
\$xmlStr = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('$b64'))
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
\$doc = New-Object Windows.Data.Xml.Dom.XmlDocument
\$doc.LoadXml(\$xmlStr)
\$toast = New-Object Windows.UI.Notifications.ToastNotification \$doc
try {
  [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('$appId').Show(\$toast)
} catch {
  [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe').Show(\$toast)
}
''';
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-Command',
        ps
      ]);
      if (res.exitCode != 0) {
        debugPrint('[PalmVibe] WinRT stderr: ${res.stderr}');
      }
      return res.exitCode == 0;
    } catch (e) {
      debugPrint('[PalmVibe] WinRT toast failed: $e');
      return false;
    }
  }

  Future<void> show({
    required String title,
    required String body,
    String? subtitle,
    String? imagePath,
    String? avatarUser,
    String? replyUser,
    VoidCallback? onClick,
    bool force = false,
  }) async {
    if (PlatformEnv.isIOS || PlatformEnv.isAndroid) {
      if (!_mobileReady) await init();
      if (!_mobileReady) return;
      try {
        final details = NotificationDetails(
          android: AndroidNotificationDetails(
            'palmvibe_alerts',
            'Palm Vibe Alerts',
            channelDescription: 'Messages, friend requests, and downloads',
            importance: Importance.high,
            priority: Priority.high,
            styleInformation: BigTextStyleInformation(body),
          ),
          iOS: DarwinNotificationDetails(
            subtitle: subtitle,
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
            threadIdentifier: replyUser,
          ),
        );
        await _mobile.show(++_mobileId, title, body, details);
      } catch (e) {
        debugPrint('[PalmVibe] Mobile notify show failed: $e');
      }
      return;
    }
    if (!_ready) await init();
    if (!_ready) return;

    if (!force && !(await _isBackgroundOrMinimized())) {
      return;
    }

    _lastOnClick = onClick;
    await _highlightTaskbar();

    final validHero = (imagePath != null &&
            imagePath.isNotEmpty &&
            File(imagePath).existsSync())
        ? imagePath
        : null;
    final validAvatar = (avatarUser != null && avatarUser.isNotEmpty)
        ? await _fetchAvatarFile(avatarUser)
        : null;

    if (Platform.isWindows) {
      final ok = await _showWinRtToast(
        title: title,
        body: body,
        heroPath: validHero,
        avatarPath: validAvatar,
        replyUser: replyUser,
      );
      if (ok) return;
    }

    try {
      final n = LocalNotification(
        title: title,
        subtitle: subtitle,
        body: body,
      );
      n.onClick = () async {
        await clearTaskbarHighlight();
        _lastOnClick?.call();
      };
      await n.show();
    } catch (e) {
      debugPrint('[PalmVibe] DesktopNotify show failed: $e');
    }
  }
}
