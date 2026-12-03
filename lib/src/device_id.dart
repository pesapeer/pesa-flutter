import 'package:flutter/foundation.dart';

import 'secure_screen.dart';

/// The random ID this install of the app sends with a payment. Pesa's fraud
/// checks count the cards tried from one device with it.
///
/// The plugin makes the ID once and keeps it in the app's own storage
/// (`SharedPreferences` on Android, `UserDefaults` on iOS). It names the
/// install: it is not a hardware ID or the advertising ID. Removing the app
/// removes it.
///
/// Null where there is no plugin (web, desktop, tests) or the ID cannot be
/// kept. The payment then goes without one.
Future<String?> loadDeviceId() async {
  if (kIsWeb) return null;
  try {
    return await PesaSecureScreen.channel.invokeMethod<String>('deviceId');
  } catch (_) {
    return null;
  }
}
