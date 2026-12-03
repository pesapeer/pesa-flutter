import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../models.dart';

/// The wallet's own button: `PKPaymentButton` on iOS for
/// [WalletKind.applePay], Google's `PayButton` on Android for
/// [WalletKind.googlePay]. Nothing on any other platform.
///
/// Show it only when `PesaCheckout.canPayWithWallet` is true. [dark] picks
/// the black button (white on false). A null [onPressed] dims it and
/// ignores taps.
class PesaWalletButton extends StatelessWidget {
  const PesaWalletButton({
    super.key,
    required this.wallet,
    required this.onPressed,
    this.height = 48,
    this.dark = true,
  });

  final WalletKind wallet;
  final VoidCallback? onPressed;
  final double height;
  final bool dark;

  /// The platform view types the plugin registers.
  static const applePayViewType = 'pesa_checkout/apple_pay_button';
  static const googlePayViewType = 'pesa_checkout/google_pay_button';

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const SizedBox.shrink();
    final params = <String, Object?>{'dark': dark};
    final Widget view;
    switch ((wallet, defaultTargetPlatform)) {
      case (WalletKind.applePay, TargetPlatform.iOS):
        view = UiKitView(
          viewType: applePayViewType,
          creationParams: params,
          creationParamsCodec: const StandardMessageCodec(),
          gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
        );
      case (WalletKind.googlePay, TargetPlatform.android):
        view = AndroidView(
          viewType: googlePayViewType,
          creationParams: params,
          creationParamsCodec: const StandardMessageCodec(),
          gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
        );
      default:
        return const SizedBox.shrink();
    }
    final enabled = onPressed != null;
    // The native button only draws; taps are Flutter's, so they follow
    // onPressed as it changes.
    return Semantics(
      button: true,
      enabled: enabled,
      label: wallet == WalletKind.applePay ? 'Apple Pay' : 'Google Pay',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: SizedBox(
          height: height,
          width: double.infinity,
          child: Opacity(
            opacity: enabled ? 1 : 0.5,
            child: IgnorePointer(child: ExcludeSemantics(child: view)),
          ),
        ),
      ),
    );
  }
}
