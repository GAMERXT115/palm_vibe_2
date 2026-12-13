import 'profile_packs/profile_pack.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api.dart';
import 'login.dart';

// ---------------------------------------------------------------------------
// Who is signed in (loaded from the server's /api/me)
// ---------------------------------------------------------------------------
class ProfileStore extends ChangeNotifier {
  ProfileStore._();
  static final ProfileStore instance = ProfileStore._();

  bool loaded = false;
  bool legacy = true; // original hamza/mehwish-style logins have no profile
  String username = '';
  Map<String, dynamic>? profile;
  Uint8List? avatar;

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

  String get displayName {
    final p = profile;
    if (p != null) {
      final name = '${p['firstName'] ?? ''} ${p['lastName'] ?? ''}'.trim();
      if (name.isNotEmpty) return name;
    }
    final raw = username.isNotEmpty ? username : Api.instance.username;
    if (raw.isEmpty) return 'Account';
    return raw[0].toUpperCase() + raw.substring(1);
  }

  String get subtitle {
    final p = profile;
    if (p != null && '${p['email'] ?? ''}'.isNotEmpty) return '${p['email']}';
    return legacy ? 'Server account' : '';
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

      loaded = true;
      notifyListeners();
    } catch (_) {}
  }

  void clear() {
    loaded = false;
    legacy = true;
    username = '';
    profile = null;
    avatar = null;
    notifyListeners();
  }
}

enum _MenuAction { edit, signOut }

// ---------------------------------------------------------------------------
// The pill in the top bar: picture, name and an arrow that opens the menu
// ---------------------------------------------------------------------------
class ProfileMenu extends StatefulWidget {
  const ProfileMenu({super.key});

  @override
  State<ProfileMenu> createState() => _ProfileMenuState();
}

class _ProfileMenuState extends State<ProfileMenu> {
  bool _open = false;

  @override
  void initState() {
    super.initState();
    ProfilePackRegistry.refreshFromServer();
    ProfileStore.instance.refresh();
  }

  Future<void> _signOut() async {
    // Tell the server to drop this session (best effort, never blocks the UI)
    final url = Uri.parse('${ProfileStore.base}/api/auth/logout');
    final headers = ProfileStore.authHeaders;
    unawaited(
      http
          .post(url, headers: headers)
          .timeout(const Duration(seconds: 5))
          .then<void>((_) {}, onError: (_) {}),
    );

    ProfileStore.instance.clear();
    await SessionGate.signOut();
  }

  void _onSelected(_MenuAction action) {
    setState(() => _open = false);
    switch (action) {
      case _MenuAction.edit:
        showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => const _EditProfileDialog(),
        );
        break;
      case _MenuAction.signOut:
        _signOut();
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: ProfileStore.instance,
      builder: (context, _) {
        final store = ProfileStore.instance;

        return PopupMenuButton<_MenuAction>(
          tooltip: 'Account',
          offset: const Offset(0, 46),
          onOpened: () => setState(() => _open = true),
          onCanceled: () => setState(() => _open = false),
          onSelected: _onSelected,
          itemBuilder: (_) => [
            PopupMenuItem<_MenuAction>(
              enabled: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    store.displayName,
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  if (store.subtitle.isNotEmpty)
                    Text(
                      store.subtitle,
                      style: TextStyle(
                        color: scheme.onSurface.withAlpha(150),
                        fontSize: 12,
                      ),
                    ),
                ],
              ),
            ),
            const PopupMenuDivider(),
            if (!store.legacy)
              const PopupMenuItem<_MenuAction>(
                value: _MenuAction.edit,
                child: Row(
                  children: [
                    Icon(Icons.manage_accounts_rounded, size: 20),
                    SizedBox(width: 12),
                    Text('Edit profile'),
                  ],
                ),
              ),
            const PopupMenuItem<_MenuAction>(
              value: _MenuAction.signOut,
              child: Row(
                children: [
                  Icon(Icons.logout_rounded, size: 20),
                  SizedBox(width: 12),
                  Text('Sign out'),
                ],
              ),
            ),
          ],
          child: Container(
            padding: const EdgeInsets.fromLTRB(5, 5, 10, 5),
            decoration: BoxDecoration(
              color: scheme.onSurface.withAlpha(_open ? 30 : 16),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: scheme.onSurface.withAlpha(40)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _ProfileAvatar(bytes: store.avatar, name: store.displayName),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 150),
                  child: Text(
                    store.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                AnimatedRotation(
                  turns: _open ? 0.25 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: const Icon(Icons.chevron_right_rounded, size: 20),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ProfileAvatar extends StatelessWidget {
  const _ProfileAvatar({required this.bytes, required this.name});

  final Uint8List? bytes;
  final String name;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final initial = name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase();

    return CircleAvatar(
      radius: 15,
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

// ---------------------------------------------------------------------------
// Edit profile (name, phone, age, picture). Email stays read-only.
// ---------------------------------------------------------------------------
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
  late final TextEditingController _email;
  int? _age;
  Uint8List? _newAvatar;

  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final p = ProfileStore.instance.profile ?? const <String, dynamic>{};
    _first = TextEditingController(text: '${p['firstName'] ?? ''}');
    _last = TextEditingController(text: '${p['lastName'] ?? ''}');
    _phone = TextEditingController(text: '${p['phone'] ?? ''}');
    _email = TextEditingController(text: '${p['email'] ?? ''}');
    final age = p['age'];
    _age = age is int ? age : int.tryParse('$age');
    if (_age != null && (_age! < 13 || _age! > 100)) _age = null;
  }

  @override
  void dispose() {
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
      final response = await http
          .post(
            Uri.parse('${ProfileStore.base}/api/me/profile'),
            headers: {
              ...ProfileStore.authHeaders,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'firstName': _first.text.trim(),
              'lastName': _last.text.trim(),
              'phone': _phone.text.trim(),
              'age': _age,
              if (_newAvatar != null) 'avatar': base64Encode(_newAvatar!),
            }),
          )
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
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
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
                    bytes: _newAvatar ?? ProfileStore.instance.avatar,
                    onChanged: (bytes) => setState(() => _newAvatar = bytes),
                  ),
                ),
                const SizedBox(height: 22),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: _first,
                        textCapitalization: TextCapitalization.words,
                        decoration: _decoration('First name'),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextFormField(
                        controller: _last,
                        textCapitalization: TextCapitalization.words,
                        decoration: _decoration('Last name'),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: _email,
                  enabled: false,
                  decoration: _decoration('Email'),
                ),
                const SizedBox(height: 14),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextFormField(
                        controller: _phone,
                        keyboardType: TextInputType.phone,
                        decoration: _decoration('Phone (optional)'),
                        validator: (value) {
                          final text = (value ?? '').trim();
                          if (text.isEmpty) return null;
                          return RegExp(r'^\+?[0-9 ()\-]{7,20}$').hasMatch(text)
                              ? null
                              : 'Check the number';
                        },
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: DropdownButtonFormField<int>(
                        initialValue: _age,
                        menuMaxHeight: 320,
                        decoration: _decoration('Age'),
                        items: [
                          for (var age = 13; age <= 100; age++)
                            DropdownMenuItem<int>(
                              value: age,
                              child: Text('$age'),
                            ),
                        ],
                        onChanged: (value) => setState(() => _age = value),
                        validator: (value) =>
                            value == null ? 'Pick your age' : null,
                      ),
                    ),
                  ],
                ),
                if (_error != null) ...[
                  const SizedBox(height: 14),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.redAccent,
                      fontSize: 13,
                    ),
                  ),
                ],
                const SizedBox(height: 22),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed:
                          _busy ? null : () => Navigator.of(context).pop(),
                      child: const Text('Cancel'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _busy ? null : _save,
                      child: _busy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Save'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
