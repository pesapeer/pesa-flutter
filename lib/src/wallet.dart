/// The Apple Pay and Google Pay sheets.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'models.dart';
import 'secure_screen.dart';

/// What the payer approved in the wallet sheet.
class WalletAuthorization {
  const WalletAuthorization({
    required this.token,
    required this.payerName,
    required this.payerCountry,
    this.cardBrand = '',
    this.cardLast4 = '',
  });

  /// Base64. Apple Pay: `PKPaymentToken.paymentData`. Google Pay: the UTF-8
  /// `paymentMethodData.tokenizationData.token`. Never log it.
  final String token;

  /// The name on the billing contact, as the wallet gave it.
  final String payerName;

  /// ISO 3166-1 alpha-2 country of the billing address.
  final String payerCountry;

  /// visa, mastercard… Empty when the wallet did not say.
  final String cardBrand;
  final String cardLast4;

  factory WalletAuthorization.fromMap(Map<Object?, Object?> m) => WalletAuthorization(
        token: m['token'] as String? ?? '',
        payerName: m['payerName'] as String? ?? '',
        payerCountry: m['payerCountry'] as String? ?? '',
        cardBrand: m['cardBrand'] as String? ?? '',
        cardLast4: m['cardLast4'] as String? ?? '',
      );

  @override
  String toString() => 'WalletAuthorization($cardBrand •••• $cardLast4)';
}

/// Shows the platform's wallet sheet. [PesaNativeWalletSheet] is the real
/// one; pass your own to `PesaCheckout(walletSheet:)` in tests.
abstract class PesaWalletSheet {
  /// Whether this device can pay with [wallet] for [session].
  Future<bool> isAvailable(WalletKind wallet, CheckoutSession session, {String? applePayMerchantId});

  /// Shows the sheet. Null when the payer closed it without paying.
  Future<WalletAuthorization?> authorize(WalletKind wallet, CheckoutSession session, {String? applePayMerchantId});
}

/// PassKit on iOS and the Google Pay API on Android, through the plugin's
/// `pesa_checkout/secure` channel.
class PesaNativeWalletSheet implements PesaWalletSheet {
  const PesaNativeWalletSheet();

  static bool _platformHas(WalletKind wallet) =>
      !kIsWeb &&
      switch (wallet) {
        WalletKind.applePay => defaultTargetPlatform == TargetPlatform.iOS,
        WalletKind.googlePay => defaultTargetPlatform == TargetPlatform.android,
      };

  @override
  Future<bool> isAvailable(WalletKind wallet, CheckoutSession session, {String? applePayMerchantId}) async {
    if (!_platformHas(wallet) || !session.offers(wallet)) return false;
    if (wallet == WalletKind.applePay && (applePayMerchantId == null || applePayMerchantId.isEmpty)) return false;
    try {
      return await PesaSecureScreen.channel
              .invokeMethod<bool>('walletAvailable', _walletArguments(wallet, session, applePayMerchantId)) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<WalletAuthorization?> authorize(WalletKind wallet, CheckoutSession session, {String? applePayMerchantId}) async {
    if (!_platformHas(wallet)) {
      throw PlatformException(code: 'wallet_unavailable', message: '${wallet.method} is not on this platform.');
    }
    final answer = await PesaSecureScreen.channel
        .invokeMapMethod<Object?, Object?>('walletPay', _walletArguments(wallet, session, applePayMerchantId));
    return answer == null ? null : WalletAuthorization.fromMap(answer);
  }
}

/// What the native side needs to build the sheet.
Map<String, Object?> _walletArguments(WalletKind wallet, CheckoutSession s, String? applePayMerchantId) =>
    switch (wallet) {
      WalletKind.applePay => {
          'wallet': wallet.method,
          'merchantId': applePayMerchantId ?? '',
          'countryCode': s.wallets.applePay?.countryCode ?? '',
          'currencyCode': s.currency,
          'supportedNetworks': s.wallets.applePay?.supportedNetworks ?? const <String>[],
          'label': [s.merchant.displayName, s.descriptor, 'Pesa'].firstWhere((l) => l.trim().isNotEmpty),
          'amount': s.amount,
        },
      WalletKind.googlePay => {
          'wallet': wallet.method,
          'environment': s.wallets.googlePay?.environment ?? 'TEST',
          'request': googlePayRequestJson(s),
        },
    };

/// The Google Pay `PaymentDataRequest` for [s], as JSON. [s] must carry
/// `wallets.googlePay`.
String googlePayRequestJson(CheckoutSession s) {
  final g = s.wallets.googlePay;
  if (g == null) throw ArgumentError.value(s.intentId, 'session', 'does not offer Google Pay');
  return jsonEncode({
    'apiVersion': 2,
    'apiVersionMinor': 0,
    'allowedPaymentMethods': [
      {
        'type': 'CARD',
        'parameters': {
          'allowedAuthMethods': ['PAN_ONLY', 'CRYPTOGRAM_3DS'],
          'allowedCardNetworks': g.allowedCardNetworks,
          'billingAddressRequired': true,
          'billingAddressParameters': {'format': 'MIN'},
        },
        'tokenizationSpecification': {
          'type': 'PAYMENT_GATEWAY',
          'parameters': {'gateway': g.gatewayId, 'gatewayMerchantId': g.gatewayMerchantId},
        },
      },
    ],
    'merchantInfo': {
      'merchantName': g.merchantName,
      if (g.merchantId != null) 'merchantId': g.merchantId,
    },
    'transactionInfo': {
      'totalPriceStatus': 'FINAL',
      'totalPrice': s.amount,
      'currencyCode': s.currency,
      'countryCode': g.countryCode,
    },
  });
}
