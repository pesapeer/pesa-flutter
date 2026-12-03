import Flutter
import PassKit
import UIKit

/// The one native thing the SDK needs on iOS: keeping the card screen out
/// of the app switcher. The window is covered while the app is inactive so
/// the multitasking snapshot shows nothing.
///
/// Screenshots are not blocked. The known way to do that, re-parenting the
/// window's layer under a secure UITextField, draws the screen clipped or
/// scaled on recent iOS and leaves it black after the app was backgrounded.
/// A card form the customer cannot read is worse than one they can
/// screenshot of their own card.
///
/// It also shows the Apple Pay sheet and draws the Apple Pay button.
public class PesaCheckoutPlugin: NSObject, FlutterPlugin {
  private var cover: UIView?
  private var observers: [NSObjectProtocol] = []

  /// The Dart call waiting for the Apple Pay sheet. One at a time.
  private var walletResult: FlutterResult?
  private var walletController: PKPaymentAuthorizationController?
  private var walletCountry = ""

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "pesa_checkout/secure", binaryMessenger: registrar.messenger())
    let instance = PesaCheckoutPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.publish(instance)
    registrar.register(ApplePayButtonFactory(), withId: "pesa_checkout/apple_pay_button")
  }

  /// The engine is going: a waiting Apple Pay call is answered, not left hanging.
  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    walletController?.dismiss(completion: nil)
    walletController = nil
    walletFinish(FlutterError(code: "wallet_unavailable", message: "The engine went away during Apple Pay.", details: nil))
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "enable":
      enable()
      result(nil)
    case "disable":
      disable()
      result(nil)
    case "deviceId":
      result(deviceId())
    case "walletAvailable":
      result(walletAvailable(call.arguments as? [String: Any] ?? [:]))
    case "walletPay":
      walletPay(call.arguments as? [String: Any] ?? [:], result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// The install's random device ID, which goes with a payment for Pesa's
  /// fraud checks. Made once and kept in UserDefaults.
  private func deviceId() -> String {
    let key = "co.pesa.checkout.deviceId"
    if let saved = UserDefaults.standard.string(forKey: key) { return saved }
    let id = UUID().uuidString.lowercased()
    UserDefaults.standard.set(id, forKey: key)
    return id
  }

  private var window: UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
  }

  private func enable() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
      self?.showCover()
    })
    for name in [UIApplication.didBecomeActiveNotification, UIApplication.willEnterForegroundNotification] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.hideCover()
      })
    }
  }

  private func disable() {
    hideCover()
    observers.forEach(NotificationCenter.default.removeObserver)
    observers.removeAll()
  }

  private func showCover() {
    guard cover == nil, let window = window else { return }
    let view = UIView(frame: window.bounds)
    view.backgroundColor = .systemBackground
    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    window.addSubview(view)
    cover = view
  }

  private func hideCover() {
    cover?.removeFromSuperview()
    cover = nil
  }
}

// MARK: - Apple Pay

extension PesaCheckoutPlugin: PKPaymentAuthorizationControllerDelegate {
  /// PassKit networks for the session's names. Unknown names are left out.
  private static func networks(_ names: Any?) -> [PKPaymentNetwork] {
    let known: [String: PKPaymentNetwork] = ["visa": .visa, "mastercard": .masterCard]
    return ((names as? [String]) ?? []).compactMap { known[$0.lowercased()] }
  }

  private func walletAvailable(_ args: [String: Any]) -> Bool {
    guard args["wallet"] as? String == "apple_pay",
          let merchantId = args["merchantId"] as? String, !merchantId.isEmpty else { return false }
    let networks = Self.networks(args["supportedNetworks"])
    return !networks.isEmpty && PKPaymentAuthorizationController.canMakePayments(usingNetworks: networks)
  }

  private func walletPay(_ args: [String: Any], result: @escaping FlutterResult) {
    guard args["wallet"] as? String == "apple_pay",
          let merchantId = args["merchantId"] as? String, !merchantId.isEmpty else {
      result(FlutterError(code: "wallet_unavailable", message: "Apple Pay needs applePayMerchantId.", details: nil))
      return
    }
    guard walletResult == nil else {
      result(FlutterError(code: "wallet_busy", message: "Apple Pay is already showing.", details: nil))
      return
    }
    let amount = NSDecimalNumber(string: args["amount"] as? String ?? "", locale: Locale(identifier: "en_US_POSIX"))
    guard amount != NSDecimalNumber.notANumber else {
      result(FlutterError(code: "wallet_unavailable", message: "The amount is not a number.", details: nil))
      return
    }
    let request = PKPaymentRequest()
    request.merchantIdentifier = merchantId
    request.countryCode = args["countryCode"] as? String ?? ""
    request.currencyCode = args["currencyCode"] as? String ?? ""
    request.supportedNetworks = Self.networks(args["supportedNetworks"])
    if #available(iOS 17.0, *) {
      request.merchantCapabilities = .threeDSecure
    } else {
      request.merchantCapabilities = .capability3DS
    }
    request.paymentSummaryItems = [
      PKPaymentSummaryItem(label: args["label"] as? String ?? "Pesa", amount: amount, type: .final),
    ]
    request.requiredBillingContactFields = [.name, .postalAddress]

    walletResult = result
    walletCountry = request.countryCode
    let controller = PKPaymentAuthorizationController(paymentRequest: request)
    controller.delegate = self
    walletController = controller
    controller.present { [weak self] presented in
      guard !presented else { return }
      DispatchQueue.main.async {
        self?.walletController = nil
        self?.walletFinish(FlutterError(code: "wallet_unavailable", message: "Apple Pay could not be shown.", details: nil))
      }
    }
  }

  /// Answers Dart with the token (base64 of paymentData; never logged),
  /// then tells the sheet it succeeded. The checkout decides the outcome.
  public func paymentAuthorizationController(
    _ controller: PKPaymentAuthorizationController,
    didAuthorizePayment payment: PKPayment,
    handler completion: @escaping (PKPaymentAuthorizationResult) -> Void
  ) {
    let contact = payment.billingContact
    let name = [contact?.name?.givenName, contact?.name?.familyName]
      .compactMap { $0 }
      .joined(separator: " ")
    let country = contact?.postalAddress?.isoCountryCode ?? ""
    let method = payment.token.paymentMethod
    let digits = (method.displayName ?? "").filter(\.isNumber)
    walletFinish([
      "token": payment.token.paymentData.base64EncodedString(),
      "payerName": name,
      "payerCountry": (country.isEmpty ? walletCountry : country).uppercased(),
      "cardBrand": method.network?.rawValue.lowercased() ?? "",
      "cardLast4": String(digits.suffix(4)),
    ])
    completion(PKPaymentAuthorizationResult(status: .success, errors: nil))
  }

  /// The sheet is gone. Without an authorization first, the payer closed it.
  public func paymentAuthorizationControllerDidFinish(_ controller: PKPaymentAuthorizationController) {
    controller.dismiss(completion: nil)
    walletController = nil
    walletFinish(nil)
  }

  private func walletFinish(_ value: Any?) {
    guard let result = walletResult else { return }
    walletResult = nil
    result(value)
  }
}

/// PKPaymentButton, drawn only: Flutter takes the taps.
final class ApplePayButtonFactory: NSObject, FlutterPlatformViewFactory {
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let dark = (args as? [String: Any])?["dark"] as? Bool ?? true
    return ApplePayButtonView(frame: frame, dark: dark)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class ApplePayButtonView: NSObject, FlutterPlatformView {
  private let button: PKPaymentButton

  init(frame: CGRect, dark: Bool) {
    button = PKPaymentButton(paymentButtonType: .plain, paymentButtonStyle: dark ? .black : .white)
    button.frame = frame
    button.isUserInteractionEnabled = false
    super.init()
  }

  func view() -> UIView { button }
}
