import 'platform_env.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';

import 'dart:async';
import 'dart:convert';
import 'io_compat.dart' as io;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:country_code_picker/country_code_picker.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'profile_packs/profile_pack.dart';
import 'detail.dart';
import 'downloads.dart';
import 'player.dart';
import 'social.dart';
import 'widgets.dart';

// ---------------------------------------------------------------------------
// Google sign-in on Windows
// Google Cloud Console -> APIs & Services -> Credentials -> Create credentials
// -> OAuth client ID -> "Desktop app" (same project as Firebase), then paste
// the client ID and secret here. Leave empty to hide the Google button.
// ---------------------------------------------------------------------------
const String kGoogleDesktopClientId =
    String.fromEnvironment('GOOGLE_DESKTOP_CLIENT_ID');
const String kGoogleDesktopClientSecret =
    String.fromEnvironment('GOOGLE_DESKTOP_CLIENT_SECRET');

// ---------------------------------------------------------------------------
// Remembers that the person signed out on purpose, so the app does not log
// them straight back in with the saved credentials on the next start.
// ---------------------------------------------------------------------------
class SavedAccount {
  const SavedAccount({
    required this.username,
    required this.token,
    this.displayName = '',
    this.avatarB64 = '',
  });

  final String username;
  final String token;
  final String displayName;
  final String avatarB64;

  String get label => displayName.isNotEmpty ? displayName : username;
  Uint8List? get avatarBytes {
    if (avatarB64.isEmpty) return null;
    try {
      return base64Decode(avatarB64);
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> toJson() => {
        'username': username,
        'token': token,
        'displayName': displayName,
        'avatarB64': avatarB64,
      };

  factory SavedAccount.fromJson(Map<String, dynamic> j) => SavedAccount(
        username: '${j['username'] ?? ''}',
        token: '${j['token'] ?? ''}',
        displayName: '${j['displayName'] ?? ''}',
        avatarB64: '${j['avatarB64'] ?? ''}',
      );
}

class SessionGate {
  static const int maxProfiles = 3;
  static const String _flagKey = 'palmvibe_signed_out';
  static const String _userKey = 'palmvibe_active_user';
  static const String _accountsKey = 'palmvibe_saved_accounts';
  static const String _rememberKey = 'palmvibe_remember_me';

  static bool rememberMe = true;
  static final ValueNotifier<bool> signedOut = ValueNotifier<bool>(false);
  static final ValueNotifier<bool> switching = ValueNotifier<bool>(false);
  static final ValueNotifier<List<SavedAccount>> savedAccounts =
      ValueNotifier<List<SavedAccount>>([]);

  /// Who is signed in on this PC ('' = nobody). Only a successful sign-in sets it.
  static String activeUser = '';

  static void _applyDownloads() =>
      Downloads.instance.switchUser(activeUser.isEmpty ? null : activeUser);

  static Future<void> _persistAccounts(List<SavedAccount> list) async {
    savedAccounts.value = List<SavedAccount>.unmodifiable(list);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _accountsKey, jsonEncode([for (final a in list) a.toJson()]));
    } catch (_) {}
  }

  static Future<void> saveAccount({
    required String username,
    required String token,
    String? displayName,
    Uint8List? avatar,
  }) async {
    final u = username.trim();
    if (u.isEmpty || token.isEmpty) return;
    final list = List<SavedAccount>.of(savedAccounts.value);
    final idx =
        list.indexWhere((a) => a.username.toLowerCase() == u.toLowerCase());
    final prev = idx >= 0 ? list[idx] : null;
    final next = SavedAccount(
      username: u,
      token: token,
      displayName: (displayName != null && displayName.isNotEmpty)
          ? displayName
          : (prev?.displayName ?? u),
      avatarB64: (avatar != null && avatar.isNotEmpty)
          ? base64Encode(avatar)
          : (prev?.avatarB64 ?? ''),
    );
    if (idx >= 0) {
      list[idx] = next;
    } else {
      while (list.length >= maxProfiles) {
        list.removeAt(0);
      }
      list.add(next);
    }
    await _persistAccounts(list);
  }

  static Future<void> renameAccount(String oldUser, String newUser) async {
    final list = List<SavedAccount>.of(savedAccounts.value);
    final idx = list
        .indexWhere((a) => a.username.toLowerCase() == oldUser.toLowerCase());
    if (idx >= 0) {
      final prev = list[idx];
      list[idx] = SavedAccount(
        username: newUser,
        token: prev.token,
        displayName: newUser,
        avatarB64: prev.avatarB64,
      );
      await _persistAccounts(list);
    }
  }

  static Future<void> removeAccount(String username) async {
    final list = savedAccounts.value
        .where((a) => a.username.toLowerCase() != username.toLowerCase())
        .toList();
    await _persistAccounts(list);
  }

    static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      rememberMe = prefs.getBool(_rememberKey) ?? true;
      final flag = (prefs.getBool(_flagKey) ?? false) || !rememberMe;
      var user = prefs.getString(_userKey) ?? '';
      final rawList = prefs.getString(_accountsKey) ?? '';
      final parsed = <SavedAccount>[];
      if (rawList.isNotEmpty) {
        final decoded = jsonDecode(rawList);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final acc =
                  SavedAccount.fromJson(Map<String, dynamic>.from(item));
              if (acc.username.isNotEmpty) parsed.add(acc);
            }
          }
        }
      }

      final apiUser = Api.instance.username.trim();
      final apiPass = Api.instance.password;
      if (apiUser.isNotEmpty &&
          apiPass.isNotEmpty &&
          !parsed
              .any((a) => a.username.toLowerCase() == apiUser.toLowerCase())) {
        parsed.add(SavedAccount(
          username: apiUser,
          token: apiPass,
          displayName:
              prefs.getString('palmvibe_cached_profile_user') ?? apiUser,
          avatarB64: prefs.getString('palmvibe_cached_avatar') ?? '',
        ));
      }
      savedAccounts.value = List<SavedAccount>.unmodifiable(parsed);

      if (user.isEmpty && !flag) {
        user = apiUser;
        if (user.isNotEmpty) await prefs.setString(_userKey, user);
      }

      // 2+ saved accounts -> always show "Who's watching?".
      // Exactly 1 -> auto sign in as before.
      final needPicker = parsed.length >= 2;

      signedOut.value = flag && parsed.isEmpty;
      activeUser = (flag || needPicker) ? '' : user;
      switching.value = needPicker;
    } catch (_) {}
    _applyDownloads();
  }

  static Future<void> signOut({String? removeUser}) async {
    if (removeUser != null && removeUser.isNotEmpty) {
      await removeAccount(removeUser);
    }
    activeUser = '';
    _applyDownloads();
    signedOut.value = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_flagKey, true);
      await prefs.remove(_userKey);
    } catch (_) {}
  }

  static Future<void> signIn() async {
    final user = Api.instance.username.trim();
    activeUser = user;
    _applyDownloads();
    signedOut.value = false;
    switching.value = false;
    if (rememberMe) {
      await saveAccount(username: user, token: Api.instance.password);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_rememberKey, rememberMe);
      await prefs.setBool(_flagKey, !rememberMe);
      if (rememberMe) {
        await prefs.setString(_userKey, user);
      } else {
        await prefs.remove(_userKey);
      }
    } catch (_) {}
  }
}

class _AuthError implements Exception {
  _AuthError(this.message);
  final String message;

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Talks to our own server.js
// ---------------------------------------------------------------------------
class _Server {
  static String get base {
    var b = Api.instance.baseUrl.trim();
    if (!b.startsWith('http')) b = 'http://$b';
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  static Future<Map<String, dynamic>> post(
    String route,
    Map<String, dynamic> body,
  ) async {
    final response = await http
        .post(
          Uri.parse('$base$route'),
          headers: {
            'Content-Type': 'application/json',
            'ngrok-skip-browser-warning': 'true',
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 40));

    Map<String, dynamic> json = {};
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) json = Map<String, dynamic>.from(decoded);
    } catch (_) {}

    if (response.statusCode != 200 || json['success'] != true) {
      throw _AuthError(
        '${json['error'] ?? 'The server answered ${response.statusCode}.'}',
      );
    }
    return json;
  }
}

// ---------------------------------------------------------------------------
// Firebase Auth over its REST API (works the same on every platform and the
// accounts still live in Firebase Auth). We only need the ID token once, to
// hand it to the server, which then issues its own session.
// ---------------------------------------------------------------------------
class _FbSession {
  const _FbSession({
    required this.idToken,
    required this.email,
    this.firstName = '',
    this.lastName = '',
    this.photoUrl = '',
  });

  final String idToken;
  final String email;
  final String firstName;
  final String lastName;
  final String photoUrl;
}

class _Fb {
  static const _host = 'https://identitytoolkit.googleapis.com/v1/accounts';

  static String get _key => Firebase.app().options.apiKey;

  static Future<Map<String, dynamic>> _call(
    String method,
    Map<String, dynamic> body,
  ) async {
    final response = await http
        .post(
          Uri.parse('$_host:$method?key=$_key'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 20));

    Map<String, dynamic> json = {};
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) json = Map<String, dynamic>.from(decoded);
    } catch (_) {}

    if (response.statusCode != 200) {
      final error = json['error'];
      final code = error is Map ? '${error['message']}' : 'UNKNOWN';
      throw _AuthError(_friendly(code));
    }
    return json;
  }

  static String _friendly(String raw) {
    final code = raw.split(' ').first;
    switch (code) {
      case 'EMAIL_EXISTS':
        return 'That email already has an account. Try signing in instead.';
      case 'EMAIL_NOT_FOUND':
      case 'INVALID_PASSWORD':
      case 'INVALID_LOGIN_CREDENTIALS':
        return 'Wrong email or password.';
      case 'USER_DISABLED':
        return 'This account has been disabled.';
      case 'WEAK_PASSWORD':
        return 'Choose a stronger password.';
      case 'INVALID_EMAIL':
        return 'That email address does not look right.';
      case 'TOO_MANY_ATTEMPTS_TRY_LATER':
        return 'Too many attempts. Wait a few minutes and try again.';
      case 'OPERATION_NOT_ALLOWED':
        return 'This sign-in method is not turned on in Firebase yet.';
      case 'INVALID_IDP_RESPONSE':
        return 'Google sign-in was rejected by Firebase. Check the Google '
            'provider settings in the Firebase console.';
      default:
        return 'Sign-in failed ($code).';
    }
  }

  static _FbSession _session(Map<String, dynamic> json, String fallbackEmail) {
    var first = '${json['firstName'] ?? ''}'.trim();
    var last = '${json['lastName'] ?? ''}'.trim();
    final full = '${json['fullName'] ?? json['displayName'] ?? ''}'.trim();

    if (first.isEmpty && full.isNotEmpty) {
      final parts = full.split(RegExp(r'\s+'));
      first = parts.first;
      last = parts.length > 1 ? parts.sublist(1).join(' ') : '';
    }

    return _FbSession(
      idToken: '${json['idToken']}',
      email: '${json['email'] ?? fallbackEmail}',
      firstName: first,
      lastName: last,
      photoUrl: '${json['photoUrl'] ?? ''}',
    );
  }

  static Future<_FbSession> signUp(String email, String password) async {
    final json = await _call('signUp', {
      'email': email,
      'password': password,
      'returnSecureToken': true,
    });
    return _session(json, email);
  }

  static Future<_FbSession> signIn(String email, String password) async {
    final json = await _call('signInWithPassword', {
      'email': email,
      'password': password,
      'returnSecureToken': true,
    });
    return _session(json, email);
  }

  static Future<_FbSession> withGoogle(String googleIdToken) async {
    if (PlatformEnv.isWeb) {
      final u = fb_auth.FirebaseAuth.instance.currentUser;
      final tok = await u?.getIdToken() ?? googleIdToken;
      return _session({
        'idToken': tok,
        'localId': u?.uid ?? '',
        'email': u?.email ?? '',
        'displayName': (u?.displayName ?? '').trim(),
        'photoUrl': u?.photoURL ?? '',
      }, u?.email ?? '');
    }
    final json = await _call('signInWithIdp', {
      'postBody': 'id_token=$googleIdToken&providerId=google.com',
      'requestUri': 'http://localhost',
      'returnIdpCredential': true,
      'returnSecureToken': true,
    });
    return _session(json, '');
  }

  static Future<void> sendPasswordReset(String email) async {
    await _call('sendOobCode', {
      'requestType': 'PASSWORD_RESET',
      'email': email,
    });
  }
}

// ---------------------------------------------------------------------------
// Google OAuth for desktop: opens the browser, listens on a loopback port
// for the redirect, swaps the code for a Google ID token.
// ---------------------------------------------------------------------------
Future<Uint8List> _readPickedBytes(PlatformFile f) => f.readAsBytes();

class _Google {
  static bool get configured =>
      !PlatformEnv.isDesktop ||
      (kGoogleDesktopClientId.isNotEmpty &&
          kGoogleDesktopClientSecret.isNotEmpty);

  static String _randomState() {
    final random = math.Random.secure();
    return List.generate(24, (_) => random.nextInt(16).toRadixString(16))
        .join();
  }

  static Future<String> idToken() async {
    if (!configured) {
      throw _AuthError('Google sign-in is not set up yet.');
    }

    if (PlatformEnv.isWeb) {
      final cred = await fb_auth.FirebaseAuth.instance.signInWithPopup(
        fb_auth.GoogleAuthProvider(),
      );
      final idToken = await cred.user?.getIdToken();
      if (idToken == null || idToken.isEmpty) {
        throw _AuthError('Google sign-in did not return an ID token.');
      }
      return idToken;
    }
    if (!PlatformEnv.isDesktop) {
      const scheme =
          'com.googleusercontent.apps.384915080709-i7cfop74ipg56lrpi92o64ne0u7bp6n3';
      final clientId = scheme.split('.').reversed.join('.');
      const redirectUri = '$scheme:/oauth2redirect';
      final authHost = ['com', 'google', 'accounts'].reversed.join('.');
      final tokenHost = ['com', 'googleapis', 'oauth2'].reversed.join('.');
      final verifier = List.generate(
        64,
        (i) =>
            'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~'[
                (DateTime.now().microsecondsSinceEpoch + i * 31) % 66],
      ).join();
      final authUri = Uri.https(authHost, '/o/oauth2/v2/auth', {
        'client_id': clientId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': 'openid email profile',
        'code_challenge': verifier,
        'code_challenge_method': 'plain',
        'prompt': 'select_account',
      });
      final callbackUrl = await FlutterWebAuth2.authenticate(
        url: authUri.toString(),
        callbackUrlScheme: scheme,
      );
      final code = Uri.parse(callbackUrl).queryParameters['code'];
      if (code == null || code.isEmpty) {
        throw _AuthError('Google sign-in was cancelled.');
      }
      final res = await http.post(
        Uri.https(tokenHost, '/token'),
        body: {
          'client_id': clientId,
          'code': code,
          'code_verifier': verifier,
          'grant_type': 'authorization_code',
          'redirect_uri': redirectUri,
        },
      );
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final idToken = body['id_token'] as String?;
      if (idToken == null || idToken.isEmpty) {
        throw _AuthError(
            body['error_description']?.toString() ?? 'Google sign-in failed.');
      }
      return idToken;
    }
    final server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
    final redirect = 'http://127.0.0.1:${server.port}';
    final state = _randomState();

    final authUri = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
      'client_id': kGoogleDesktopClientId,
      'redirect_uri': redirect,
      'response_type': 'code',
      'scope': 'openid email profile',
      'state': state,
      'prompt': 'select_account',
    });

    String? code;
    String? failure;

    try {
      if (io.Platform.isMacOS) {
        await io.Process.run('open', [authUri.toString()]);
      } else {
        await io.Process.run(
          'rundll32',
          ['url.dll,FileProtocolHandler', authUri.toString()],
        );
      }

      await for (final request in server.timeout(const Duration(minutes: 3))) {
        final query = request.uri.queryParameters;
        if (!query.containsKey('code') && !query.containsKey('error')) {
          request.response.statusCode = 404;
          await request.response.close();
          continue;
        }

        if (query['state'] != state) {
          failure = 'Google sign-in could not be verified. Please try again.';
        } else if (query.containsKey('error')) {
          failure = 'Google sign-in was cancelled.';
        } else {
          code = query['code'];
        }

        final ok = failure == null;
        final heading = ok ? 'You are signed in' : 'Sign-in did not finish';
        final subtext = ok
            ? 'Your Google account is connected. You can close this tab and return to Palm Vibe.'
            : failure;
        final badgeBg = ok
            ? 'linear-gradient(135deg, rgba(139,92,246,0.35), rgba(224,64,251,0.28))'
            : 'linear-gradient(135deg, rgba(239,68,68,0.35), rgba(244,63,94,0.25))';
        final badgeBorder =
            ok ? 'rgba(196,181,253,0.45)' : 'rgba(252,165,165,0.45)';
        final badgeIcon = ok
            ? '<svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="#f3eeff" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><polyline points="20 6 9 17 4 12"/></svg>'
            : '<svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="#fecaca" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>';
        final pillText = ok ? 'CONNECTED' : 'NOT COMPLETED';
        final pillColor = ok ? '#c4b5fd' : '#fca5a5';

        request.response
          ..statusCode = 200
          ..headers.contentType = io.ContentType.html
          ..write(
            '<!doctype html><html lang="en"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>Palm Vibe — $heading</title>'
            '<link rel="icon" type="image/png" href="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAARkAAAEVCAYAAADU0pFsAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAP+lSURBVHhe7J13oGxVdf8/u5xzZube+wqP3ruACBYsSdRYY2/E8ktM7D0mmhijsUSJJkZj7BqjxmhiiSaKIooNEFFQiiAiIB2kw2u3zZyy9/r9sfaemXvfwxaNJW89hrkzc+acPfus/d2rL9hBO2gH7aAdtIN20A7aQTtoB+2gHbSDdtAO2kE7aAftoB20g3bQDtpBO2gH7aAdtIN+JcisfmMH/eaSiBjA/Nd/YTZvPteW5YK77bYfuuuu21gsLdWzCwsLVV0P3XA4KrquHYxGoyrGYGM01jkxxhgxxgrYznvbibjaOddUa2a6/qDsZudm6/W9maW9997Q7rzzPqG501xYf+Xd4hOegABijJHVY9pBv/m0A2R+Q+mcc84pvnXlQrX1shtnLr/8mpmlLQvr5rds3nlxeXknaWStMXZ3b80GjFtX+nJt27Ubuq6dFTGVtVQxSs8YvAjGWjfFJyLGEI0xwRjbCbRIV4uYBliSGDe3EjYbEzc5729zzt8SumZLf81g084bNty66847z++5697L+++yy+KB95qrjznmmHZ63DvoN492gMyvMYmI/drXsMPhZe5737uo/M53zttwzQ2X79Qut/t66+5QuupAi93Pm2KdBJmVVgYGmbH4nsOWEayEYL2xtETrscZ4Z7yxBARCJBqQLhANWIFowEQhGnCJfYwFY4wYayREBIkSRCKEKIbGezOKwmIUWTY2LoqwtYvddXRyVWeay2d3nr1qdt3cbYcccvjGww47tN5///t197sf0RgTV//mHfTrRztA5teMTj1V/FlnfbZ/2WWXrL3mmusOnd+yZd/YtvsURbnXoOof6Lzfo226PcIoDJBYeVNYRDDR4rBYHMYYLIBYRAREiCJYY8AYECHEiMSIAN45BLDGrHjOzNO2rZ7TgrUWADEgEggIxhi62CEiOOew1hJtjDZSR9uNlurFja601xVldVUbu+vqenRVOehds++Be1568MH7brnjHXcdPvGJTwzT87CDfn1oB8j8CpOI2O9/H3/22V8bXHz+RXucf/5FBy0tLh/po7+LEfZHzG5VVayNSK9tGydBrHPWOlcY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">'
            '<link rel="preconnect" href="https://googleapis.com">'
            '<link rel="preconnect" href="https://gstatic.com" crossorigin>'
            '<link href="https://googleapis.com" rel="stylesheet">'
            '<style>'
            '*{box-sizing:border-box;margin:0;padding:0}'
            'body{'
            'font-family:"Manrope","Segoe UI",system-ui,sans-serif;'
            'background:#0a0612;color:#f3eeff;min-height:100vh;'
            'display:flex;align-items:center;justify-content:center;'
            'overflow:hidden;position:relative;padding:24px;'
            '}'
            '.bg-img{position:fixed;inset:0;background:url("data:image/jpeg;base64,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") center/cover no-repeat;z-index:0}'
            '.bg-overlay{position:fixed;inset:0;background:radial-gradient(circle at center,rgba(10,6,18,0.66) 0%,rgba(10,6,18,0.92) 100%);z-index:1}'
            '.orb{position:fixed;border-radius:50%;filter:blur(90px);pointer-events:none;z-index:2}'
            '.orb-1{width:420px;height:420px;background:rgba(139,92,246,0.34);top:-110px;left:calc(50% - 320px)}'
            '.orb-2{width:380px;height:380px;background:rgba(224,64,251,0.24);bottom:-120px;right:calc(50% - 310px)}'
            '.card{'
            'position:relative;z-index:3;width:100%;max-width:440px;'
            'padding:40px 34px 36px;border-radius:28px;text-align:center;'
            'background:linear-gradient(135deg,rgba(255,255,255,0.14),rgba(224,64,251,0.11));'
            'backdrop-filter:blur(24px);-webkit-backdrop-filter:blur(24px);'
            'border:1.4px solid rgba(255,255,255,0.24);'
            'box-shadow:0 28px 70px rgba(0,0,0,0.65),inset 0 1px 0 rgba(255,255,255,0.22);'
            'animation:pop .55s cubic-bezier(.16,1,.3,1) both;'
            '}'
            '@keyframes pop{from{opacity:0;transform:translateY(16px) scale(.96)}to{opacity:1;transform:none}}'
            '.brand{'
            'display:inline-flex;align-items:center;gap:12px;'
            'padding:9px 22px 9px 12px;border-radius:999px;margin-bottom:28px;'
            'background:rgba(20,13,34,0.6);border:1.2px solid rgba(255,255,255,0.2);'
            'box-shadow:0 8px 24px rgba(0,0,0,0.3);'
            'font-family:"Sora",sans-serif;font-size:20px;font-weight:800;letter-spacing:-0.2px;color:#f3eeff;'
            '}'
            '.dot{width:8px;height:8px;border-radius:50%;background:#e040fb;box-shadow:0 0 10px #e040fb}'
            '.badge{'
            'width:68px;height:68px;border-radius:50%;margin:0 auto 20px;'
            'display:flex;align-items:center;justify-content:center;'
            'background:$badgeBg;border:1.5px solid $badgeBorder;'
            'box-shadow:0 12px 30px rgba(0,0,0,0.35);'
            '}'
            '.pill{'
            'display:inline-block;font-size:11px;font-weight:800;letter-spacing:1.2px;'
            'color:$pillColor;margin-bottom:8px;'
            '}'
            'h1{'
            'font-family:"Sora","Segoe UI",sans-serif;font-size:26px;font-weight:700;'
            'letter-spacing:-0.4px;line-height:1.2;margin-bottom:12px;color:#f3eeff;'
            '}'
            'p{font-size:14.5px;line-height:1.55;color:#c7bddf;margin-bottom:24px}'
            '.hint{'
            'padding:12px 16px;border-radius:16px;'
            'background:rgba(10,6,18,0.45);border:1px solid rgba(255,255,255,0.12);'
            'font-size:13px;font-weight:700;color:#9c8fbf;'
            '}'
            '</style></head><body>'
            '<div class="bg-img"></div><div class="bg-overlay"></div>'
            '<div class="orb orb-1"></div><div class="orb orb-2"></div>'
            '<div class="card">'
            '<div class="brand"><img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAARkAAAEVCAYAAADU0pFsAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAP+lSURBVHhe7J13oGxVdf8/u5xzZube+wqP3ruACBYsSdRYY2/E8ktM7D0mmhijsUSJJkZj7BqjxmhiiSaKIooNEFFQiiAiIB2kw2u3zZyy9/r9sfaemXvfwxaNJW89hrkzc+acPfus/d2rL9hBO2gH7aAdtIN20A7aQTtoB+2gHbSDdtAO2kE7aAftoB20g3bQDtpBO2gH7aAdtIN+JcisfmMH/eaSiBjA/Nd/YTZvPteW5YK77bYfuuuu21gsLdWzCwsLVV0P3XA4KrquHYxGoyrGYGM01jkxxhgxxgrYznvbibjaOddUa2a6/qDsZudm6/W9maW9997Q7rzzPqG501xYf+Xd4hOegABijJHVY9pBv/m0A2R+Q+mcc84pvnXlQrX1shtnLr/8mpmlLQvr5rds3nlxeXknaWStMXZ3b80GjFtX+nJt27Ubuq6dFTGVtVQxSs8YvAjGWjfFJyLGEI0xwRjbCbRIV4uYBliSGDe3EjYbEzc5729zzt8SumZLf81g084bNty66847z++5697L+++yy+KB95qrjznmmHZ63DvoN492gMyvMYmI/drXsMPhZe5737uo/M53zttwzQ2X79Qut/t66+5QuupAi93Pm2KdBJmVVgYGmbH4nsOWEayEYL2xtETrscZ4Z7yxBARCJBqQLhANWIFowEQhGnCJfYwFY4wYayREBIkSRCKEKIbGezOKwmIUWTY2LoqwtYvddXRyVWeay2d3nr1qdt3cbYcccvjGww47tN5///t197sf0RgTV//mHfTrRztA5teMTj1V/FlnfbZ/2WWXrL3mmusOnd+yZd/YtvsURbnXoOof6Lzfo226PcIoDJBYeVNYRDDR4rBYHMYYLIBYRAREiCJYY8AYECHEiMSIAN45BLDGrHjOzNO2rZ7TgrUWADEgEggIxhi62CEiOOew1hJtjDZSR9uNlurFja601xVldVUbu+vqenRVOehds++Be1568MH7brnjHXcdPvGJTwzT87CDfn1oB8j8CpOI2O9/H3/22V8bXHz+RXucf/5FBy0tLh/po7+LEfZHzG5VVayNSK9tGydBrHPWOlcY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" width="36" height="36" style="border-radius:50%;object-fit:cover;display:block;box-shadow:0 0 14px rgba(224,64,251,0.45)">Palm Vibe</div>'
            '<div class="badge">$badgeIcon</div>'
            '<div class="pill">$pillText</div>'
            '<h1>$heading</h1>'
            '<p>$subtext</p>'
            '<div class="hint">It is safe to close this browser tab now.</div>'
            '</div></body></html>',
          );
        await request.response.close();
        break;
      }
    } on TimeoutException {
      failure = 'Google sign-in timed out. Please try again.';
    } finally {
      await server.close(force: true);
    }

    if (failure != null) throw _AuthError(failure);
    if (code == null) throw _AuthError('Google sign-in did not finish.');

    final response = await http.post(
      Uri.parse('https://oauth2.googleapis.com/token'),
      body: {
        'code': code,
        'client_id': kGoogleDesktopClientId,
        'client_secret': kGoogleDesktopClientSecret,
        'redirect_uri': redirect,
        'grant_type': 'authorization_code',
      },
    ).timeout(const Duration(seconds: 20));

    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final token = decoded is Map ? decoded['id_token'] : null;
    if (response.statusCode != 200 || token is! String) {
      throw _AuthError('Google did not accept the sign-in. Please try again.');
    }
    return token;
  }
}

// ---------------------------------------------------------------------------
// Login screen
// ---------------------------------------------------------------------------
enum _Mode { signIn, signUp, profile }

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, this.onBackToProfiles});

  final VoidCallback? onBackToProfiles;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();

  final _username = TextEditingController();
  final _first = TextEditingController();
  final _last = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();

  _Mode _mode = _Mode.signIn;
  Uint8List? _avatar;
  bool _avatarError = false;
  int? _age;
  String _iso = _deviceCountry;
  String _dial = '';

  bool _rememberMe = SessionGate.rememberMe;
  bool _busy = false;
  String? _error;
  String? _info;

  // A Firebase login that still needs its profile saved on the server
  _FbSession? _pending;

  @override
  void dispose() {
    for (final c in [
      _username,
      _first,
      _last,
      _phone,
      _email,
      _password,
      _confirm,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _setMode(_Mode mode) {
    setState(() {
      _mode = mode;
      _error = null;
      _info = null;
    });
  }

  Future<void> _run(Future<void> Function() job) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });

    String? failure;
    try {
      await job();
    } on _AuthError catch (e) {
      failure = e.message;
    } on TimeoutException {
      failure = 'The server took too long to answer. Please try again.';
    } on io.SocketException {
      failure = 'Could not reach the server. Check your connection.';
    } on http.ClientException {
      failure = 'Could not reach the server. Check your connection.';
    } catch (e) {
      failure = 'Something went wrong: $e';
    }

    if (!mounted) return;
    setState(() {
      _busy = false;
      if (failure != null) _error = failure;
    });
  }

  // --- flows ---------------------------------------------------------------

  Future<void> _connect(String username, String sessionToken) async {
    SessionGate.rememberMe = _rememberMe;
    final ok = await Api.instance.connect(
      Api.instance.baseUrl,
      username,
      sessionToken,
    );
    if (!ok) {
      throw _AuthError(
        'You are signed in, but the server did not accept the session. '
        'Please try again.',
      );
    }
    await SessionGate.signIn();
  }

  /// A Firebase login succeeded: ask the server for a session. If this person
  /// has no profile on the server yet, collect it first.
  Future<void> _afterFirebase(_FbSession session) async {
    if (!Api.instance.serverAvailable) {
      final found = await Api.instance.discover();
      if (found != null) {
        Api.instance.baseUrl = found;
        Api.instance.serverAvailable = true;
      }
    }
    final reply = await _Server.post(
      '/api/auth/firebase',
      {'idToken': session.idToken},
    );

    if (reply['registered'] == true) {
      await _connect('${reply['username']}', '${reply['sessionToken']}');
      return;
    }

    _pending = session;
    if (_first.text.trim().isEmpty) _first.text = session.firstName;
    if (_last.text.trim().isEmpty) _last.text = session.lastName;
    _email.text = session.email;

    // Suggest a username from the first name; the person can change it
    if (_username.text.trim().isEmpty) {
      _username.text =
          session.firstName.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_]'), '');
    }

    if (_avatar == null && session.photoUrl.isNotEmpty) {
      try {
        var url = session.photoUrl;
        url = url.replaceFirst(RegExp(r'=s\d+-c$'), '=s400-c');
        final photo =
            await http.get(Uri.parse(url)).timeout(const Duration(seconds: 10));
        if (photo.statusCode == 200 && photo.bodyBytes.isNotEmpty) {
          _avatar = photo.bodyBytes;
        }
      } catch (_) {}
    }

    if (!mounted) return;
    setState(() {
      _mode = _Mode.profile;
      _info = 'Almost done. Pick a username and tell us a little about you.';
    });
  }

  Future<void> _register() async {
    final session = _pending;
    if (session == null) {
      throw _AuthError('Please sign in again.');
    }

    if (!Api.instance.serverAvailable) {
      final found = await Api.instance.discover();
      if (found != null) {
        Api.instance.baseUrl = found;
        Api.instance.serverAvailable = true;
      }
    }

    final reply = await _Server.post('/api/auth/register', {
      'idToken': session.idToken,
      'username': _username.text.trim(),
      'firstName': _first.text.trim(),
      'lastName': _last.text.trim(),
      'phone': _composePhone(_dial, _phone.text),
      'age': _age,
      'avatar': base64Encode(_avatar!),
    });

    await _connect('${reply['username']}', '${reply['sessionToken']}');
  }

  bool _validateProfile() {
    final formOk = _formKey.currentState?.validate() ?? false;
    final avatarOk = _avatar != null;
    if (!avatarOk) setState(() => _avatarError = true);
    return formOk && avatarOk;
  }

  Future<void> _signInEmail() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    await _run(() async {
      final session = await _Fb.signIn(_email.text.trim(), _password.text);
      await _afterFirebase(session);
    });
  }

  Future<void> _signUpEmail() async {
    if (!_validateProfile()) return;
    await _run(() async {
      final session = await _Fb.signUp(_email.text.trim(), _password.text);
      _pending = session;
      try {
        await _register();
      } catch (_) {
        // The Firebase account exists now, so a retry only needs the profile
        // (for example a different username if that one was taken)
        if (mounted) setState(() => _mode = _Mode.profile);
        rethrow;
      }
    });
  }

  Future<void> _finishProfile() async {
    if (!_validateProfile()) return;
    await _run(_register);
  }

  Future<void> _google() async {
    await _run(() async {
      final googleToken = await _Google.idToken();
      final session = await _Fb.withGoogle(googleToken);
      await _afterFirebase(session);
    });
  }

  Future<void> _forgotPassword() async {
    final email = _email.text.trim();
    if (!email.contains('@')) {
      setState(() {
        _error = 'Type your email above first, then tap "Forgot password?".';
        _info = null;
      });
      return;
    }
    await _run(() async {
      await _Fb.sendPasswordReset(email);
      if (mounted) {
        setState(() => _info = 'Password reset email sent to $email.');
      }
    });
  }

  // --- UI pieces -----------------------------------------------------------

  InputDecoration _decoration(String label) =>
      InputDecoration(labelText: label, filled: true);

  String? _required(String? value, String message) =>
      (value == null || value.trim().isEmpty) ? message : null;

  String? _emailValidator(String? value) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return 'Enter your email';
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(text)) {
      return 'That email does not look right';
    }
    return null;
  }

  String? _usernameValidator(String? value) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return 'Pick a username';
    if (!RegExp(r'^[A-Za-z0-9_]{3,20}$').hasMatch(text)) {
      return '3-20 letters, numbers or _';
    }
    return null;
  }

  Widget _emailField({bool locked = false}) {
    return TextFormField(
      controller: _email,
      enabled: !locked,
      keyboardType: TextInputType.emailAddress,
      textInputAction: TextInputAction.next,
      decoration: _decoration('Email'),
      validator: _emailValidator,
    );
  }

  Widget _passwordFields({required bool confirm}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          controller: _password,
          obscureText: true,
          textInputAction:
              confirm ? TextInputAction.next : TextInputAction.done,
          onFieldSubmitted: (_) {
            if (!confirm && !_busy) _signInEmail();
          },
          decoration: _decoration('Password'),
          validator: (value) {
            final text = value ?? '';
            if (text.isEmpty) return 'Enter your password';
            if (confirm && text.length < 8) {
              return 'Use at least 8 characters';
            }
            return null;
          },
        ),
        if (confirm) ...[
          const SizedBox(height: 14),
          TextFormField(
            controller: _confirm,
            obscureText: true,
            textInputAction: TextInputAction.done,
            decoration: _decoration('Confirm password'),
            validator: (value) =>
                value != _password.text ? 'Passwords do not match' : null,
          ),
        ],
      ],
    );
  }

  Widget _profileFields({required bool lockEmail, required bool withPassword}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: AvatarPicker(
            bytes: _avatar,
            hasError: _avatarError,
            onChanged: (bytes) => setState(() {
              _avatar = bytes;
              _avatarError = false;
            }),
          ),
        ),
        const SizedBox(height: 22),
        TextFormField(
          controller: _username,
          textInputAction: TextInputAction.next,
          decoration: _decoration('Username'),
          validator: _usernameValidator,
        ),
        const SizedBox(height: 14),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextFormField(
                controller: _first,
                textInputAction: TextInputAction.next,
                textCapitalization: TextCapitalization.words,
                decoration: _decoration('First name'),
                validator: (v) => _required(v, 'Required'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextFormField(
                controller: _last,
                textInputAction: TextInputAction.next,
                textCapitalization: TextCapitalization.words,
                decoration: _decoration('Last name'),
                validator: (v) => _required(v, 'Required'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _emailField(locked: lockEmail),
        const SizedBox(height: 14),
        _PhoneField(
          controller: _phone,
          initialSelection: _iso,
          onCountry: (iso, dial) {
            _iso = iso;
            _dial = dial;
          },
        ),
        const SizedBox(height: 14),
        DropdownButtonFormField<int>(
          initialValue: _age,
          menuMaxHeight: 320,
          decoration: _decoration('Age'),
          items: [
            for (var age = 13; age <= 100; age++)
              DropdownMenuItem<int>(value: age, child: Text('$age')),
          ],
          onChanged: (value) => setState(() => _age = value),
          validator: (value) => value == null ? 'Pick your age' : null,
        ),
        if (withPassword) ...[
          const SizedBox(height: 14),
          _passwordFields(confirm: true),
        ],
      ],
    );
  }

  Widget _primaryButton(String label, VoidCallback onPressed) {
    return FilledButton(
      onPressed: _busy ? null : onPressed,
      child: _busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(label),
    );
  }

  Widget _googleButton() {
    if (!_Google.configured) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 16),
        Row(
          children: [
            const Expanded(child: Divider()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text('or', style: Theme.of(context).textTheme.bodySmall),
            ),
            const Expanded(child: Divider()),
          ],
        ),
        const SizedBox(height: 16),
        OutlinedButton.icon(
          onPressed: _busy ? null : _google,
          icon: const Icon(Icons.g_mobiledata_rounded, size: 30),
          label: const Text('Continue with Google'),
        ),
      ],
    );
  }

  Widget _rememberRow() {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: _busy ? null : () => setState(() => _rememberMe = !_rememberMe),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 24,
              height: 24,
              child: Checkbox(
                value: _rememberMe,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _rememberMe = v ?? true),
              ),
            ),
            const SizedBox(width: 8),
            Text('Remember me',
                style: bodyStyle(13.5, color: AppColors.textDim)),
          ],
        ),
      ),
    );
  }

  Widget _link(String label, VoidCallback onPressed) {
    return TextButton(
      onPressed: _busy ? null : onPressed,
      child: Text(label),
    );
  }

  Widget _messages() {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_info != null) ...[
          const SizedBox(height: 12),
          Text(
            _info!,
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.primary, fontSize: 13),
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.redAccent, fontSize: 13),
          ),
        ],
      ],
    );
  }

  List<Widget> _body() {
    switch (_mode) {
      case _Mode.signIn:
        return [
          _emailField(),
          const SizedBox(height: 14),
          _passwordFields(confirm: false),
          Row(
            children: [
              _rememberRow(),
              const Spacer(),
              _link('Forgot password?', _forgotPassword),
            ],
          ),
          _messages(),
          const SizedBox(height: 18),
          _primaryButton('Sign in', _signInEmail),
          _googleButton(),
          const SizedBox(height: 12),
          _link('New here? Create an account', () => _setMode(_Mode.signUp)),
        ];

      case _Mode.signUp:
        return [
          _profileFields(lockEmail: false, withPassword: true),
          const SizedBox(height: 10),
          _rememberRow(),
          _messages(),
          const SizedBox(height: 22),
          _primaryButton('Create account', _signUpEmail),
          _googleButton(),
          const SizedBox(height: 12),
          _link(
              'Already have an account? Sign in', () => _setMode(_Mode.signIn)),
        ];

      case _Mode.profile:
        return [
          _profileFields(lockEmail: true, withPassword: false),
          _messages(),
          const SizedBox(height: 22),
          _primaryButton('Save and continue', _finishProfile),
          const SizedBox(height: 12),
          _link('Use a different account', () {
            _pending = null;
            _setMode(_Mode.signIn);
          }),
        ];
    }
  }

  String get _title {
    switch (_mode) {
      case _Mode.signIn:
        return 'Sign in';
      case _Mode.signUp:
        return 'Create your account';
      case _Mode.profile:
        return 'Finish setting up';
    }
  }

  String get _subtitle {
    switch (_mode) {
      case _Mode.signIn:
        return 'Welcome back to Palm Vibe.';
      case _Mode.signUp:
        return 'Cinema in your pocket. It only takes a minute.';
      case _Mode.profile:
        return 'Add your details to continue.';
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dim = theme.colorScheme.onSurface.withAlpha(150);

    return Scaffold(
      body: Column(
        children: [
          if (PlatformEnv.isDesktop)
            Container(
              height: 44,
              decoration: const BoxDecoration(
                color: AppColors.bg,
                border: Border(bottom: BorderSide(color: AppColors.line)),
              ),
              child: Row(
                children: [
                  if (widget.onBackToProfiles != null)
                    IconButton(
                      tooltip: 'Back to profiles',
                      onPressed: _busy ? null : widget.onBackToProfiles,
                      icon: const Icon(Icons.arrow_back_rounded, size: 20),
                    ),
                  Expanded(
                    child: DragToMoveArea(
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: widget.onBackToProfiles != null ? 4 : 16,
                        ),
                        child: Row(
                          children: [
                            Image.asset(
                              AppConfig.logoAsset,
                              width: 22,
                              height: 22,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.play_circle_fill_rounded,
                                size: 22,
                                color: AppColors.primary,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(AppConfig.appName, style: bodyStyle(12.5)),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const WindowButtons(height: 44),
                ],
              ),
            ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 32, vertical: 32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Form(
                    key: _formKey,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: ClipOval(
                            child: Image.asset(
                              'assets/icon/app_icon.png',
                              width: 64,
                              height: 64,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Icon(
                                Icons.play_circle_fill_rounded,
                                size: 64,
                                color: theme.colorScheme.primary,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          _title,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.headlineMedium,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _subtitle,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: dim, fontSize: 14),
                        ),
                        const SizedBox(height: 28),
                        ..._body(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Round profile-picture drop area
// ---------------------------------------------------------------------------
class AvatarPicker extends StatefulWidget {
  const AvatarPicker({
    super.key,
    required this.bytes,
    required this.onChanged,
    this.hasError = false,
  });

  final Uint8List? bytes;
  final ValueChanged<Uint8List> onChanged;
  final bool hasError;

  @override
  State<AvatarPicker> createState() => _AvatarPickerState();
}

class _AvatarPickerState extends State<AvatarPicker> {
  static const double _size = 132;
  bool _hover = false;
  bool _dragging = false;

  static const _imageExtensions = [
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
    '.bmp'
  ];

  bool _isImage(String name) {
    final lower = name.toLowerCase();
    return _imageExtensions.any(lower.endsWith);
  }

  void _toast(String message) {
    SocialService.instance.toast(message);
  }

  Future<void> _pick() async {
    try {
      final PlatformFile? file = await FilePicker.pickFile(
        type: FileType.image,
      );
      if (file == null) return;

      final Uint8List bytes = await _readPickedBytes(file);
      await _crop(bytes);
    } catch (_) {
      _toast('Could not open the file picker.');
    }
  }

  Future<void> _crop(Uint8List bytes) async {
    ui.Image image;
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      image = frame.image;
    } catch (_) {
      _toast('That file is not an image Palm Vibe can read.');
      return;
    }

    if (!mounted) {
      image.dispose();
      return;
    }

    // The dialog disposes the image itself, after its closing animation has
    // finished painting. Disposing here would be too early.
    final cropped = await showDialog<Uint8List>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _CropDialog(image: image),
    );

    if (cropped != null) widget.onChanged(cropped);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active = _hover || _dragging;
    final borderColor = widget.hasError
        ? Colors.redAccent
        : active
            ? scheme.primary
            : scheme.onSurface.withAlpha(70);
    final hasImage = widget.bytes != null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        DropTarget(
          onDragEntered: (_) => setState(() => _dragging = true),
          onDragExited: (_) => setState(() => _dragging = false),
          onDragDone: (details) async {
            setState(() => _dragging = false);
            if (details.files.isEmpty) return;
            final file = details.files.first;
            if (!_isImage(file.name)) {
              _toast('Please drop an image file.');
              return;
            }
            await _crop(await file.readAsBytes());
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              onTap: _pick,
              child: SizedBox(
                width: _size,
                height: _size,
                child: Stack(
                  children: [
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      width: _size,
                      height: _size,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: scheme.onSurface.withAlpha(active ? 28 : 14),
                        border: Border.all(
                          color: borderColor,
                          width: active ? 2.5 : 1.5,
                        ),
                      ),
                      child: ClipOval(
                        child: hasImage
                            ? Image.memory(
                                widget.bytes!,
                                width: _size,
                                height: _size,
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                              )
                            : Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.add_a_photo_outlined,
                                    size: 30,
                                    color: scheme.onSurface.withAlpha(170),
                                  ),
                                  const SizedBox(height: 8),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 18,
                                    ),
                                    child: Text(
                                      _dragging
                                          ? 'Drop it here'
                                          : 'Drop a photo\nor click',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 12,
                                        height: 1.3,
                                        color: scheme.onSurface.withAlpha(170),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                      ),
                    ),
                    if (hasImage)
                      Positioned(
                        right: 4,
                        bottom: 4,
                        child: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: scheme.primary,
                          ),
                          child: Icon(
                            Icons.edit_rounded,
                            size: 16,
                            color: scheme.onPrimary,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          widget.hasError ? 'Please add a profile picture' : 'Profile picture',
          style: TextStyle(
            fontSize: 12,
            color: widget.hasError
                ? Colors.redAccent
                : scheme.onSurface.withAlpha(150),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Crop dialog: the whole picture is shown with a square crop frame. Drag the
// frame to move it, drag a corner to resize it (or use the mouse wheel / zoom
// slider). The circle shows exactly how the profile picture will look.
// ---------------------------------------------------------------------------
class _CropDialog extends StatefulWidget {
  const _CropDialog({required this.image});

  final ui.Image image;

  @override
  State<_CropDialog> createState() => _CropDialogState();
}

enum _DragMode { none, move, topLeft, topRight, bottomLeft, bottomRight }

class _CropDialogState extends State<_CropDialog> {
  static const double _boxW = 440; // work area
  static const double _boxH = 340;
  static const double _grab = 22; // how close to a corner counts as grabbing it
  static const double _maxZoom = 8;
  static const int _outSize = 400; // saved picture, in pixels

  late final Rect _img; // where the picture is drawn inside the work area
  late final double _maxSize;
  late final double _minSize;
  late Rect _crop;

  _DragMode _mode = _DragMode.none;
  Offset _anchor = Offset.zero; // the corner that stays put while resizing
  MouseCursor _cursor = SystemMouseCursors.basic;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final w = widget.image.width.toDouble();
    final h = widget.image.height.toDouble();
    final fit = math.min(_boxW / w, _boxH / h);
    final dw = w * fit;
    final dh = h * fit;

    _img = Rect.fromLTWH((_boxW - dw) / 2, (_boxH - dh) / 2, dw, dh);
    _maxSize = math.min(dw, dh);
    _minSize = math.min(_maxSize, math.max(32.0, _maxSize / _maxZoom));

    final start = _maxSize * 0.9;
    _crop = Rect.fromCenter(center: _img.center, width: start, height: start);
  }

  @override
  void dispose() {
    widget.image.dispose();
    super.dispose();
  }

  double get _zoomMax => _maxSize / _minSize;
  double get _zoom => (_maxSize / _crop.width).clamp(1.0, _zoomMax).toDouble();

  Rect _clampRect(Rect r) {
    final size = r.width.clamp(_minSize, _maxSize).toDouble();
    final left = r.left.clamp(_img.left, _img.right - size).toDouble();
    final top = r.top.clamp(_img.top, _img.bottom - size).toDouble();
    return Rect.fromLTWH(left, top, size, size);
  }

  void _setZoom(double zoom) {
    final size = (_maxSize / zoom).clamp(_minSize, _maxSize).toDouble();
    _crop = _clampRect(
      Rect.fromCenter(center: _crop.center, width: size, height: size),
    );
  }

  _DragMode _hit(Offset p) {
    bool near(Offset corner) => (p - corner).distance <= _grab;
    if (near(_crop.topLeft)) return _DragMode.topLeft;
    if (near(_crop.topRight)) return _DragMode.topRight;
    if (near(_crop.bottomLeft)) return _DragMode.bottomLeft;
    if (near(_crop.bottomRight)) return _DragMode.bottomRight;
    if (_crop.contains(p)) return _DragMode.move;
    return _DragMode.none;
  }

  MouseCursor _cursorFor(_DragMode mode) {
    switch (mode) {
      case _DragMode.topLeft:
      case _DragMode.bottomRight:
        return SystemMouseCursors.resizeUpLeftDownRight;
      case _DragMode.topRight:
      case _DragMode.bottomLeft:
        return SystemMouseCursors.resizeUpRightDownLeft;
      case _DragMode.move:
        return SystemMouseCursors.move;
      case _DragMode.none:
        return SystemMouseCursors.basic;
    }
  }

  void _resize(Offset p) {
    final dx = p.dx - _anchor.dx;
    final dy = p.dy - _anchor.dy;
    final sx = dx >= 0 ? 1.0 : -1.0;
    final sy = dy >= 0 ? 1.0 : -1.0;
    final room = math.min(
      sx > 0 ? _img.right - _anchor.dx : _anchor.dx - _img.left,
      sy > 0 ? _img.bottom - _anchor.dy : _anchor.dy - _img.top,
    );
    final size = math
        .max(dx.abs(), dy.abs())
        .clamp(_minSize, math.max(_minSize, room))
        .toDouble();
    _crop = _clampRect(
      Rect.fromPoints(_anchor, _anchor + Offset(sx * size, sy * size)),
    );
  }

  void _onPanStart(DragStartDetails details) {
    final mode = _hit(details.localPosition);
    switch (mode) {
      case _DragMode.topLeft:
        _anchor = _crop.bottomRight;
        break;
      case _DragMode.topRight:
        _anchor = _crop.bottomLeft;
        break;
      case _DragMode.bottomLeft:
        _anchor = _crop.topRight;
        break;
      case _DragMode.bottomRight:
        _anchor = _crop.topLeft;
        break;
      case _DragMode.move:
      case _DragMode.none:
        break;
    }
    setState(() => _mode = mode);
  }

  void _onPanUpdate(DragUpdateDetails details) {
    if (_mode == _DragMode.none) return;
    setState(() {
      if (_mode == _DragMode.move) {
        _crop = _clampRect(_crop.shift(details.delta));
      } else {
        _resize(details.localPosition);
      }
    });
  }

  Future<Uint8List> _export() async {
    final fit = _img.width / widget.image.width;
    final source = Rect.fromLTWH(
      (_crop.left - _img.left) / fit,
      (_crop.top - _img.top) / fit,
      _crop.width / fit,
      _crop.height / fit,
    );

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawImageRect(
      widget.image,
      source,
      Rect.fromLTWH(0, 0, _outSize.toDouble(), _outSize.toDouble()),
      Paint()
        ..filterQuality = FilterQuality.high
        ..isAntiAlias = true,
    );

    final picture = recorder.endRecording();
    final out = await picture.toImage(_outSize, _outSize);
    final data = await out.toByteData(format: ui.ImageByteFormat.png);
    out.dispose();
    return data!.buffer.asUint8List();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final bytes = await _export();
      if (mounted) Navigator.of(context).pop(bytes);
    } catch (_) {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _zoomRow(ColorScheme scheme) {
    final canZoom = _zoomMax > 1.01;

    return Row(
      children: [
        IconButton(
          tooltip: 'Zoom out',
          visualDensity: VisualDensity.compact,
          onPressed:
              canZoom ? () => setState(() => _setZoom(_zoom - 0.5)) : null,
          icon: const Icon(Icons.zoom_out_rounded),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 6,
              activeTrackColor: scheme.primary,
              inactiveTrackColor: scheme.onSurface.withAlpha(55),
              thumbColor: scheme.primary,
              overlayColor: scheme.primary.withAlpha(40),
              trackShape: const RoundedRectSliderTrackShape(),
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 9),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
              activeTickMarkColor: Colors.transparent,
              inactiveTickMarkColor: Colors.transparent,
            ),
            child: Slider(
              value: _zoom,
              min: 1,
              max: canZoom ? _zoomMax : 1.01,
              onChanged:
                  canZoom ? (value) => setState(() => _setZoom(value)) : null,
            ),
          ),
        ),
        IconButton(
          tooltip: 'Zoom in',
          visualDensity: VisualDensity.compact,
          onPressed:
              canZoom ? () => setState(() => _setZoom(_zoom + 0.5)) : null,
          icon: const Icon(Icons.zoom_in_rounded),
        ),
        SizedBox(
          width: 42,
          child: Text(
            '${_zoom.toStringAsFixed(1)}x',
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12,
              color: scheme.onSurface.withAlpha(170),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Dialog(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Crop your photo',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 4),
            Text(
              'Drag the frame to move it and drag a corner to resize it. '
              'The circle is how your picture will look.',
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurface.withAlpha(150),
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: Listener(
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent) {
                    setState(() {
                      _setZoom(_zoom * (1 - event.scrollDelta.dy * 0.0015));
                    });
                  }
                },
                child: MouseRegion(
                  cursor: _cursor,
                  onHover: (event) {
                    final next = _cursorFor(_hit(event.localPosition));
                    if (next != _cursor) setState(() => _cursor = next);
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: _onPanStart,
                    onPanUpdate: _onPanUpdate,
                    onPanEnd: (_) => setState(() => _mode = _DragMode.none),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox(
                        width: _boxW,
                        height: _boxH,
                        child: CustomPaint(
                          painter: _CropPainter(
                            image: widget.image,
                            imageRect: _img,
                            crop: _crop,
                            accent: scheme.primary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            _zoomRow(scheme),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _saving ? null : () => Navigator.of(context).pop(),
                  child: const Text('Cancel'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Use photo'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _CropPainter extends CustomPainter {
  const _CropPainter({
    required this.image,
    required this.imageRect,
    required this.crop,
    required this.accent,
  });

  final ui.Image image;
  final Rect imageRect;
  final Rect crop;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
        Offset.zero & size, Paint()..color = const Color(0xFF111111));

    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      imageRect,
      Paint()..filterQuality = FilterQuality.medium,
    );

    // Dim everything outside the circle that will become the profile picture
    final shade = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addOval(crop);
    canvas.drawPath(shade, Paint()..color = Colors.black.withAlpha(150));

    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = Colors.white.withAlpha(210);
    canvas.drawRect(crop, line);
    canvas.drawOval(crop, line..color = Colors.white.withAlpha(120));

    // Corner handles
    for (final corner in [
      crop.topLeft,
      crop.topRight,
      crop.bottomLeft,
      crop.bottomRight,
    ]) {
      canvas.drawCircle(corner, 8, Paint()..color = Colors.white);
      canvas.drawCircle(
        corner,
        8,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5
          ..color = accent,
      );
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) =>
      old.image != image ||
      old.imageRect != imageRect ||
      old.crop != crop ||
      old.accent != accent;
}

// ---------------------------------------------------------------------------
// Who is signed in (loaded from the server's /api/me)
// ---------------------------------------------------------------------------
class ProfileStore extends ChangeNotifier {
  ProfileStore._();
  static final ProfileStore instance = ProfileStore._();

  static const String _avatarKey = 'palmvibe_cached_avatar';
  static const String _userKey = 'palmvibe_cached_profile_user';

  bool loaded = false;
  bool legacy = true; // original hamza/mehwish-style logins have no profile
  String username = '';
  Map<String, dynamic>? profile;
  Uint8List? avatar;

  Future<void> loadCached() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedUser = prefs.getString(_userKey) ?? '';
      final b64 = prefs.getString(_avatarKey) ?? '';
      if (cachedUser.isNotEmpty) {
        username = cachedUser;
        legacy = false;
      }
      if (b64.isNotEmpty) {
        avatar = base64Decode(b64);
      }
      if (cachedUser.isNotEmpty || avatar != null) {
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> _saveCached() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (username.isNotEmpty) {
        await prefs.setString(_userKey, username);
      }
      if (avatar != null && avatar!.isNotEmpty) {
        await prefs.setString(_avatarKey, base64Encode(avatar!));
      } else {
        await prefs.remove(_avatarKey);
      }
    } catch (_) {}
  }

  Future<void> _clearCached() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_avatarKey);
      await prefs.remove(_userKey);
    } catch (_) {}
  }

  static String get base {
    var b = Api.instance.baseUrl.trim();
    if (!b.startsWith('http')) b = 'http://$b';
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  static Map<String, String> get authHeaders {
    final credentials = '${Api.instance.username}:${Api.instance.password}';
    final token = base64Encode(utf8.encode(credentials));
    return {
      'Authorization': 'Basic $token',
      'ngrok-skip-browser-warning': 'true',
    };
  }

  /// The username is what the profile card shows.
  String get displayName {
    if (!legacy && username.isNotEmpty) return username;
    final raw = username.isNotEmpty ? username : Api.instance.username;
    if (raw.isEmpty) return 'Account';
    return raw[0].toUpperCase() + raw.substring(1);
  }

  String get subtitle {
    final p = profile;
    if (p != null && '${p['email'] ?? ''}'.isNotEmpty) return '${p['email']}';
    return '';
  }

  Future<void> refresh() async {
    try {
      final response = await http
          .get(Uri.parse('$base/api/me'), headers: authHeaders)
          .timeout(const Duration(seconds: 15));
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (response.statusCode != 200 ||
          decoded is! Map ||
          decoded['success'] != true) {
        return;
      }

      legacy = decoded['legacy'] == true;
      username = '${decoded['username'] ?? Api.instance.username}';
      profile = null;
      avatar = null;

      if (!legacy && decoded['profile'] is Map) {
        profile = Map<String, dynamic>.from(decoded['profile'] as Map);
        username = '${profile!['username'] ?? username}';
        if (profile!['hasAvatar'] == true) {
          try {
            final photo = await http
                .get(Uri.parse('$base/api/me/avatar'), headers: authHeaders)
                .timeout(const Duration(seconds: 15));
            if (photo.statusCode == 200 && photo.bodyBytes.isNotEmpty) {
              avatar = photo.bodyBytes;
            }
          } catch (_) {}
        }
      }

      try {
        final profRes = await http
            .get(
                Uri.parse('$base/api/profile/${Uri.encodeComponent(username)}'),
                headers: authHeaders)
            .timeout(const Duration(seconds: 15));
        final profDecoded = jsonDecode(utf8.decode(profRes.bodyBytes));
        if (profRes.statusCode == 200 &&
            profDecoded is Map &&
            profDecoded['success'] == true &&
            profDecoded['profile'] is Map) {
          final cp = profDecoded['profile'] as Map;
          ProfileCustomCache.instance.updateLocal(
            username,
            '${cp['packId'] ?? 'default'}',
            '${cp['ringId'] ?? 'violet'}',
            '${cp['badge'] ?? 'Member'}',
          );
        }
      } catch (_) {}

      loaded = true;
      await _saveCached();
      await SessionGate.saveAccount(
        username: username,
        token: Api.instance.password,
        displayName: displayName,
        avatar: avatar,
      );
      notifyListeners();
    } catch (_) {}
  }

  void clear() {
    loaded = false;
    legacy = true;
    username = '';
    profile = null;
    avatar = null;
    unawaited(_clearCached());
    notifyListeners();
  }
}

enum _MenuAction { edit, switchProfile, signOut }

// ---------------------------------------------------------------------------
// The pill in the top bar: picture, username and an arrow that opens the menu
// ---------------------------------------------------------------------------

class ProfilePanelView extends StatefulWidget {
  const ProfilePanelView({
    super.key,
    required this.username,
    required this.isOwnProfile,
  });

  final String username;
  final bool isOwnProfile;

  @override
  State<ProfilePanelView> createState() => _ProfilePanelViewState();
}

class _ProfilePanelViewState extends State<ProfilePanelView>
    with SingleTickerProviderStateMixin {
  bool get _compact {
    final s = MediaQuery.of(context).size;
    return s.width < 780 || (!PlatformEnv.isDesktop && s.shortestSide < 600);
  }

  bool get _landscapePhone {
    final s = MediaQuery.of(context).size;
    return !PlatformEnv.isDesktop && s.width > s.height && s.shortestSide < 600;
  }
  late final AnimationController _animCtrl =
      AnimationController(vsync: this, duration: const Duration(seconds: 4))
        ..repeat();
  static const Color _accent = Color(0xFFE040FB);
  static const List<String> _defaultBadges = [
    // Unisex (5)
    'Member',
    'Movie Buff',
    'Binge Watcher',
    'Night Owl',
    'Cinema Critic',
    // Men (5)
    'Leading Man',
    'Cinema King',
    'Action Hero',
    'Cinephile Bro',
    'Reel Gentleman',
    // Women (5)
    'Leading Lady',
    'Cinema Queen',
    'Scream Queen',
    'Screen Goddess',
    'Drama Diva',
    // Animated (1 Boy + 1 Girl)
    'King of Cinema',
    'Empress of Drama',
  ];

  static const Set<String> _animBadges = {'King of Cinema', 'Empress of Drama'};

  bool _loading = true;
  bool _editing = false;
  bool _friendPreview = false;

  static const List<
          ({String id, String name, Color top, Color mid, Color accent})>
      _bgPresets = [
    (
      id: 'violet',
      name: 'Violet',
      top: Color(0xFF4A1878),
      mid: Color(0xFF281242),
      accent: Color(0xFFE040FB)
    ),
    (
      id: 'crimson',
      name: 'Crimson',
      top: Color(0xFF6E1423),
      mid: Color(0xFF330D16),
      accent: Color(0xFFFF1744)
    ),
    (
      id: 'cyan',
      name: 'Abyssal',
      top: Color(0xFF0E4D64),
      mid: Color(0xFF0B2738),
      accent: Color(0xFF00E5FF)
    ),
    (
      id: 'emerald',
      name: 'Emerald',
      top: Color(0xFF11523B),
      mid: Color(0xFF0C2B20),
      accent: Color(0xFF00E676)
    ),
    (
      id: 'gold',
      name: 'Noir Gold',
      top: Color(0xFF5C4314),
      mid: Color(0xFF2B200C),
      accent: Color(0xFFFFCA28)
    ),
    (
      id: 'sunset',
      name: 'Sunset',
      top: Color(0xFF6E2C14),
      mid: Color(0xFF33150B),
      accent: Color(0xFFFF6D00)
    ),
    (
      id: 'royal',
      name: 'Royal',
      top: Color(0xFF172E6E),
      mid: Color(0xFF0D1838),
      accent: Color(0xFF448AFF)
    ),
    (
      id: 'rose',
      name: 'Rose',
      top: Color(0xFF6B184B),
      mid: Color(0xFF300C23),
      accent: Color(0xFFFF4081)
    ),
    (
      id: 'teal',
      name: 'Teal',
      top: Color(0xFF0F4F4D),
      mid: Color(0xFF0A2928),
      accent: Color(0xFF1DE9B6)
    ),
    (
      id: 'obsidian',
      name: 'Obsidian',
      top: Color(0xFF2D313D),
      mid: Color(0xFF151820),
      accent: Color(0xFFB0BEC5)
    ),
    (
      id: 'anim_nebula',
      name: 'Nebula Pulse',
      top: Color(0xFF5E17EB),
      mid: Color(0xFF2A0E4D),
      accent: Color(0xFFE040FB)
    ),
    (
      id: 'anim_aurora',
      name: 'Cyber Aurora',
      top: Color(0xFF0B5D69),
      mid: Color(0xFF1A1B4B),
      accent: Color(0xFF00E5FF)
    ),
  ];

  static const List<({String id, String name, Color color})> _ringPresets = [
    (id: 'violet', name: 'Violet', color: Color(0xFFE040FB)),
    (id: 'crimson', name: 'Crimson', color: Color(0xFFFF1744)),
    (id: 'cyan', name: 'Abyssal', color: Color(0xFF00E5FF)),
    (id: 'emerald', name: 'Emerald', color: Color(0xFF00E676)),
    (id: 'gold', name: 'Noir Gold', color: Color(0xFFFFCA28)),
    (id: 'sunset', name: 'Sunset', color: Color(0xFFFF6D00)),
    (id: 'royal', name: 'Royal', color: Color(0xFF448AFF)),
    (id: 'rose', name: 'Rose', color: Color(0xFFFF4081)),
    (id: 'teal', name: 'Teal', color: Color(0xFF1DE9B6)),
    (id: 'obsidian', name: 'Obsidian', color: Color(0xFFB0BEC5)),
    (id: 'anim_prism', name: 'Prism Spin', color: Color(0xFF00E5FF)),
    (id: 'anim_pulse', name: 'Neon Pulse', color: Color(0xFFFF1744)),
  ];

  static const List<({String id, String name, Color c1, Color c2})>
      _underlayPresets = [
    (id: 'none', name: 'None', c1: Color(0x00000000), c2: Color(0x00000000)),
    (
      id: 'violet',
      name: 'Violet',
      c1: Color(0xFF3B1261),
      c2: Color(0xFF190A2E)
    ),
    (
      id: 'crimson',
      name: 'Crimson',
      c1: Color(0xFF59101E),
      c2: Color(0xFF240810)
    ),
    (id: 'cyan', name: 'Abyssal', c1: Color(0xFF0B3D52), c2: Color(0xFF081D2B)),
    (
      id: 'emerald',
      name: 'Emerald',
      c1: Color(0xFF0D422F),
      c2: Color(0xFF082118)
    ),
    (id: 'gold', name: 'Amber', c1: Color(0xFF4D360F), c2: Color(0xFF211707)),
    (id: 'rose', name: 'Rose', c1: Color(0xFF57123C), c2: Color(0xFF24081A)),
    (
      id: 'obsidian',
      name: 'Smoke',
      c1: Color(0xFF232733),
      c2: Color(0xFF11131A)
    ),
    (
      id: 'anim_stars',
      name: 'Starfield',
      c1: Color(0xFF2A1458),
      c2: Color(0xFF0D1B3E)
    ),
    (
      id: 'anim_plasma',
      name: 'Plasma Wave',
      c1: Color(0xFF6A11CB),
      c2: Color(0xFF00838F)
    ),
  ];

  String _bio = '';
  String _badge = 'Member';
  String _packId = 'default';
  String _savedUnlockedPackId = 'default';
  String _savedUnlockedBadge = 'Member';
  final Map<String, List<({String key, String label, MediaItem? item})>>
      _packChallengeItems = {};
  final Set<String> _packLookupDone = {};
  String _bgId = 'violet';
  String _ringId = 'violet';
  String _underlayId = 'none';
  String _bannerB64 = '';
  final GlobalKey _pfpKey = GlobalKey();
  final GlobalKey _headerKey = GlobalKey();
  bool _dropBanner = false;
  bool _dropAvatar = false;

  bool _isOverKey(GlobalKey key, Offset globalPos) {
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return false;
    final local = box.globalToLocal(globalPos);
    return local.dx >= 0 &&
        local.dy >= 0 &&
        local.dx <= box.size.width &&
        local.dy <= box.size.height;
  }

  bool _hideWatching = false;
  bool _hideCompleted = false;
  bool _hideWatchlist = false;
  Set<String> _hiddenTitles = {};

  bool _watchingPrivate = false;
  bool _completedPrivate = false;
  bool _watchlistPrivate = false;

  List<Map<String, dynamic>> _currentlyWatching = [];
  List<Map<String, dynamic>> _completed = [];
  List<Map<String, dynamic>> _watchlist = [];

  String _editPackId = 'default';
  String _editBadge = 'Member';
  String _editBgId = 'violet';
  String _editRingId = 'violet';
  String _editUnderlayId = 'none';
  bool _editHideWatching = false;
  bool _editHideCompleted = false;
  bool _editHideWatchlist = false;
  Set<String> _editHiddenTitles = {};
  Timer? _bioDebounce;
  late final TextEditingController _bioCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _editBadge = _badge;
    _loadProfile();
  }

  @override
  void didUpdateWidget(covariant ProfilePanelView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.username != widget.username) {
      _editing = false;
      _friendPreview = false;
      _loading = true;
      _packChallengeItems.clear();
      _packLookupDone.clear();
      _loadProfile();
    }
  }

  void _clearDropHooks() {
    final svc = SocialService.instance;
    svc.onProfileDragUpdate = null;
    svc.onProfileDragExit = null;
    svc.onProfileFileDrop = null;
  }

  @override
  void dispose() {
    _revertLockedPreviewIfNeeded();
    _clearDropHooks();
    _animCtrl.dispose();
    _bioDebounce?.cancel();
    _bioCtl.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _asMapList(dynamic raw) {
    if (raw is! List) return [];
    return [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  String _itemKey(Map<String, dynamic> item) =>
      '${item['title'] ?? item['name'] ?? ''}'.trim();
  String get _profCacheKey =>
      'palmvibe_prof_${widget.username.trim().toLowerCase()}';

  void _applyProfileMap(Map p, {bool asVisitor = false}) {
    _packId = '${p['packId'] ?? 'default'}';
    if (!PackUnlockStore.instance.isLocked(_packId, widget.username)) {
      _savedUnlockedPackId = _packId;
      _savedUnlockedBadge = '${p['badge'] ?? 'Member'}';
    }
    _bgId = '${p['bgId'] ?? 'violet'}';
    _ringId = '${p['ringId'] ?? 'violet'}';
    _underlayId = '${p['underlayId'] ?? 'none'}';
    _bannerB64 = '${p['bannerB64'] ?? ''}';
    _badge = '${p['badge'] ?? 'Member'}';
    _bio = '${p['bio'] ?? ''}';
    ProfileCustomCache.instance
        .updateLocal(widget.username, _packId, _ringId, _badge);
    _watchingPrivate = p['watchingPrivate'] == true;
    _completedPrivate = p['completedPrivate'] == true;
    _watchlistPrivate = p['watchlistPrivate'] == true;
    if (!asVisitor && p['privacy'] is Map) {
      final pr = p['privacy'] as Map;
      _hideWatching = pr['hideWatching'] == true;
      _hideCompleted = pr['hideCompleted'] == true;
      _hideWatchlist = pr['hideWatchlist'] == true;
      _hiddenTitles = {
        for (final t in (pr['hiddenTitles'] as List? ?? const [])) '$t'
      };
    }
    _currentlyWatching = [
      for (final x in (p['currentlyWatching'] as List? ?? const []))
        if (x is Map) Map<String, dynamic>.from(x)
    ];
    _completed = [
      for (final x in (p['completed'] as List? ?? const []))
        if (x is Map) Map<String, dynamic>.from(x)
    ];
    _watchlist = [
      for (final x in (p['watchlist'] as List? ?? const []))
        if (x is Map) Map<String, dynamic>.from(x)
    ];
  }

  Future<void> _restoreCachedProfile() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_profCacheKey);
      if (raw != null && raw.isNotEmpty && mounted) {
        final cached = jsonDecode(raw);
        if (cached is Map) {
          setState(() {
            _applyProfileMap(cached,
                asVisitor: !widget.isOwnProfile || _friendPreview);
            _loading = false;
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _saveCachedProfile() async {
    if (!widget.isOwnProfile) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _profCacheKey,
          jsonEncode({
            'packId': _packId,
            'bgId': _bgId,
            'ringId': _ringId,
            'underlayId': _underlayId,
            'bannerB64': _bannerB64,
            'badge': _badge,
            'bio': _bio,
            'privacy': {
              'hideWatching': _hideWatching,
              'hideCompleted': _hideCompleted,
              'hideWatchlist': _hideWatchlist,
              'hiddenTitles': _hiddenTitles.toList(),
            },
            'currentlyWatching': _currentlyWatching,
            'completed': _completed,
            'watchlist': _watchlist,
          }));
    } catch (_) {}
  }

  Future<void> _loadProfile() async {
    unawaited(_restoreCachedProfile());
    unawaited(ProfilePackRegistry.refreshFromServer());
    try {
      final viewAsFriend =
          widget.isOwnProfile && _friendPreview ? '?as=friend' : '';
      final uri = Api.instance.uri(
        '/api/profile/${Uri.encodeComponent(widget.username)}$viewAsFriend',
      );
      final res = await http
          .get(uri, headers: ProfileStore.authHeaders)
          .timeout(const Duration(seconds: 12));
      if (res.statusCode == 200) {
        final data = jsonDecode(utf8.decode(res.bodyBytes));
        if (data is Map && data['success'] == true && data['profile'] is Map) {
          final p = Map<String, dynamic>.from(data['profile'] as Map);
          final priv = p['privacy'] is Map
              ? Map<String, dynamic>.from(p['privacy'] as Map)
              : <String, dynamic>{};
          if (!mounted) return;
          setState(() {
            _bio = '${p['bio'] ?? ''}';
            _badge = '${p['badge'] ?? 'Member'}';
            _packId = '${p['packId'] ?? 'default'}';
            _bgId = '${p['bgId'] ?? 'violet'}';
            _ringId = '${p['ringId'] ?? 'violet'}';
            _underlayId = '${p['underlayId'] ?? 'none'}';
            _bannerB64 = '${p['bannerB64'] ?? ''}';
            _hideWatching = priv['hideWatching'] == true;
            _hideCompleted = priv['hideCompleted'] == true;
            _hideWatchlist = priv['hideWatchlist'] == true;
            _hiddenTitles = {
              for (final t in (priv['hiddenTitles'] as List? ?? const [])) '$t',
            };
            _watchingPrivate = p['watchingPrivate'] == true;
            _completedPrivate = p['completedPrivate'] == true;
            _watchlistPrivate = p['watchlistPrivate'] == true;
            _currentlyWatching = _asMapList(p['currentlyWatching']);
            _completed = _asMapList(p['completed']);
            _watchlist = _asMapList(p['watchlist']);
            if (!PackUnlockStore.instance.isLocked(_packId, widget.username)) {
              _savedUnlockedPackId = _packId;
              _savedUnlockedBadge = _badge;
            }
            _loading = false;
          });
          unawaited(PackUnlockStore.instance.ensureLoaded(
            widget.username,
            completedTitles: _completed.map(_itemKey),
          ));
          return;
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _loading = false);
  }

  static const _imgExts = ['.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp'];
  bool _isImgName(String n) => _imgExts.any(n.toLowerCase().endsWith);

  Future<void> _applyBannerBytes(Uint8List raw) async {
    try {
      var codec = await ui.instantiateImageCodec(raw);
      var frame = await codec.getNextFrame();
      final w = frame.image.width, h = frame.image.height;
      frame.image.dispose();
      if (w < 100 || h < 50) {
        SocialService.instance.toast('Image too small for banner', error: true);
        return;
      }
      const maxW = 960;
      final scale = w > maxW ? (maxW / w) : 1.0;
      codec = await ui.instantiateImageCodec(
        raw,
        targetWidth: math.max(1, (w * scale).round()),
        targetHeight: math.max(1, (h * scale).round()),
      );
      frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      final out = data?.buffer.asUint8List() ?? raw;
      if (out.length > 6 * 1024 * 1024) {
        SocialService.instance.toast('Banner must be under 6 MB', error: true);
        return;
      }
      setState(() => _bannerB64 = base64Encode(out));
      await _pushLiveCustomization();
      SocialService.instance.toast('Banner saved');
    } catch (_) {
      SocialService.instance.toast('Could not read banner image', error: true);
    }
  }

  Future<void> _pickBannerFile() async {
    SocialService.instance.holdOpen.value = true;
    try {
      final f = await FilePicker.pickFile(type: FileType.image);
      if (f != null) await _applyBannerBytes(await _readPickedBytes(f));
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      SocialService.instance.holdOpen.value = false;
    }
  }

  Future<void> _applyAvatarBytes(Uint8List raw) async {
    ui.Image img;
    try {
      final codec = await ui.instantiateImageCodec(raw);
      img = (await codec.getNextFrame()).image;
    } catch (_) {
      SocialService.instance.toast('Invalid image file', error: true);
      return;
    }
    if (!mounted) {
      img.dispose();
      return;
    }
    SocialService.instance.holdOpen.value = true;
    Uint8List? cropped;
    try {
      cropped = await showDialog<Uint8List>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _CropDialog(image: img),
      );
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      SocialService.instance.holdOpen.value = false;
    }
    if (cropped == null || !mounted) return;
    final p = ProfileStore.instance.profile ?? const <String, dynamic>{};
    try {
      final res = await http
          .post(
            Uri.parse('${ProfileStore.base}/api/me/profile'),
            headers: {
              ...ProfileStore.authHeaders,
              'Content-Type': 'application/json'
            },
            body: jsonEncode({
              'firstName': '${p['firstName'] ?? widget.username}',
              'lastName': '${p['lastName'] ?? 'User'}',
              'phone': '${p['phone'] ?? ''}',
              'age': p['age'] ?? 18,
              'avatar': base64Encode(cropped),
            }),
          )
          .timeout(const Duration(seconds: 25));
      if (res.statusCode == 200) {
        await ProfileStore.instance.refresh();
        if (mounted) setState(() {});
      }
    } catch (_) {}
  }

  Future<void> _pickAvatarFile() async {
    SocialService.instance.holdOpen.value = true;
    try {
      final f = await FilePicker.pickFile(type: FileType.image);
      if (f != null) await _applyAvatarBytes(await _readPickedBytes(f));
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      SocialService.instance.holdOpen.value = false;
    }
  }

  Future<MediaItem?> _findLibraryChallenge(
    String query, {
    required bool wantTv,
    required List<String> exactMatches,
  }) async {
    try {
      final page = await Api.instance.library(
        type: wantTv ? MediaType.tv : MediaType.movie,
        q: query,
        limit: 50,
      );
      MediaItem? partial;
      for (final item in page.items) {
        final t = item.title.trim().toLowerCase();
        final n = item.name.trim().toLowerCase();
        final p = item.path.replaceAll('\\', '/').toLowerCase();
        if (exactMatches.contains(t) || exactMatches.contains(n)) {
          return item;
        }
        if (partial == null &&
            exactMatches.any((m) => p.contains(m) || t.contains(m))) {
          partial = item;
        }
      }
      return partial;
    } catch (_) {
      return null;
    }
  }

  Future<void> _ensurePackChallengeItems(ProfilePackDef pk) async {
    final rule = pk.unlockRule;
    if (rule == null || !_packLookupDone.add(pk.id)) return;
    final resolved = <({String key, String label, MediaItem? item})>[];
    for (final tg in rule.targets) {
      final found = await _findLibraryChallenge(
        tg.searchQuery.isNotEmpty ? tg.searchQuery : tg.label,
        wantTv: tg.isTv,
        exactMatches: tg.matches,
      );
      resolved.add((key: tg.key, label: tg.label, item: found));
      if (tg.isTv && found != null) {
        try {
          final seasons = await found.loadSeasons();
          int total = 0;
          for (final s in seasons) {
            total += s.episodes.length;
          }
          if (total > 0) {
            PackUnlockStore.instance
                .setSeriesTotal(widget.username, pk.id, total);
          }
        } catch (_) {}
      }
    }
    if (mounted) {
      setState(() {
        _packChallengeItems[pk.id] = resolved;
      });
    }
  }

  // Picks up packs added or edited on the server since the app started
  Future<void> _refreshPacksForEditor() async {
    await ProfilePackRegistry.refreshFromServer(force: true);
    if (!mounted) return;
    await PackUnlockStore.instance.ensureLoaded(
      widget.username,
      completedTitles: _completed.map(_itemKey),
    );
    if (!mounted) return;
    _packLookupDone.clear();
    for (final pk in ProfilePackRegistry.packs) {
      if (pk.unlockRule != null &&
          PackUnlockStore.instance.isLocked(pk.id, widget.username)) {
        unawaited(_ensurePackChallengeItems(pk));
      }
    }
  }

  void _revertLockedPreviewIfNeeded() {
    if (PackUnlockStore.instance.isLocked(_packId, widget.username)) {
      _packId = _savedUnlockedPackId;
      _editPackId = _savedUnlockedPackId;
      _badge = _savedUnlockedBadge;
      _editBadge = _savedUnlockedBadge;
      ProfileCustomCache.instance
          .updateLocal(widget.username, _packId, _ringId, _badge);
    }
  }

  void _startEditing() {
    unawaited(_refreshPacksForEditor());
    setState(() {
      _editing = true;
      _editPackId = _packId;
      final pDef = ProfilePackRegistry.byId(_packId);
      final pool = pDef?.badges ?? _defaultBadges;
      _editBadge = pool.contains(_badge) ? _badge : pool.first;
      _editBgId = _bgPresets.any((e) => e.id == _bgId) ? _bgId : 'violet';
      _editRingId =
          _ringPresets.any((e) => e.id == _ringId) ? _ringId : 'violet';
      _editUnderlayId = _underlayPresets.any((e) => e.id == _underlayId)
          ? _underlayId
          : 'none';
      _editHideWatching = _hideWatching;
      _editHideCompleted = _hideCompleted;
      _editHideWatchlist = _hideWatchlist;
      _editHiddenTitles = Set<String>.from(_hiddenTitles);
      _bioCtl.text = _bio;
    });
  }

  Future<void> _pushLiveCustomization() async {
    unawaited(_saveCachedProfile());
    ProfileCustomCache.instance
        .updateLocal(widget.username, _packId, _ringId, _badge);
    try {
      final uri = Api.instance.uri('/api/me/customization');
      await http
          .post(
            uri,
            headers: {
              ...ProfileStore.authHeaders,
              'Content-Type': 'application/json'
            },
            body: jsonEncode({
              'packId': _packId,
              'bgId': _bgId,
              'ringId': _ringId,
              'underlayId': _underlayId,
              'bannerB64': _bannerB64,
              'badge': _badge,
              'bio': _bio,
              'privacy': {
                'hideWatching': _hideWatching,
                'hideCompleted': _hideCompleted,
                'hideWatchlist': _hideWatchlist,
                'hiddenTitles': _hiddenTitles.toList(),
              },
            }),
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {}
  }

  void _finishEditing() {
    _bioDebounce?.cancel();
    final wasLocked =
        PackUnlockStore.instance.isLocked(_packId, widget.username);
    // Read this before the revert below replaces _packId
    final previewPackId = _packId;
    setState(() {
      _bio = _bioCtl.text.trim();
      _revertLockedPreviewIfNeeded();
      _editing = false;
    });
    if (wasLocked) {
      final lockedPack = ProfilePackRegistry.byId(previewPackId);
      final targetName = lockedPack?.unlockRule?.targets
              .map((t) => t.label)
              .where((s) => s.isNotEmpty)
              .join(', ') ??
          (lockedPack?.name ?? 'the challenge');
      SocialService.instance
          .toast('Preview closed — complete $targetName to save this pack');
    }
    _pushLiveCustomization();
  }

  Widget _sectionHeader(
    IconData icon,
    String title,
    int count, {
    bool isPrivate = false,
    bool? editHidden,
    VoidCallback? onToggleEdit,
  }) =>
      Padding(
        padding: EdgeInsets.only(top: _compact ? 10 : 16, bottom: _compact ? 5 : 8),
        child: Row(children: [
          Icon(icon, size: 15, color: _accent),
          const SizedBox(width: 6),
          Expanded(
            child: Row(children: [
              Text(
                isPrivate
                    ? title.toUpperCase()
                    : '$title ($count)'.toUpperCase(),
                style: bodyStyle(11,
                        weight: FontWeight.w800, color: Colors.white60)
                    .copyWith(letterSpacing: 1.1),
              ),
              if (isPrivate) ...[
                const SizedBox(width: 6),
                const Icon(Icons.lock_rounded, size: 12, color: Colors.white38),
              ],
            ]),
          ),
          if (onToggleEdit != null && editHidden != null)
            GestureDetector(
              onTap: onToggleEdit,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: editHidden
                        ? _accent.withAlpha(55)
                        : Colors.white.withAlpha(18),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: editHidden
                          ? _accent.withAlpha(160)
                          : Colors.white.withAlpha(45),
                    ),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(
                      editHidden
                          ? Icons.visibility_off_rounded
                          : Icons.visibility_rounded,
                      size: 13,
                      color: editHidden ? _accent : Colors.white70,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      editHidden ? 'Private' : 'Public',
                      style: bodyStyle(10.5,
                          weight: FontWeight.w800,
                          color: editHidden ? _accent : Colors.white70),
                    ),
                  ]),
                ),
              ),
            ),
        ]),
      );

  Widget _privateBox(String label) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white.withAlpha(10),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withAlpha(20)),
        ),
        child: Row(children: [
          const Icon(Icons.lock_outline_rounded,
              size: 14, color: Colors.white38),
          const SizedBox(width: 7),
          Text('$label is private',
              style: bodyStyle(12, color: Colors.white38)),
        ]),
      );
  MediaItem _mediaItemFor(Map<String, dynamic> item) {
    var p = '${item['path'] ?? ''}'
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    var cat = '${item['category'] ?? ''}';
    for (final c in const ['Hollywood', 'Bollywood']) {
      if (p.toLowerCase().startsWith('${c.toLowerCase()}/')) {
        if (cat.isEmpty) cat = c;
        p = p.substring(c.length + 1);
        break;
      }
    }
    final segs = p.split('/');
    final tvIdx = segs.indexOf('TV Shows');
    final isTv = tvIdx >= 0 || '${item['type'] ?? ''}' == 'tv';
    if (tvIdx >= 0 && segs.length > tvIdx + 2) {
      p = segs.sublist(0, tvIdx + 2).join('/');
    } else if (RegExp(r'\.(mp4|mkv|avi|mov|wmv|flv|webm|m4v|ts)$',
            caseSensitive: false)
        .hasMatch(p)) {
      final slash = p.lastIndexOf('/');
      if (slash > 0) p = p.substring(0, slash);
    }
    if (p.isEmpty) p = _itemKey(item);
    return MediaItem.make(
        category: cat, path: p, type: isTv ? MediaType.tv : MediaType.movie);
  }

  List<Map<String, dynamic>> _dedupeByTitle(List<Map<String, dynamic>> list) {
    final seen = <String>{};
    return [
      for (final item in list)
        if (_itemKey(item).isNotEmpty && seen.add(_itemKey(item).toLowerCase()))
          item,
    ];
  }

  Widget _posterScroller(
    List<Map<String, dynamic>> items, {
    bool showProgress = false,
    bool catHidden = false,
    bool asVisitor = false,
  }) {
    final list = _dedupeByTitle(items).take(15).toList();
    final compact = _compact;
    final cardW = compact ? 74.0 : 94.0;
    final cardH = compact ? 104.0 : 132.0;
    return SizedBox(
      height: compact ? 130 : 162,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: list.length,
        separatorBuilder: (_, __) => SizedBox(width: compact ? 7 : 9),
        itemBuilder: (context, i) {
          final item = list[i];
          final title = _itemKey(item).isEmpty ? 'Untitled' : _itemKey(item);
          final sub = '${item['subtitle'] ?? ''}';
          final pct = (item['percent'] as num?)?.toDouble() ?? 0.0;
          final activeSet = _editing ? _editHiddenTitles : _hiddenTitles;
          final hidden = activeSet.contains(title);
          final dimmed = _editing && (hidden || catHidden);
          final media = _mediaItemFor(item);
          return GestureDetector(
            onTap: _editing
                ? () {
                    setState(() {
                      _editHiddenTitles.contains(title)
                          ? _editHiddenTitles.remove(title)
                          : _editHiddenTitles.add(title);
                      _hiddenTitles = Set<String>.from(_editHiddenTitles);
                    });
                    _pushLiveCustomization();
                  }
                : () => showDetailDialog(context, media),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 140),
                opacity: dimmed ? 0.45 : 1.0,
                child: SizedBox(
                  width: cardW,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: cardW,
                        height: cardH,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: _editing && hidden
                                      ? Colors.redAccent.withAlpha(180)
                                      : Colors.white.withAlpha(32),
                                  width: _editing && hidden ? 1.5 : 1.0,
                                ),
                              ),
                              child: PosterArt(item: media, radius: 11),
                            ),
                            if (showProgress && pct > 0)
                              Positioned(
                                left: 4,
                                right: 4,
                                bottom: 4,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (sub.isNotEmpty)
                                      Container(
                                        margin:
                                            const EdgeInsets.only(bottom: 3),
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 5, vertical: 1.5),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withAlpha(190),
                                          borderRadius:
                                              BorderRadius.circular(5),
                                        ),
                                        child: Text(sub,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: bodyStyle(9,
                                                weight: FontWeight.w800)),
                                      ),
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(999),
                                      child: LinearProgressIndicator(
                                          value: pct.clamp(0.0, 1.0),
                                          minHeight: 3.5,
                                          backgroundColor: Colors.black54,
                                          color: _accent),
                                    ),
                                  ],
                                ),
                              ),
                            if (_editing || (!asVisitor && hidden))
                              Positioned(
                                top: 5,
                                right: 5,
                                child: Container(
                                  padding: const EdgeInsets.all(4),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withAlpha(185),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                        color: hidden
                                            ? Colors.redAccent
                                            : Colors.white54),
                                  ),
                                  child: Icon(
                                    hidden
                                        ? Icons.visibility_off_rounded
                                        : Icons.visibility_rounded,
                                    size: 12,
                                    color: hidden
                                        ? Colors.redAccent
                                        : Colors.white,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: bodyStyle(11, weight: FontWeight.w800)),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildEditor() {
    final activePack = ProfilePackRegistry.byId(_editPackId);
    final badgePool = activePack?.badges ?? _defaultBadges;
    final animBadgeSet = activePack?.animatedBadges ?? _animBadges;

    final compact = _compact;
    return Container(
      margin: EdgeInsets.only(top: compact ? 8 : 12),
      padding: EdgeInsets.all(compact ? 9 : 12),
      decoration: BoxDecoration(
          color: Colors.white.withAlpha(16),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
              color: (activePack?.primaryColor ?? _accent).withAlpha(110))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Theme Pack',
            style:
                bodyStyle(12, weight: FontWeight.w800, color: Colors.white70)),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () {
                  setState(() {
                    _editPackId = 'default';
                    _packId = 'default';
                    if (!_defaultBadges.contains(_editBadge)) {
                      _editBadge = _defaultBadges.first;
                      _badge = _editBadge;
                    }
                  });
                  _pushLiveCustomization();
                },
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                      color: _editPackId == 'default'
                          ? _accent.withAlpha(70)
                          : Colors.white.withAlpha(16),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: _editPackId == 'default'
                              ? Colors.white
                              : Colors.white24,
                          width: _editPackId == 'default' ? 1.8 : 1.0)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.auto_awesome_mosaic_rounded,
                        size: 13, color: Colors.white),
                    const SizedBox(width: 6),
                    Text('Default',
                        style: bodyStyle(11.5, weight: FontWeight.w800))
                  ]),
                ),
              ),
            ),
            for (final pk in [
              ...ProfilePackRegistry.packs.where((p) =>
                  !PackUnlockStore.instance.isLocked(p.id, widget.username)),
              ...ProfilePackRegistry.packs.where((p) =>
                  PackUnlockStore.instance.isLocked(p.id, widget.username)),
            ])
              Builder(builder: (_) {
                final locked =
                    PackUnlockStore.instance.isLocked(pk.id, widget.username);
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _editPackId = pk.id;
                        _packId = pk.id;
                        if (!pk.badges.contains(_editBadge)) {
                          _editBadge = pk.badges.first;
                          _badge = _editBadge;
                        }
                      });
                      if (locked) {
                        unawaited(_ensurePackChallengeItems(pk));
                      } else {
                        _pushLiveCustomization();
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: _editPackId == pk.id
                            ? pk.primaryColor.withAlpha(85)
                            : Colors.white.withAlpha(16),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: _editPackId == pk.id
                              ? Colors.white
                              : pk.primaryColor.withAlpha(140),
                          width: _editPackId == pk.id ? 1.8 : 1.0,
                        ),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        pk.emblemBuilder(context, 14),
                        const SizedBox(width: 6),
                        Text(pk.name,
                            style: bodyStyle(11.5, weight: FontWeight.w800)),
                        if (locked) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: Colors.black.withAlpha(160),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(
                                  color:
                                      const Color(0xFFFF5252).withAlpha(180)),
                            ),
                            child:
                                Row(mainAxisSize: MainAxisSize.min, children: [
                              const Icon(Icons.lock_rounded,
                                  size: 10, color: Color(0xFFFF5252)),
                              const SizedBox(width: 3),
                              Text('LOCKED',
                                  style: bodyStyle(8.5,
                                      weight: FontWeight.w900,
                                      color: const Color(0xFFFF5252))),
                            ]),
                          ),
                        ],
                      ]),
                    ),
                  ),
                );
              }),
          ]),
        ),
        if (activePack != null &&
            activePack.unlockRule != null &&
            PackUnlockStore.instance.isLocked(_editPackId, widget.username))
          Builder(builder: (_) {
            final rule = activePack.unlockRule!;
            final entries = _packChallengeItems[activePack.id] ??
                [
                  for (final tg in rule.targets)
                    (key: tg.key, label: tg.label, item: null),
                ];
            if (rule.targets.length > 1) {
              final doneSet = PackUnlockStore.instance
                  .completedTargets(widget.username, activePack.id);
              final totalTargets = rule.targets.length;
              final doneCount = doneSet.length.clamp(0, totalTargets);
              return Container(
                margin: const EdgeInsets.only(top: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: rule.cardBg.first.withAlpha(205),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: rule.edgeColor.withAlpha(175)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Icon(Icons.lock_rounded,
                          size: 13, color: rule.labelColor),
                      const SizedBox(width: 4),
                      Text(
                        'CHALLENGE LOCKED (PREVIEW ONLY)',
                        style: bodyStyle(9.5,
                                weight: FontWeight.w900, color: rule.labelColor)
                            .copyWith(letterSpacing: 0.7),
                      ),
                    ]),
                    const SizedBox(height: 4),
                    Text(
                      rule.description,
                      style: bodyStyle(11,
                          color: Colors.white.withAlpha(225), height: 1.3),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Text(
                          '$doneCount/$totalTargets completed',
                          style: bodyStyle(10,
                              weight: FontWeight.w800, color: rule.labelColor),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: doneCount / totalTargets,
                        minHeight: 5,
                        backgroundColor: Colors.black54,
                        color: rule.edgeColor,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 122,
                      child: ScrollConfiguration(
                        behavior: ScrollConfiguration.of(context).copyWith(
                          dragDevices: {
                            ui.PointerDeviceKind.touch,
                            ui.PointerDeviceKind.mouse,
                            ui.PointerDeviceKind.trackpad,
                          },
                        ),
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          physics: const BouncingScrollPhysics(
                            parent: AlwaysScrollableScrollPhysics(),
                          ),
                          itemCount: entries.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 9),
                          itemBuilder: (context, idx) {
                            final entry = entries[idx];
                            final completed = doneSet.contains(entry.key);
                            final m = entry.item;
                            return GestureDetector(
                              onTap: m != null
                                  ? () => showDetailDialog(context, m)
                                  : null,
                              child: MouseRegion(
                                cursor: m != null
                                    ? SystemMouseCursors.click
                                    : SystemMouseCursors.basic,
                                child: SizedBox(
                                  width: 68,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      SizedBox(
                                        width: 68,
                                        height: 98,
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            Container(
                                              decoration: BoxDecoration(
                                                color: Colors.black38,
                                                borderRadius:
                                                    BorderRadius.circular(9),
                                                border: Border.all(
                                                  color: completed
                                                      ? const Color(0xFF00E676)
                                                      : rule.edgeColor
                                                          .withAlpha(145),
                                                  width: completed ? 1.6 : 1.0,
                                                ),
                                              ),
                                              child: m != null
                                                  ? PosterArt(
                                                      item: m, radius: 8)
                                                  : const Center(
                                                      child: Icon(
                                                          Icons.movie_rounded,
                                                          size: 20,
                                                          color:
                                                              Colors.white38),
                                                    ),
                                            ),
                                            if (completed)
                                              Positioned(
                                                right: 4,
                                                top: 4,
                                                child: Container(
                                                  padding:
                                                      const EdgeInsets.all(2.5),
                                                  decoration:
                                                      const BoxDecoration(
                                                    color: Color(0xFF00E676),
                                                    shape: BoxShape.circle,
                                                  ),
                                                  child: const Icon(
                                                      Icons.check_rounded,
                                                      size: 11,
                                                      color: Colors.black),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        entry.label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: bodyStyle(9.5,
                                            weight: FontWeight.w800,
                                            color: completed
                                                ? const Color(0xFF00E676)
                                                : Colors.white.withAlpha(220)),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }
            final posterItem = entries.isNotEmpty ? entries.first.item : null;
            final isSeries = rule.type == 'series';
            final doneEps = PackUnlockStore.instance
                .seriesCompletedCount(widget.username, activePack.id);
            final totEps = PackUnlockStore.instance
                .seriesTotalCount(widget.username, activePack.id);
            final desc = isSeries && (totEps > 0 || doneEps > 0)
                ? '${rule.description}${totEps > 0 ? ' ($doneEps/$totEps completed)' : ' ($doneEps episodes completed)'}'
                : rule.description;
            return Container(
              margin: const EdgeInsets.only(top: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: rule.cardBg.first.withAlpha(195),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: rule.edgeColor.withAlpha(170)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (posterItem != null)
                    Container(
                      width: 52,
                      height: 74,
                      margin: const EdgeInsets.only(right: 10),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border:
                            Border.all(color: rule.labelColor.withAlpha(140)),
                      ),
                      child: PosterArt(item: posterItem, radius: 7),
                    ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(children: [
                          Icon(Icons.lock_rounded,
                              size: 13, color: rule.labelColor),
                          const SizedBox(width: 4),
                          Text(
                            'CHALLENGE LOCKED (PREVIEW ONLY)',
                            style: bodyStyle(9.5,
                                    weight: FontWeight.w900,
                                    color: rule.labelColor)
                                .copyWith(letterSpacing: 0.7),
                          ),
                        ]),
                        const SizedBox(height: 4),
                        Text(
                          desc,
                          style: bodyStyle(11,
                              color: Colors.white.withAlpha(225), height: 1.3),
                        ),
                        if (posterItem != null) ...[
                          const SizedBox(height: 8),
                          GestureDetector(
                            onTap: () => showDetailDialog(context, posterItem),
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 11, vertical: 6),
                                decoration: BoxDecoration(
                                  color: rule.buttonColor,
                                  borderRadius: BorderRadius.circular(8),
                                  boxShadow: [
                                    BoxShadow(
                                        color: rule.buttonColor.withAlpha(110),
                                        blurRadius: 8),
                                  ],
                                ),
                                child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.play_arrow_rounded,
                                          size: 15,
                                          color: rule.buttonTextColor),
                                      const SizedBox(width: 4),
                                      Text('Complete Now',
                                          style: bodyStyle(11,
                                              weight: FontWeight.w900,
                                              color: rule.buttonTextColor)),
                                    ]),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            );
          }),
        const SizedBox(height: 12),
        if (activePack == null) ...[
          Text('Card Background',
              style: bodyStyle(12,
                  weight: FontWeight.w800, color: Colors.white70)),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final bg in _bgPresets)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _editBgId = bg.id;
                        _bgId = bg.id;
                      });
                      _pushLiveCustomization();
                    },
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: bg.id == 'anim_nebula'
                                ? const [
                                    Color(0xFF5E17EB),
                                    Color(0xFFC2185B),
                                    Color(0xFF2A0E4D)
                                  ]
                                : bg.id == 'anim_aurora'
                                    ? const [
                                        Color(0xFF00838F),
                                        Color(0xFF4A148C),
                                        Color(0xFF004D40)
                                      ]
                                    : [
                                        bg.top.withAlpha(210),
                                        bg.mid.withAlpha(190)
                                      ],
                          ),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: _editBgId == bg.id
                                ? Colors.white
                                : (bg.id.startsWith('anim_')
                                    ? const Color(0xFFFFCA28)
                                    : bg.accent.withAlpha(110)),
                            width: _editBgId == bg.id
                                ? 2.0
                                : (bg.id.startsWith('anim_') ? 1.4 : 1.0),
                          ),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (bg.id.startsWith('anim_'))
                            const Icon(Icons.auto_awesome_rounded,
                                size: 11, color: Color(0xFFFFCA28))
                          else
                            Container(
                                width: 9,
                                height: 9,
                                decoration: BoxDecoration(
                                    shape: BoxShape.circle, color: bg.accent)),
                          const SizedBox(width: 6),
                          Text(bg.name,
                              style: bodyStyle(11, weight: FontWeight.w800)),
                        ]),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 12),
          Text('PFP Border Color',
              style: bodyStyle(12,
                  weight: FontWeight.w800, color: Colors.white70)),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final r in _ringPresets)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _editRingId = r.id;
                        _ringId = r.id;
                      });
                      _pushLiveCustomization();
                    },
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: Tooltip(
                        message: r.name,
                        child: Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: r.id == 'anim_prism'
                                ? const SweepGradient(colors: [
                                    Color(0xFFE040FB),
                                    Color(0xFF00E5FF),
                                    Color(0xFFFFCA28),
                                    Color(0xFFE040FB)
                                  ])
                                : r.id == 'anim_pulse'
                                    ? const LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: [
                                            Color(0xFFFF1744),
                                            Color(0xFFFFCA28),
                                            Color(0xFFE040FB)
                                          ])
                                    : null,
                            color: r.id.startsWith('anim_') ? null : r.color,
                            border: Border.all(
                              color: _editRingId == r.id
                                  ? Colors.white
                                  : (r.id.startsWith('anim_')
                                      ? const Color(0xFFFFCA28)
                                      : Colors.white24),
                              width: _editRingId == r.id
                                  ? 2.6
                                  : (r.id.startsWith('anim_') ? 1.6 : 1.0),
                            ),
                            boxShadow: r.id.startsWith('anim_')
                                ? [
                                    BoxShadow(
                                        color: r.color.withAlpha(120),
                                        blurRadius: 8)
                                  ]
                                : null,
                          ),
                          child: r.id.startsWith('anim_')
                              ? const Icon(Icons.auto_awesome_rounded,
                                  size: 12, color: Colors.white)
                              : null,
                        ),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 12),
          Text('Panel Background',
              style: bodyStyle(12,
                  weight: FontWeight.w800, color: Colors.white70)),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final u in _underlayPresets)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _editUnderlayId = u.id;
                        _underlayId = u.id;
                      });
                      _pushLiveCustomization();
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        gradient: u.id == 'none'
                            ? null
                            : LinearGradient(colors: [
                                u.c1.withAlpha(220),
                                u.c2.withAlpha(220)
                              ]),
                        color:
                            u.id == 'none' ? Colors.white.withAlpha(14) : null,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                            color: _editUnderlayId == u.id
                                ? Colors.white
                                : (u.id.startsWith('anim_')
                                    ? const Color(0xFFFFCA28)
                                    : Colors.white.withAlpha(36)),
                            width: _editUnderlayId == u.id ? 2.0 : 1.0),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        if (u.id.startsWith('anim_'))
                          const Icon(Icons.auto_awesome_rounded,
                              size: 11, color: Color(0xFFFFCA28))
                        else if (u.id == 'none')
                          const Icon(Icons.block_rounded,
                              size: 11, color: Colors.white54),
                        if (u.id.startsWith('anim_') || u.id == 'none')
                          const SizedBox(width: 5),
                        Text(u.name,
                            style: bodyStyle(11, weight: FontWeight.w800)),
                      ]),
                    ),
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 12),
        ],
        Text('Title Badge',
            style:
                bodyStyle(12, weight: FontWeight.w800, color: Colors.white70)),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final b in badgePool)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: GestureDetector(
                  onTap: () {
                    setState(() {
                      _editBadge = b;
                      _badge = b;
                    });
                    _pushLiveCustomization();
                  },
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        gradient: animBadgeSet.contains(b)
                            ? LinearGradient(
                                colors: b == 'King of Cinema'
                                    ? const [
                                        Color(0xFF1E3A8A),
                                        Color(0xFF0891B2)
                                      ]
                                    : const [
                                        Color(0xFF831843),
                                        Color(0xFFBE185D)
                                      ])
                            : null,
                        color: animBadgeSet.contains(b)
                            ? null
                            : (_editBadge == b
                                ? _accent.withAlpha(210)
                                : Colors.white.withAlpha(18)),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: _editBadge == b
                              ? Colors.white
                              : (animBadgeSet.contains(b)
                                  ? const Color(0xFFFFCA28)
                                  : Colors.white.withAlpha(28)),
                          width: _editBadge == b ? 1.6 : 1.0,
                        ),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        if (animBadgeSet.contains(b)) ...[
                          Icon(
                              b == 'King of Cinema'
                                  ? Icons.workspace_premium_rounded
                                  : Icons.auto_awesome_rounded,
                              size: 12,
                              color: const Color(0xFFFFCA28)),
                          const SizedBox(width: 4)
                        ],
                        Text(b,
                            style: bodyStyle(11.5, weight: FontWeight.w800)),
                      ]),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(
          child: CircularProgressIndicator(strokeWidth: 2.5, color: _accent));
    }
    final ownBytes = widget.isOwnProfile ? ProfileStore.instance.avatar : null;
    final avatarUrl = Api.instance
        .uri('/api/social/avatar/${Uri.encodeComponent(widget.username)}')
        .toString();
    final asVisitor = !widget.isOwnProfile || _friendPreview;
    final wPriv = asVisitor && (_watchingPrivate || _hideWatching);
    final cPriv = asVisitor && (_completedPrivate || _hideCompleted);
    final lPriv = asVisitor && (_watchlistPrivate || _hideWatchlist);
    final visWatching = asVisitor
        ? _currentlyWatching
            .where((x) => !_hiddenTitles.contains(_itemKey(x)))
            .toList()
        : _currentlyWatching;
    final visCompleted = asVisitor
        ? _completed.where((x) => !_hiddenTitles.contains(_itemKey(x))).toList()
        : _completed;
    final visWatchlist = asVisitor
        ? _watchlist.where((x) => !_hiddenTitles.contains(_itemKey(x))).toList()
        : _watchlist;

    final activeBgId = _editing ? _editBgId : _bgId;
    final activeRingId = _editing ? _editRingId : _ringId;
    final bg = _bgPresets.firstWhere((e) => e.id == activeBgId,
        orElse: () => _bgPresets.first);
    final ringColor = _ringPresets
        .firstWhere((e) => e.id == activeRingId,
            orElse: () => _ringPresets.first)
        .color;

    final panelContent = ListenableBuilder(
      listenable: Listenable.merge(
          [PackUnlockStore.instance, ProfilePackRegistry.notifier]),
      builder: (context, _) => AnimatedBuilder(
        animation: _animCtrl,
        builder: (context, listChild) {
          final activePack =
              ProfilePackRegistry.byId(_editing ? _editPackId : _packId);
          final activeUId = _editing ? _editUnderlayId : _underlayId;
          final u = _underlayPresets.firstWhere((e) => e.id == activeUId,
              orElse: () => _underlayPresets.first);
          final t = _animCtrl.value;
          final wave = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
          final c1 = u.id == 'anim_plasma'
              ? Color.lerp(
                  const Color(0xFF6A11CB), const Color(0xFFC2185B), wave)!
              : u.c1;
          final c2 = u.id == 'anim_plasma'
              ? Color.lerp(
                  const Color(0xFF00838F), const Color(0xFF311B92), wave)!
              : u.c2;

          return Stack(
            fit: StackFit.expand,
            children: [
              if (activePack?.panelUnderlayBuilder != null)
                Positioned.fill(
                    child: IgnorePointer(
                        child: activePack!.panelUnderlayBuilder!(context, t)))
              else if (u.id != 'none')
                Positioned.fill(
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: u.id == 'anim_stars'
                          ? _StarfieldUnderlayPainter(progress: t)
                          : null,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              c1.withAlpha(115),
                              c2.withAlpha(175)
                            ],
                            stops: const [0.0, 0.35, 1.0],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              listChild!,
            ],
          );
        },
        child: ListView(
          padding: _compact
              ? const EdgeInsets.fromLTRB(10, 4, 10, 12)
              : const EdgeInsets.fromLTRB(14, 6, 14, 18),
          children: [
            AnimatedBuilder(
              animation: _animCtrl,
              builder: (context, _) {
                final t = _animCtrl.value;
                final wave = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
                final isAnimBg = activeBgId.startsWith('anim_');
                final topCol = activeBgId == 'anim_nebula'
                    ? Color.lerp(
                        const Color(0xFF5E17EB), const Color(0xFFC2185B), wave)!
                    : activeBgId == 'anim_aurora'
                        ? Color.lerp(const Color(0xFF00838F),
                            const Color(0xFF4A148C), wave)!
                        : bg.top;
                final midCol = activeBgId == 'anim_aurora'
                    ? Color.lerp(
                        const Color(0xFF1A1B4B), const Color(0xFF004D40), wave)!
                    : bg.mid;
                final pack =
                    ProfilePackRegistry.byId(_editing ? _editPackId : _packId);
                final isAnimRing = activeRingId.startsWith('anim_');
                final isAnimBadge = pack != null
                    ? pack.animatedBadges.contains(_badge)
                    : _animBadges.contains(_badge);
                final isBoyBadge =
                    _badge == 'King of Cinema' || _badge == 'Nemesis Subject';
                final avR = _landscapePhone ? 20.0 : (_compact ? 23.0 : 32.0);
                final rawAvatar = CircleAvatar(
                    radius: avR,
                    backgroundColor: const Color(0xFF2A2140),
                    backgroundImage: ownBytes != null
                        ? MemoryImage(ownBytes)
                        : NetworkImage(avatarUrl, headers: Api.instance.headers)
                            as ImageProvider);
                final avatarImg = (_editing && widget.isOwnProfile)
                    ? GestureDetector(
                        key: _pfpKey,
                        onTap: _pickAvatarFile,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: Stack(alignment: Alignment.center, children: [
                            rawAvatar,
                            Container(
                              width: avR * 2,
                              height: avR * 2,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _dropAvatar
                                    ? _accent.withAlpha(90)
                                    : Colors.black.withAlpha(55),
                              ),
                              child: _dropAvatar
                                  ? CustomPaint(
                                      painter: const _DashedBorderPainter(
                                          color: _accent, isCircle: true),
                                      child: Center(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(Icons.image_rounded,
                                                size: 18, color: Colors.white),
                                            const SizedBox(height: 2),
                                            Text('Drop to\nset PFP',
                                                textAlign: TextAlign.center,
                                                style: bodyStyle(8.5,
                                                    weight: FontWeight.w800,
                                                    height: 1.05)),
                                          ],
                                        ),
                                      ),
                                    )
                                  : const Icon(Icons.add_a_photo_rounded,
                                      size: 18, color: Colors.white),
                            ),
                          ]),
                        ),
                      )
                    : rawAvatar;

                final avatarNode = pack != null
                    ? pack.avatarFrameBuilder(context, avatarImg, avR, t)
                    : Transform.rotate(
                        angle: activeRingId == 'anim_prism'
                            ? t * 2 * math.pi
                            : 0.0,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: activeRingId == 'anim_prism'
                                ? const SweepGradient(colors: [
                                    Color(0xFFE040FB),
                                    Color(0xFF00E5FF),
                                    Color(0xFFFFCA28),
                                    Color(0xFFE040FB)
                                  ])
                                : activeRingId == 'anim_pulse'
                                    ? LinearGradient(colors: [
                                        Color.lerp(
                                            const Color(0xFFFF1744),
                                            const Color(0xFFFFCA28),
                                            wave)!,
                                        const Color(0xFFE040FB)
                                      ])
                                    : null,
                            color: isAnimRing
                                ? null
                                : const Color(0xFF120D1F),
                            border: isAnimRing
                                ? null
                                : Border.all(
                                    color: ringColor, width: 2.5),
                            boxShadow: isAnimRing
                                ? [
                                    BoxShadow(
                                        color: ringColor.withAlpha(
                                            (90 + 90 * wave).toInt()),
                                        blurRadius: 12 + 8 * wave)
                                  ]
                                : null,
                          ),
                          child: Transform.rotate(
                              angle: activeRingId == 'anim_prism'
                                  ? -t * 2 * math.pi
                                  : 0.0,
                              child: avatarImg),
                        ),
                      );

                final actionBtns = <Widget>[
                  if (widget.isOwnProfile && _editing) ...[
                              Tooltip(
                                message: 'Upload Banner (max 1200x480)',
                                child: GestureDetector(
                                  onTap: _pickBannerFile,
                                  child: Container(
                                      padding: const EdgeInsets.all(8),
                                      decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: Colors.white.withAlpha(24),
                                          border: Border.all(
                                              color:
                                                  Colors.white.withAlpha(65))),
                                      child: const Icon(Icons.wallpaper_rounded,
                                          size: 15, color: Colors.white)),
                                ),
                              ),
                              if (_bannerB64.isNotEmpty) ...[
                                const SizedBox(width: 6),
                                Tooltip(
                                  message: 'Remove Banner',
                                  child: GestureDetector(
                                    onTap: () {
                                      setState(() => _bannerB64 = '');
                                      _pushLiveCustomization();
                                    },
                                    child: Container(
                                        padding: const EdgeInsets.all(8),
                                        decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color:
                                                Colors.redAccent.withAlpha(55),
                                            border: Border.all(
                                                color: Colors.redAccent
                                                    .withAlpha(150))),
                                        child: const Icon(
                                            Icons.delete_outline_rounded,
                                            size: 15,
                                            color: Colors.white)),
                                  ),
                                ),
                              ],
                              const SizedBox(width: 6),
                            ],
                            if (widget.isOwnProfile)
                              Tooltip(
                                message: _editing ? 'Close' : 'Edit Profile',
                                child: GestureDetector(
                                  onTap:
                                      _editing ? _finishEditing : _startEditing,
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    child: Container(
                                        padding: const EdgeInsets.all(8),
                                        decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: _editing
                                                ? Colors.white.withAlpha(32)
                                                : Colors.white.withAlpha(24),
                                            border: Border.all(
                                                color: _editing
                                                    ? Colors.white
                                                    : Colors.white
                                                        .withAlpha(65))),
                                        child: Icon(
                                            _editing
                                                ? Icons.close_rounded
                                                : Icons.edit_rounded,
                                            size: 15,
                                            color: Colors.white)),
                                  ),
                                ),
                              ),
                ];

                final badgeWidget = Container(
                          padding: EdgeInsets.symmetric(
                              horizontal: _compact ? 7 : 8,
                              vertical: _compact ? 2 : 2.5),
                          decoration: BoxDecoration(
                            gradient: isAnimBadge
                                ? LinearGradient(
                                    begin: Alignment(-1.0 + 2.0 * wave, -0.5),
                                    end: Alignment(1.0 + 2.0 * wave, 0.5),
                                    colors: pack != null
                                        ? [
                                            pack.primaryColor,
                                            const Color(0xFFFFFFFF),
                                            pack.primaryColor
                                          ]
                                        : (isBoyBadge
                                            ? const [
                                                Color(0xFF1D4ED8),
                                                Color(0xFF00E5FF),
                                                Color(0xFF1D4ED8)
                                              ]
                                            : const [
                                                Color(0xFFBE185D),
                                                Color(0xFFFFCA28),
                                                Color(0xFFBE185D)
                                              ]),
                                  )
                                : null,
                            color: isAnimBadge
                                ? null
                                : (pack?.primaryColor ?? _accent).withAlpha(48),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                                color: isAnimBadge
                                    ? Colors.white.withAlpha(180)
                                    : (pack?.primaryColor ?? _accent)
                                        .withAlpha(150)),
                          ),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            if (pack != null) ...[
                              pack.emblemBuilder(context, 11),
                              const SizedBox(width: 4)
                            ] else if (isAnimBadge) ...[
                              Icon(
                                  isBoyBadge
                                      ? Icons.workspace_premium_rounded
                                      : Icons.auto_awesome_rounded,
                                  size: 11,
                                  color: Colors.white),
                              const SizedBox(width: 4)
                            ],
                            Text(_badge, style: bodyStyle(_compact ? 9.5 : 10.5,
                                    weight: FontWeight.w800,
                                    color: isAnimBadge
                                        ? Colors.black
                                        : (pack?.accentColor ??
                                            AppColors.primaryLight))),
                          ]),
                        );

                final headerBody = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_compact)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            avatarNode,
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text('@${widget.username}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: displayStyle(
                                          _landscapePhone ? 14 : 15)),
                                  const SizedBox(height: 4),
                                  badgeWidget,
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            ...actionBtns,
                          ],
                        )
                      else ...[
                        Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              avatarNode,
                              const Spacer(),
                              ...actionBtns,
                            ]),
                        const SizedBox(height: 12),
                        Row(children: [
                          Flexible(
                              child: Text('@${widget.username}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: displayStyle(17.5))),
                          const SizedBox(width: 8),
                          badgeWidget,
                        ]),
                      ],
                      if ((_editing && widget.isOwnProfile) ||
                          _bio.isNotEmpty) ...[
                        SizedBox(height: _compact ? 7 : 12),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: BackdropFilter(
                            filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                            child: Container(
                              width: double.infinity,
                              padding: _compact
                                  ? const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6)
                                  : const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 9),
                              decoration: BoxDecoration(
                                color: (_editing && widget.isOwnProfile)
                                    ? Colors.black.withAlpha(75)
                                    : Colors.white.withAlpha(18),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: (_editing && widget.isOwnProfile)
                                      ? Colors.white.withAlpha(75)
                                      : Colors.white.withAlpha(38),
                                ),
                              ),
                              child: (_editing && widget.isOwnProfile)
                                  ? TextField(
                                      controller: _bioCtl,
                                      minLines: 1,
                                      maxLines: 3,
                                      maxLength: 120,
                                      strutStyle: const StrutStyle(
                                          fontSize: 12.5,
                                          height: 1.4,
                                          forceStrutHeight: true),
                                      style: bodyStyle(12.5,
                                          color: Colors.white.withAlpha(240),
                                          height: 1.4),
                                      onChanged: (v) {
                                        _bio = v.trim();
                                        _bioDebounce?.cancel();
                                        _bioDebounce = Timer(
                                            const Duration(milliseconds: 500),
                                            _pushLiveCustomization);
                                      },
                                      decoration: InputDecoration(
                                        isDense: true,
                                        isCollapsed: true,
                                        filled: false,
                                        counterText: '',
                                        hintText: 'Write a short bio...',
                                        hintStyle: bodyStyle(12.5,
                                            color: Colors.white54, height: 1.4),
                                        border: InputBorder.none,
                                        enabledBorder: InputBorder.none,
                                        focusedBorder: InputBorder.none,
                                        contentPadding: EdgeInsets.zero,
                                      ),
                                    )
                                  : Text(
                                      _bio,
                                      strutStyle: const StrutStyle(
                                          fontSize: 12.5,
                                          height: 1.4,
                                          forceStrutHeight: true),
                                      style: bodyStyle(12.5,
                                          color: Colors.white.withAlpha(230),
                                          height: 1.4),
                                    ),
                            ),
                          ),
                        ),
                      ],
                    ]);

                Uint8List? bannerBytes;
                if (_bannerB64.isNotEmpty) {
                  try {
                    bannerBytes = base64Decode(_bannerB64);
                  } catch (_) {}
                }

                final Widget innerCard = pack != null
                    ? pack.headerCardBuilder(context, headerBody, t,
                        hasBanner: bannerBytes != null)
                    : CustomPaint(
                        painter: _FadedCardBorderPainter(
                            color: _dropBanner
                                ? Colors.white
                                : (isAnimBg ? topCol : bg.accent)),
                        child: Container(
                          padding: _compact
                              ? const EdgeInsets.fromLTRB(10, 9, 10, 10)
                              : const EdgeInsets.fromLTRB(14, 14, 14, 22),
                          decoration: BoxDecoration(
                            gradient: bannerBytes != null
                                ? null
                                : LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      topCol.withAlpha(isAnimBg ? 185 : 165),
                                      midCol.withAlpha(90),
                                      Colors.transparent
                                    ],
                                    stops: const [0.0, 0.62, 1.0],
                                  ),
                          ),
                          child: headerBody,
                        ),
                      );

                final cardWidget = ClipRRect(
                  borderRadius: BorderRadius.circular(22),
                  child: Stack(
                    children: [
                      if (bannerBytes != null) ...[
                        Positioned.fill(
                          child: Image.memory(bannerBytes,
                              fit: BoxFit.cover, gaplessPlayback: true),
                        ),
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withAlpha(42),
                                  const Color(0xFF120D1F).withAlpha(125),
                                  const Color(0xFF120D1F).withAlpha(200),
                                ],
                                stops: const [0.0, 0.65, 1.0],
                              ),
                            ),
                          ),
                        ),
                      ],
                      innerCard,
                      if (_dropBanner && _editing && widget.isOwnProfile)
                        Positioned.fill(
                          child: IgnorePointer(
                            child: CustomPaint(
                              painter: const _DashedBorderPainter(
                                  color: _accent, radius: 22),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: _accent.withAlpha(48),
                                  borderRadius: BorderRadius.circular(22),
                                ),
                                child: Center(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.image_rounded,
                                          size: 28, color: Colors.white),
                                      const SizedBox(height: 6),
                                      Text('Drop to set banner',
                                          style: bodyStyle(12.5,
                                              weight: FontWeight.w800)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                );
                return KeyedSubtree(key: _headerKey, child: cardWidget);
              },
            ),
            if (_editing) _buildEditor(),
            Padding(
              padding: _compact
                  ? EdgeInsets.zero
                  : const EdgeInsets.symmetric(horizontal: 4),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _sectionHeader(Icons.play_circle_fill_rounded,
                        'Currently Watching', visWatching.length,
                        isPrivate: wPriv,
                        editHidden: _editHideWatching,
                        onToggleEdit: _editing
                            ? () {
                                setState(() {
                                  _editHideWatching = !_editHideWatching;
                                  _hideWatching = _editHideWatching;
                                });
                                _pushLiveCustomization();
                              }
                            : null),
                    if (wPriv)
                      _privateBox('Currently Watching')
                    else if (visWatching.isEmpty)
                      Text('Nothing added yet.',
                          style: bodyStyle(12, color: Colors.white38))
                    else
                      _posterScroller(visWatching,
                          showProgress: true,
                          catHidden: _editHideWatching,
                          asVisitor: asVisitor),
                    _sectionHeader(Icons.check_circle_rounded, 'Completed',
                        visCompleted.length,
                        isPrivate: cPriv,
                        editHidden: _editHideCompleted,
                        onToggleEdit: _editing
                            ? () {
                                setState(() {
                                  _editHideCompleted = !_editHideCompleted;
                                  _hideCompleted = _editHideCompleted;
                                });
                                _pushLiveCustomization();
                              }
                            : null),
                    if (cPriv)
                      _privateBox('Completed')
                    else if (visCompleted.isEmpty)
                      Text('Nothing added yet.',
                          style: bodyStyle(12, color: Colors.white38))
                    else
                      _posterScroller(visCompleted,
                          catHidden: _editHideCompleted, asVisitor: asVisitor),
                    _sectionHeader(Icons.bookmark_rounded, 'Watchlist',
                        visWatchlist.length,
                        isPrivate: lPriv,
                        editHidden: _editHideWatchlist,
                        onToggleEdit: _editing
                            ? () {
                                setState(() {
                                  _editHideWatchlist = !_editHideWatchlist;
                                  _hideWatchlist = _editHideWatchlist;
                                });
                                _pushLiveCustomization();
                              }
                            : null),
                    if (lPriv)
                      _privateBox('Watchlist')
                    else if (visWatchlist.isEmpty)
                      Text('Nothing added yet.',
                          style: bodyStyle(12, color: Colors.white38))
                    else
                      _posterScroller(visWatchlist,
                          catHidden: _editHideWatchlist, asVisitor: asVisitor),
                  ]),
            ),
          ],
        ),
      ),
    );

    final svc = SocialService.instance;
    if (_editing && widget.isOwnProfile) {
      svc.onProfileDragUpdate = (pos) {
        if (!mounted) return;
        final onAv = _isOverKey(_pfpKey, pos);
        final onHdr = _isOverKey(_headerKey, pos);
        final nextBan = !onAv && onHdr;
        if (onAv != _dropAvatar || nextBan != _dropBanner) {
          setState(() {
            _dropAvatar = onAv;
            _dropBanner = nextBan;
          });
        }
      };
      svc.onProfileDragExit = () {
        if (mounted && (_dropAvatar || _dropBanner)) {
          setState(() {
            _dropAvatar = false;
            _dropBanner = false;
          });
        }
      };
      svc.onProfileFileDrop = (paths, globalPos) async {
        final onAv = _dropAvatar || _isOverKey(_pfpKey, globalPos);
        final onHdr = _dropBanner || _isOverKey(_headerKey, globalPos);
        if (mounted) {
          setState(() {
            _dropAvatar = false;
            _dropBanner = false;
          });
        }
        if (paths.isEmpty) return;
        final path = paths.first;
        if (!_isImgName(path)) return;
        final bytes = await io.File(path).readAsBytes();
        if (onAv) {
          await _applyAvatarBytes(bytes);
        } else if (onHdr) {
          await _applyBannerBytes(bytes);
        }
      };
    } else {
      _clearDropHooks();
    }
    return panelContent;
  }
}

class _FadedCardBorderPainter extends CustomPainter {
  const _FadedCardBorderPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect =
        RRect.fromRectAndRadius(rect.deflate(0.6), const Radius.circular(22));
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withAlpha(130),
          color.withAlpha(45),
          Colors.transparent,
        ],
        stops: const [0.0, 0.65, 1.0],
      ).createShader(rect);
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(covariant _FadedCardBorderPainter old) =>
      old.color != color;
}

class ProfileMenu extends StatefulWidget {
  const ProfileMenu({super.key, this.compact = false});
  final bool compact;

  @override
  State<ProfileMenu> createState() => _ProfileMenuState();
}

class _ProfileMenuState extends State<ProfileMenu>
    with TickerProviderStateMixin {
  final OverlayPortalController _portal = OverlayPortalController();
  final LayerLink _link = LayerLink();
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
    reverseDuration: const Duration(milliseconds: 140),
  );
  late final AnimationController _pillAnim = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 4),
  )..repeat();
  bool _open = false;

  @override
  void initState() {
    super.initState();
    ProfileStore.instance.refresh();
    unawaited(ProfilePackRegistry.refreshFromServer());
  }

  @override
  void dispose() {
    _pillAnim.dispose();
    _anim.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_open) {
      _close();
    } else {
      setState(() => _open = true);
      _portal.show();
      _anim.forward();
    }
  }

  Future<void> _close() async {
    if (!_open) return;
    setState(() => _open = false);
    await _anim.reverse();
    if (!_open && mounted && _portal.isShowing) _portal.hide();
  }

  Future<void> _signOut() async {
    final url = Uri.parse('${ProfileStore.base}/api/auth/logout');
    final headers = ProfileStore.authHeaders;
    unawaited(
      http
          .post(url, headers: headers)
          .timeout(const Duration(seconds: 5))
          .then<void>((_) {}, onError: (_) {}),
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('server_user');
      await prefs.remove('server_pass');
    } catch (_) {}
    Api.instance.username = '';
    Api.instance.password = '';
    ProfileStore.instance.clear();
    await SessionGate.signOut();
  }

  Future<void> _onSelected(_MenuAction action) async {
    await _close();
    if (!mounted) return;
    if (action == _MenuAction.edit) {
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const _EditProfileDialog(),
      );
    } else if (action == _MenuAction.switchProfile) {
      unawaited(PlayerHub.instance.stop());
      SocialService.instance.pinned.value = false;
      SocialService.instance.panelOpen.value = false;
      SessionGate.switching.value = true;
    } else {
      await _signOut();
    }
  }

  Widget _menuOption(IconData icon, String label, VoidCallback onTap,
      {Color color = Colors.white}) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        hoverColor: color.withAlpha(26),
        splashColor: color.withAlpha(36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              Icon(icon, size: 19, color: color),
              const SizedBox(width: 11),
              Text(
                label,
                style: TextStyle(
                  color: color,
                  fontWeight: FontWeight.w700,
                  fontSize: 13.5,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGlassMenu(BuildContext context, ProfileStore store) {
    final curve = CurvedAnimation(
      parent: _anim,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _close,
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          targetAnchor: Alignment.bottomRight,
          followerAnchor: Alignment.topRight,
          offset: const Offset(0, 8),
          child: FadeTransition(
            opacity: curve,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.94, end: 1.0).animate(curve),
              alignment: Alignment.topRight,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                  child: Container(
                    width: 224,
                    decoration: BoxDecoration(
                      color: const Color(0xFF120D1F).withAlpha(215),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: const Color(0xFFE040FB).withAlpha(80),
                        width: 1.2,
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(14, 13, 14, 11),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                store.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14,
                                ),
                              ),
                              if (store.subtitle.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  store.subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withAlpha(185),
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        Container(height: 1, color: Colors.white.withAlpha(45)),
                        const SizedBox(height: 4),
                        if (!store.legacy)
                          _menuOption(
                            Icons.manage_accounts_rounded,
                            'Edit profile',
                            () => _onSelected(_MenuAction.edit),
                          ),
                        _menuOption(
                          Icons.switch_account_rounded,
                          'Switch profile',
                          () => _onSelected(_MenuAction.switchProfile),
                        ),
                        _menuOption(
                          Icons.logout_rounded,
                          'Sign out',
                          () => _onSelected(_MenuAction.signOut),
                          color: Colors.redAccent,
                        ),
                        const SizedBox(height: 4),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildProfilePill(BuildContext context, ProfileStore store) {
    final scheme = Theme.of(context).colorScheme;
    final rawUser =
        store.username.isNotEmpty ? store.username : Api.instance.username;
    final cached = ProfileCustomCache.instance.get(rawUser);
    final pack = ProfilePackRegistry.byId(cached?.packId);
    final badge = (cached?.badge ?? '').trim();
    final showBadge = badge.isNotEmpty;
    final isAnimBadge = pack != null
        ? pack.animatedBadges.contains(badge)
        : _ProfilePanelViewState._animBadges.contains(badge);
    final isBoyBadge = badge == 'King of Cinema' || badge == 'Nemesis Subject';
    final ringCol = ringColorForId(cached?.ringId ?? 'violet');

    return AnimatedBuilder(
      animation: _pillAnim,
      builder: (context, _) {
        final t = _pillAnim.value;
        final wave = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
        final BoxDecoration pillDeco = pack?.pillDecorationBuilder != null
            ? pack!.pillDecorationBuilder!(t, _open)
            : BoxDecoration(
                color: scheme.onSurface.withAlpha(_open ? 30 : 16),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: cached != null
                      ? ringCol.withAlpha(_open ? 210 : 135)
                      : scheme.onSurface.withAlpha(40),
                  width: cached != null ? 1.3 : 1.0,
                ),
              );

        final avSize = widget.compact ? 28.0 : 34.0;
        final baseAvatar = _ProfileAvatar(
            bytes: store.avatar,
            name: store.displayName,
            radius: widget.compact ? 13 : 15);
        final framedAvatar = rawUser.isNotEmpty
            ? ThemedAvatar(
                username: rawUser,
                size: avSize,
                showBadge: false,
                child: baseAvatar,
              )
            : baseAvatar;

        return Container(
          padding: widget.compact
              ? const EdgeInsets.fromLTRB(4, 3, 6, 3)
              : const EdgeInsets.fromLTRB(5, 4, 10, 4),
          decoration: pillDeco,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              framedAvatar,
              if (MediaQuery.of(context).size.width >= 780) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 165),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        store.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 12.5,
                            height: 1.15),
                      ),
                      if (showBadge) ...[
                        const SizedBox(height: 2),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            gradient: isAnimBadge
                                ? LinearGradient(
                                    begin: Alignment(-1.0 + 2.0 * wave, -0.5),
                                    end: Alignment(1.0 + 2.0 * wave, 0.5),
                                    colors: pack != null
                                        ? [
                                            pack.primaryColor,
                                            const Color(0xFFFFFFFF),
                                            pack.primaryColor
                                          ]
                                        : (isBoyBadge
                                            ? const [
                                                Color(0xFF1D4ED8),
                                                Color(0xFF00E5FF),
                                                Color(0xFF1D4ED8)
                                              ]
                                            : const [
                                                Color(0xFFBE185D),
                                                Color(0xFFFFCA28),
                                                Color(0xFFBE185D)
                                              ]),
                                  )
                                : null,
                            color: isAnimBadge
                                ? null
                                : (pack?.primaryColor ?? ringCol).withAlpha(55),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: isAnimBadge
                                  ? Colors.white.withAlpha(180)
                                  : (pack?.primaryColor ?? ringCol)
                                      .withAlpha(155),
                              width: 0.8,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (pack != null) ...[
                                pack.emblemBuilder(context, 9),
                                const SizedBox(width: 3),
                              ] else if (isAnimBadge) ...[
                                Icon(
                                  isBoyBadge
                                      ? Icons.workspace_premium_rounded
                                      : Icons.auto_awesome_rounded,
                                  size: 9,
                                  color: Colors.white,
                                ),
                                const SizedBox(width: 3),
                              ],
                              Flexible(
                                child: Text(
                                  badge,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(9,
                                      weight: FontWeight.w800,
                                      height: 1.1,
                                      color: isAnimBadge
                                          ? Colors.black
                                          : (pack?.accentColor ??
                                              AppColors.primaryLight)),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(width: 4),
              AnimatedRotation(
                turns: _open ? 0.25 : 0,
                duration: const Duration(milliseconds: 150),
                child: const Icon(Icons.chevron_right_rounded, size: 20),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        ProfileStore.instance,
        ProfileCustomCache.instance,
        ProfilePackRegistry.notifier,
      ]),
      builder: (context, _) {
        final store = ProfileStore.instance;
        return OverlayPortal(
          controller: _portal,
          overlayChildBuilder: (ctx) => _buildGlassMenu(ctx, store),
          child: CompositedTransformTarget(
            link: _link,
            child: Tooltip(
              message: 'Account',
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: _toggle,
                  child: _buildProfilePill(context, store),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ProfileAvatar extends StatelessWidget {
  const _ProfileAvatar(
      {required this.bytes, required this.name, this.radius = 15});

  final Uint8List? bytes;
  final String name;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final initial = name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase();

    return CircleAvatar(
      radius: radius,
      backgroundColor: scheme.primary.withAlpha(60),
      backgroundImage: bytes != null ? MemoryImage(bytes!) : null,
      child: bytes == null
          ? Text(
              initial,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            )
          : null,
    );
  }
}

class _EditProfileDialog extends StatefulWidget {
  const _EditProfileDialog();

  @override
  State<_EditProfileDialog> createState() => _EditProfileDialogState();
}

class _EditProfileDialogState extends State<_EditProfileDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _first;
  late final TextEditingController _last;
  late final TextEditingController _phone;
  String _iso = '';
  String _dial = '';
  late final TextEditingController _email;
  late final TextEditingController _username;
  int? _age;
  Uint8List? _newAvatar;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final p = ProfileStore.instance.profile ?? const <String, dynamic>{};
    _username = TextEditingController(text: ProfileStore.instance.username);
    _first = TextEditingController(text: '${p['firstName'] ?? ''}');
    _last = TextEditingController(text: '${p['lastName'] ?? ''}');
    final storedPhone = '${p['phone'] ?? ''}'.trim();
    var national = storedPhone;
    var dial = '';
    if (storedPhone.startsWith('+')) {
      final space = storedPhone.indexOf(' ');
      if (space > 0) {
        dial = storedPhone.substring(0, space);
        national = storedPhone.substring(space + 1).trim();
      }
    }
    _dial = dial;
    _iso = dial.isNotEmpty ? dial : _deviceCountry;
    _phone = TextEditingController(text: national);
    _email = TextEditingController(text: '${p['email'] ?? ''}');
    final age = p['age'];
    _age = age is int ? age : int.tryParse('$age');
    if (_age != null && (_age! < 13 || _age! > 100)) _age = null;
  }

  @override
  void dispose() {
    _username.dispose();
    _first.dispose();
    _last.dispose();
    _phone.dispose();
    _email.dispose();
    super.dispose();
  }

  InputDecoration _decoration(String label) =>
      InputDecoration(labelText: label, filled: true);
  Future<void> _save() async {
    if (_busy || !(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? failure;
    try {
      final oldName = ProfileStore.instance.username;
      final newName = _username.text.trim();
      if (newName != oldName) {
        if (newName.toLowerCase() != oldName.toLowerCase() &&
            Downloads.instance.hasActive) {
          throw _AuthError(
              'Wait for your downloads to finish, then change your username.');
        }
        final renamed = await http
            .post(Uri.parse('${ProfileStore.base}/api/me/username'),
                headers: {
                  ...ProfileStore.authHeaders,
                  'Content-Type': 'application/json'
                },
                body: jsonEncode({'username': newName}))
            .timeout(const Duration(seconds: 30));
        final result = jsonDecode(utf8.decode(renamed.bodyBytes));
        if (renamed.statusCode != 200 ||
            result is! Map ||
            result['success'] != true) {
          throw _AuthError(result is Map && result['error'] != null
              ? '${result['error']}'
              : 'Could not change the username (${renamed.statusCode}).');
        }
        await Downloads.instance.renameUser(oldName, newName);
        await SessionGate.renameAccount(oldName, newName);
        Api.instance.username = newName;
        ProfileStore.instance.username = newName;
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('server_user', newName);
        } catch (_) {}
        await SessionGate.signIn();
      }
      final response = await http
          .post(Uri.parse('${ProfileStore.base}/api/me/profile'),
              headers: {
                ...ProfileStore.authHeaders,
                'Content-Type': 'application/json'
              },
              body: jsonEncode({
                'firstName': _first.text.trim(),
                'lastName': _last.text.trim(),
                'phone': _composePhone(_dial, _phone.text),
                'age': _age,
                if (_newAvatar != null) 'avatar': base64Encode(_newAvatar!)
              }))
          .timeout(const Duration(seconds: 30));
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (response.statusCode != 200 ||
          decoded is! Map ||
          decoded['success'] != true) {
        failure = decoded is Map && decoded['error'] != null
            ? '${decoded['error']}'
            : 'Could not save (${response.statusCode}).';
      } else {
        await ProfileStore.instance.refresh();
        if (mounted) Navigator.of(context).pop();
        return;
      }
    } on _AuthError catch (e) {
      failure = e.message;
    } catch (_) {
      failure = 'Could not reach the server. Please try again.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = failure;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
            child: Container(
              decoration: BoxDecoration(
                  color: const Color(0xFF120D1F).withAlpha(215),
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                      color: const Color(0xFFE040FB).withAlpha(80),
                      width: 1.2)),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Form(
                  key: _formKey,
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text('Edit profile', style: theme.textTheme.titleLarge),
                        const SizedBox(height: 20),
                        Center(
                            child: AvatarPicker(
                                bytes:
                                    _newAvatar ?? ProfileStore.instance.avatar,
                                onChanged: (bytes) =>
                                    setState(() => _newAvatar = bytes))),
                        const SizedBox(height: 22),
                        TextFormField(
                            controller: _username,
                            decoration: _decoration('Username'),
                            validator: (v) => !RegExp(r'^[A-Za-z0-9_]{3,20}$')
                                    .hasMatch((v ?? '').trim())
                                ? '3-20 letters, numbers or _'
                                : null),
                        const SizedBox(height: 14),
                        Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                  child: TextFormField(
                                      controller: _first,
                                      textCapitalization:
                                          TextCapitalization.words,
                                      decoration: _decoration('First name'),
                                      validator: (v) =>
                                          (v == null || v.trim().isEmpty)
                                              ? 'Required'
                                              : null)),
                              const SizedBox(width: 12),
                              Expanded(
                                  child: TextFormField(
                                      controller: _last,
                                      textCapitalization:
                                          TextCapitalization.words,
                                      decoration: _decoration('Last name'),
                                      validator: (v) =>
                                          (v == null || v.trim().isEmpty)
                                              ? 'Required'
                                              : null)),
                            ]),
                        const SizedBox(height: 14),
                        TextFormField(
                            controller: _email,
                            enabled: false,
                            decoration: _decoration('Email')),
                        const SizedBox(height: 14),
                        _PhoneField(
                            controller: _phone,
                            initialSelection: _iso,
                            onCountry: (iso, dial) {
                              _iso = iso;
                              _dial = dial;
                            }),
                        const SizedBox(height: 14),
                        DropdownButtonFormField<int>(
                            initialValue: _age,
                            menuMaxHeight: 320,
                            decoration: _decoration('Age'),
                            items: [
                              for (var age = 13; age <= 100; age++)
                                DropdownMenuItem<int>(
                                    value: age, child: Text('$age'))
                            ],
                            onChanged: (v) => setState(() => _age = v),
                            validator: (v) =>
                                v == null ? 'Pick your age' : null),
                        if (_error != null) ...[
                          const SizedBox(height: 14),
                          Text(_error!,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                  color: Colors.redAccent, fontSize: 13))
                        ],
                        const SizedBox(height: 22),
                        Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton(
                                  onPressed: _busy
                                      ? null
                                      : () => Navigator.of(context).pop(),
                                  child: const Text('Cancel')),
                              const SizedBox(width: 8),
                              FilledButton(
                                  onPressed: _busy ? null : _save,
                                  child: _busy
                                      ? const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(
                                              strokeWidth: 2))
                                      : const Text('Save')),
                            ]),
                      ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String get _deviceCountry {
  final code = ui.PlatformDispatcher.instance.locale.countryCode;
  return (code == null || code.isEmpty) ? 'US' : code.toUpperCase();
}

String _nationalDigits(String input) =>
    input.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
String _composePhone(String dial, String input) {
  final digits = _nationalDigits(input);
  if (digits.isEmpty) return '';
  return '${dial.isEmpty ? '+' : dial} $digits';
}

String? _phoneValidator(String? value) {
  if ((value ?? '').trim().isEmpty) return null;
  final digits = _nationalDigits(value!);
  return (digits.length < 6 || digits.length > 15) ? 'Check the number' : null;
}

class _PhoneField extends StatelessWidget {
  const _PhoneField(
      {required this.controller,
      required this.initialSelection,
      required this.onCountry});
  final TextEditingController controller;
  final String initialSelection;
  final void Function(String iso, String dial) onCountry;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return TextFormField(
      controller: controller,
      keyboardType: TextInputType.phone,
      textInputAction: TextInputAction.next,
      validator: _phoneValidator,
      decoration: InputDecoration(
          labelText: 'Phone (optional)',
          filled: true,
          prefixIconConstraints:
              const BoxConstraints(minWidth: 0, minHeight: 0),
          prefixIcon: CountryCodePicker(
              onInit: (dynamic c) => onCountry(
                  '${c?.code ?? initialSelection}', '${c?.dialCode ?? ''}'),
              onChanged: (dynamic c) => onCountry(
                  '${c?.code ?? initialSelection}', '${c?.dialCode ?? ''}'),
              initialSelection: initialSelection,
              showFlag: true,
              showDropDownButton: true,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              textStyle: TextStyle(color: scheme.onSurface, fontSize: 14),
              dialogTextStyle: TextStyle(color: scheme.onSurface),
              dialogBackgroundColor: scheme.surface)),
    );
  }
}

class SavedProfileScreen extends StatefulWidget {
  const SavedProfileScreen(
      {super.key,
      required this.accounts,
      required this.onSelectAccount,
      required this.onRemoveAccount,
      required this.onAddAccount,
      required this.onDownloads,
      this.verifyingUser,
      this.error});
  final List<SavedAccount> accounts;
  final ValueChanged<SavedAccount> onSelectAccount;
  final ValueChanged<SavedAccount> onRemoveAccount;
  final VoidCallback onAddAccount;
  final VoidCallback onDownloads;
  final String? verifyingUser;
  final String? error;
  @override
  State<SavedProfileScreen> createState() => _SavedProfileScreenState();
}

class _SavedProfileScreenState extends State<SavedProfileScreen> {
  int _secretTaps = 0;
  DateTime _lastSecretTap = DateTime.fromMillisecondsSinceEpoch(0);
  String? _manualNotice;
  void _onTitleTap() {
    final now = DateTime.now();
    if (now.difference(_lastSecretTap).inSeconds > 2) _secretTaps = 0;
    _lastSecretTap = now;
    _secretTaps++;
    if (_secretTaps >= 7) {
      _secretTaps = 0;
      _openManualServerModal();
    }
  }

  Future<void> _openManualServerModal() async {
    final ctl = TextEditingController(text: Api.instance.baseUrl);
    final raw = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        barrierColor: Colors.black.withAlpha(165),
        builder: (ctx) => Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            insetPadding: const EdgeInsets.all(24),
            child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: BackdropFilter(
                        filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                        child: Container(
                            padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
                            decoration: BoxDecoration(
                                color: const Color(0xFF120D1F).withAlpha(215),
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(
                                    color:
                                        const Color(0xFFE040FB).withAlpha(80),
                                    width: 1.2)),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text('Manual Server Connection',
                                      style: displayStyle(20)),
                                  const SizedBox(height: 6),
                                  Text(
                                      'Enter a localhost address, private IP, public IP, or ngrok URL.',
                                      style:
                                          bodyStyle(13, color: Colors.white70)),
                                  const SizedBox(height: 18),
                                  TextField(
                                      controller: ctl,
                                      autofocus: true,
                                      style: bodyStyle(14),
                                      decoration: InputDecoration(
                                          labelText: 'Server URL or IP',
                                          hintText:
                                              'localhost:8080, 192.168.1.50:8080, or https://...ngrok-free.app',
                                          filled: true,
                                          fillColor: Colors.white.withAlpha(16),
                                          border: OutlineInputBorder(
                                              borderRadius:
                                                  BorderRadius.circular(14),
                                              borderSide: BorderSide(
                                                  color: Colors.white
                                                      .withAlpha(45)))),
                                      onSubmitted: (v) =>
                                          Navigator.of(ctx).pop(v)),
                                  const SizedBox(height: 20),
                                  Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.of(ctx).pop(),
                                            child: Text('Cancel',
                                                style: bodyStyle(14,
                                                    weight: FontWeight.w700))),
                                        const SizedBox(width: 10),
                                        FilledButton(
                                            style: FilledButton.styleFrom(
                                                backgroundColor:
                                                    const Color(0xFFE040FB),
                                                foregroundColor: Colors.white,
                                                shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            14))),
                                            onPressed: () =>
                                                Navigator.of(ctx).pop(ctl.text),
                                            child: Text('Connect',
                                                style: bodyStyle(14,
                                                    weight: FontWeight.w800)))
                                      ]),
                                ])))))));
    Future<void>.delayed(const Duration(milliseconds: 300), ctl.dispose);
    if (raw == null || raw.trim().isEmpty || !mounted) return;
    await Api.instance.setManualServer(raw);
    if (mounted) {
      setState(() => _manualNotice = 'Connected to ${Api.instance.baseUrl}');
    }
  }

    @override
  Widget build(BuildContext context) {
    final accounts = widget.accounts;
    final verifyingUser = widget.verifyingUser;
    final error = widget.error;
    final compact =
        !PlatformEnv.isDesktop || MediaQuery.of(context).size.width < 600;
    final tile = compact ? 104.0 : 148.0;

    return Scaffold(
        backgroundColor: AppColors.bg,
        body: SafeArea(
            bottom: false,
            child: Column(children: [
              if (PlatformEnv.isDesktop)
                Container(
                    height: 44,
                    decoration: const BoxDecoration(
                        color: AppColors.bg,
                        border:
                            Border(bottom: BorderSide(color: AppColors.line))),
                    child: Row(children: [
                      Expanded(
                          child: DragToMoveArea(
                              child: Padding(
                                  padding: const EdgeInsets.only(left: 16),
                                  child: Row(children: [
                                    Image.asset(AppConfig.logoAsset,
                                        width: 22,
                                        height: 22,
                                        errorBuilder: (_, __, ___) =>
                                            const Icon(
                                                Icons.play_circle_fill_rounded,
                                                size: 22,
                                                color: AppColors.primary)),
                                    const SizedBox(width: 10),
                                    Text(AppConfig.appName,
                                        style: bodyStyle(12.5))
                                  ])))),
                      const WindowButtons(height: 44)
                    ])),
              Expanded(
                  child: Stack(fit: StackFit.expand, children: [
                Image.asset('assets/brand.jpg',
                    fit: BoxFit.cover,
                    filterQuality: FilterQuality.high,
                    isAntiAlias: true,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink()),
                DecoratedBox(
                    decoration: BoxDecoration(
                        gradient: RadialGradient(
                            center: Alignment.center,
                            radius: 1.1,
                            colors: [
                      AppColors.bg.withAlpha(165),
                      AppColors.bg.withAlpha(235)
                    ]))),
                const IgnorePointer(
                    child: CustomPaint(painter: _CinemaGrainPainter())),
                ListenableBuilder(
                    listenable: Api.instance,
                    builder: (context, _) {
                      final online = Api.instance.serverAvailable;
                      return Center(
                          child: SingleChildScrollView(
                              padding: EdgeInsets.all(compact ? 16 : 32),
                              child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: _onTitleTap,
                                        child: Text("Who's watching?",
                                            textAlign: TextAlign.center,
                                            style: GoogleFonts.cinzelDecorative(
                                                fontSize: compact ? 26 : 42,
                                                fontWeight: FontWeight.w700,
                                                letterSpacing:
                                                    compact ? 0.8 : 1.4,
                                                color: Colors.white,
                                                shadows: const [
                                                  Shadow(
                                                      color: Colors.black87,
                                                      blurRadius: 16,
                                                      offset: Offset(0, 3))
                                                ]))),
                                    SizedBox(height: compact ? 8 : 12),
                                    Text('Select an Account to Proceed',
                                        textAlign: TextAlign.center,
                                        style: GoogleFonts.rammettoOne(
                                            fontSize: compact ? 10 : 13.0,
                                            letterSpacing: compact ? 0.8 : 1.4,
                                            color: Colors.white.withAlpha(185),
                                            shadows: const [
                                              Shadow(
                                                  color: Colors.black87,
                                                  blurRadius: 12,
                                                  offset: Offset(0, 2))
                                            ])),
                                    SizedBox(height: compact ? 22 : 36),
                                    Wrap(
                                        spacing: compact ? 16 : 28,
                                        runSpacing: compact ? 16 : 24,
                                        alignment: WrapAlignment.center,
                                        children: [
                                          for (final acc in accounts)
                                            _SavedProfileTile(
                                                account: acc,
                                                size: tile,
                                                verifying: verifyingUser ==
                                                    acc.username,
                                                disabled: verifyingUser != null,
                                                onTap: () =>
                                                    widget.onSelectAccount(acc),
                                                onRemove: () => widget
                                                    .onRemoveAccount(acc)),
                                          if (accounts.length <
                                              SessionGate.maxProfiles)
                                            _AddProfileTile(
                                                size: tile,
                                                disabled: verifyingUser != null,
                                                onTap: widget.onAddAccount),
                                        ]),
                                    if (!online) ...[
                                      const SizedBox(height: 18),
                                      Text(Api.instance.connectionStatus,
                                          textAlign: TextAlign.center,
                                          style: bodyStyle(12,
                                              color: AppColors.textDim))
                                    ],
                                    if (_manualNotice != null) ...[
                                      const SizedBox(height: 12),
                                      Text(_manualNotice!,
                                          textAlign: TextAlign.center,
                                          style: bodyStyle(12.5,
                                              color: AppColors.primaryLight))
                                    ],
                                    if (error != null) ...[
                                      const SizedBox(height: 14),
                                      Text(error,
                                          textAlign: TextAlign.center,
                                          style: bodyStyle(13,
                                              color: Colors.redAccent))
                                    ],
                                    if (!PlatformEnv.isWeb) ...[
                                      SizedBox(height: compact ? 24 : 36),
                                      OutlinedButton.icon(
                                          onPressed: widget.onDownloads,
                                          icon: const Icon(
                                              Icons.download_rounded,
                                              size: 18),
                                          label: const Text('Downloads')),
                                    ],
                                  ])));
                    }),
              ])),
            ])));
  }
}

class _SavedProfileTile extends StatefulWidget {
  const _SavedProfileTile(
      {required this.account,
      required this.size,
      required this.verifying,
      required this.disabled,
      required this.onTap,
      required this.onRemove});
  final SavedAccount account;
  final double size;
  final bool verifying;
  final bool disabled;
  final VoidCallback onTap;
  final VoidCallback onRemove;
  @override
  State<_SavedProfileTile> createState() => _SavedProfileTileState();
}

class _SavedProfileTileState extends State<_SavedProfileTile> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final name = widget.account.label;
    final avatar = widget.account.avatarBytes;
    final initial = name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase();
    final s = widget.size;
    final small = s < 130;
    // Phones have no hover, so always show the sign-out badge there
    final showRemove = !widget.disabled && (_hover || !PlatformEnv.isDesktop);

    return MouseRegion(
        cursor: widget.disabled
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
            onTap: widget.disabled ? null : widget.onTap,
            child: AnimatedScale(
                scale: (_hover && !widget.disabled) ? 1.05 : 1.0,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  SizedBox(
                      width: s,
                      height: s,
                      child: Stack(clipBehavior: Clip.none, children: [
                        AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            decoration: BoxDecoration(
                                borderRadius:
                                    BorderRadius.circular(small ? 18 : 22),
                                color: AppColors.surfaceHigh,
                                border: Border.all(
                                    color: _hover
                                        ? Colors.white
                                        : AppColors.primary.withAlpha(110),
                                    width: _hover ? 3 : 2),
                                boxShadow: [
                                  BoxShadow(
                                      color: (_hover
                                              ? AppColors.primary
                                              : Colors.black)
                                          .withAlpha(_hover ? 110 : 120),
                                      blurRadius: _hover ? 30 : 14,
                                      offset: const Offset(0, 8))
                                ]),
                            child: ClipRRect(
                                borderRadius:
                                    BorderRadius.circular(small ? 15 : 19),
                                child: Stack(fit: StackFit.expand, children: [
                                  if (avatar != null)
                                    Image.memory(avatar,
                                        fit: BoxFit.cover,
                                        gaplessPlayback: true)
                                  else
                                    Image.network(
                                      Api.instance
                                          .uri(
                                              '/api/social/avatar/${Uri.encodeComponent(widget.account.username)}')
                                          .toString(),
                                      headers: Api.instance.headers,
                                      fit: BoxFit.cover,
                                      gaplessPlayback: true,
                                      errorBuilder: (_, __, ___) => Center(
                                          child: Text(initial,
                                              style: displayStyle(small ? 38 : 52,
                                                  color:
                                                      AppColors.primaryLight))),
                                    ),
                                  if (widget.verifying)
                                    const ColoredBox(
                                        color: Colors.black54,
                                        child: Center(
                                            child: CircularProgressIndicator(
                                                color:
                                                    AppColors.primaryLight))),
                                ]))),
                        if (showRemove)
                          Positioned(
                              top: -6,
                              right: -6,
                              child: Tooltip(
                                  message: 'Sign out of $name',
                                  child: Material(
                                      color: Colors.redAccent,
                                      shape: const CircleBorder(),
                                      child: InkWell(
                                          customBorder: const CircleBorder(),
                                          onTap: widget.onRemove,
                                          child: Padding(
                                              padding:
                                                  EdgeInsets.all(small ? 5 : 6),
                                              child: Icon(Icons.logout_rounded,
                                                  size: small ? 12 : 14,
                                                  color: Colors.white)))))),
                      ])),
                  SizedBox(height: small ? 8 : 12),
                  SizedBox(
                      width: s,
                      child: Text(name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: bodyStyle(small ? 13.5 : 17,
                              weight: FontWeight.w700,
                              color:
                                  _hover ? Colors.white : AppColors.textDim))),
                ]))));
  }
}

class _AddProfileTile extends StatefulWidget {
  const _AddProfileTile(
      {required this.size, required this.disabled, required this.onTap});
  final double size;
  final bool disabled;
  final VoidCallback onTap;
  @override
  State<_AddProfileTile> createState() => _AddProfileTileState();
}

class _AddProfileTileState extends State<_AddProfileTile> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final s = widget.size;
    final small = s < 130;
    return MouseRegion(
        cursor: widget.disabled
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
            onTap: widget.disabled ? null : widget.onTap,
            child: AnimatedScale(
                scale: (_hover && !widget.disabled) ? 1.05 : 1.0,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      width: s,
                      height: s,
                      decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(small ? 18 : 22),
                          color: _hover
                              ? AppColors.surfaceHigh
                              : AppColors.surface,
                          border: Border.all(
                              color: _hover ? Colors.white : AppColors.line,
                              width: _hover ? 2.5 : 1.5)),
                      child: Icon(Icons.add_rounded,
                          size: small ? 38 : 52,
                          color: _hover ? Colors.white : AppColors.textDim)),
                  SizedBox(height: small ? 8 : 12),
                  Text('Add Profile',
                      style: bodyStyle(small ? 13.5 : 17,
                          weight: FontWeight.w700,
                          color: _hover ? Colors.white : AppColors.textDim)),
                ]))));
  }
}


class _CinemaGrainPainter extends CustomPainter {
  const _CinemaGrainPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black.withAlpha(38)
      ..strokeWidth = 1;
    const step = 3.0;
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _CinemaGrainPainter oldDelegate) => false;
}

class _StarfieldUnderlayPainter extends CustomPainter {
  const _StarfieldUnderlayPainter({required this.progress});
  final double progress;
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < 26; i++) {
      final fx = ((i * 73 + 19) % 100) / 100.0;
      final fy =
          (((i * 41 + 11) % 100) / 100.0 + progress * (0.25 + (i % 3) * 0.12)) %
              1.0;
      final twinkle =
          0.35 + 0.65 * (0.5 + 0.5 * math.sin((progress * 2 * math.pi) + i));
      p.color = (i.isEven ? const Color(0xFFE040FB) : const Color(0xFF00E5FF))
          .withAlpha((150 * twinkle * fy).toInt().clamp(0, 255));
      canvas.drawCircle(Offset(fx * size.width, fy * size.height),
          (i % 2 == 0) ? 1.6 : 1.1, p);
    }
  }

  @override
  bool shouldRepaint(covariant _StarfieldUnderlayPainter old) =>
      old.progress != progress;
}

class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter(
      {required this.color, this.radius = 22, this.isCircle = false});
  final Color color;
  final double radius;
  final bool isCircle;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;
    final path = Path();
    if (isCircle) {
      path.addOval((Offset.zero & size).deflate(1.5));
    } else {
      path.addRRect(RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(1.5), Radius.circular(radius)));
    }
    for (final metric in path.computeMetrics()) {
      double dist = 0;
      while (dist < metric.length) {
        canvas.drawPath(
            metric.extractPath(dist, math.min(dist + 6, metric.length)), paint);
        dist += 11;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedBorderPainter old) =>
      old.color != color || old.radius != radius || old.isCircle != isCircle;
}
