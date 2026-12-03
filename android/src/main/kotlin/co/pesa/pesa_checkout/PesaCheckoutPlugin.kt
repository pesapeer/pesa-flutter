package co.pesa.pesa_checkout

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.util.Base64
import android.view.View
import android.view.WindowManager
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.common.api.ResolvableApiException
import com.google.android.gms.wallet.IsReadyToPayRequest
import com.google.android.gms.wallet.PaymentData
import com.google.android.gms.wallet.PaymentDataRequest
import com.google.android.gms.wallet.PaymentsClient
import com.google.android.gms.wallet.Wallet
import com.google.android.gms.wallet.WalletConstants
import com.google.android.gms.wallet.button.ButtonConstants
import com.google.android.gms.wallet.button.ButtonOptions
import com.google.android.gms.wallet.button.PayButton
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import org.json.JSONObject
import java.util.UUID

/**
 * The native things the SDK needs on Android. FLAG_SECURE on the window
 * while the card screen is shown, so it stays out of screenshots, screen
 * recordings and the recents thumbnail. The install's random device ID,
 * kept in SharedPreferences, which goes with a payment for Pesa's fraud
 * checks. And Google Pay: the sheet and the button.
 */
class PesaCheckoutPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {
    private lateinit var channel: MethodChannel
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var context: Context? = null
    private var secured = false

    /** The Dart call waiting for the Google Pay sheet. One at a time. */
    private var walletResult: MethodChannel.Result? = null

    /** Google's sheet, waiting for an activity: it came back during a config change. */
    private var pendingResolution: ResolvableApiException? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "pesa_checkout/secure")
        channel.setMethodCallHandler(this)
        binding.platformViewRegistry.registerViewFactory(GOOGLE_PAY_BUTTON, GooglePayButtonFactory())
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        walletError("wallet_unavailable", "The engine went away during Google Pay.")
        channel.setMethodCallHandler(null)
        context = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attach(binding)
        if (secured) setSecure(true)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detach()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attach(binding)
        if (secured) setSecure(true)
    }

    override fun onDetachedFromActivity() {
        detach()
        walletError("wallet_unavailable", "The activity went away during Google Pay.")
    }

    private fun attach(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
        pendingResolution?.let {
            pendingResolution = null
            resolve(it, binding.activity)
        }
    }

    /** Opens Google's sheet on [on]. Never on an activity that is gone. */
    private fun resolve(e: ResolvableApiException, on: Activity) {
        try {
            e.startResolutionForResult(on, REQUEST_GOOGLE_PAY)
        } catch (s: IntentSender.SendIntentException) {
            walletError("wallet_unavailable", "Google Pay could not be opened.")
        }
    }

    private fun detach() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "enable" -> {
                secured = true
                setSecure(true)
                result.success(null)
            }
            "disable" -> {
                secured = false
                setSecure(false)
                result.success(null)
            }
            "deviceId" -> result.success(deviceId())
            "walletAvailable" -> walletAvailable(call, result)
            "walletPay" -> walletPay(call, result)
            else -> result.notImplemented()
        }
    }

    /** The saved ID, or a new one that is saved first. Null when it cannot be kept. */
    private fun deviceId(): String? {
        val preferences = context?.getSharedPreferences("co.pesa.checkout", Context.MODE_PRIVATE) ?: return null
        preferences.getString("device_id", null)?.let { return it }
        val id = UUID.randomUUID().toString()
        return if (preferences.edit().putString("device_id", id).commit()) id else null
    }

    private fun setSecure(on: Boolean) {
        val window = activity?.window ?: return
        activity?.runOnUiThread {
            if (on) {
                window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            }
        }
    }

    private fun paymentsClient(environment: String?): PaymentsClient? {
        val options = Wallet.WalletOptions.Builder()
            .setEnvironment(
                if (environment == "TEST") WalletConstants.ENVIRONMENT_TEST else WalletConstants.ENVIRONMENT_PRODUCTION,
            )
            .build()
        activity?.let { return Wallet.getPaymentsClient(it, options) }
        return context?.let { Wallet.getPaymentsClient(it, options) }
    }

    /** Google Pay's isReadyToPay for the request's card method. */
    private fun walletAvailable(call: MethodCall, result: MethodChannel.Result) {
        val request = call.argument<String>("request")
        if (call.argument<String>("wallet") != "google_pay" || request == null) {
            result.success(false)
            return
        }
        val client = paymentsClient(call.argument<String>("environment"))
        if (client == null) {
            result.success(false)
            return
        }
        val ready = try {
            val full = JSONObject(request)
            JSONObject()
                .put("apiVersion", full.getInt("apiVersion"))
                .put("apiVersionMinor", full.getInt("apiVersionMinor"))
                .put("allowedPaymentMethods", full.getJSONArray("allowedPaymentMethods"))
        } catch (e: Exception) {
            result.success(false)
            return
        }
        client.isReadyToPay(IsReadyToPayRequest.fromJson(ready.toString()))
            .addOnCompleteListener { task -> result.success(task.isSuccessful && task.result == true) }
    }

    /** Shows the Google Pay sheet. Answers the approved payment's map, or null when the payer closed it. */
    private fun walletPay(call: MethodCall, result: MethodChannel.Result) {
        val request = call.argument<String>("request")
        val current = activity
        if (call.argument<String>("wallet") != "google_pay" || request == null) {
            result.error("wallet_unavailable", "Only Google Pay is available on Android.", null)
            return
        }
        if (current == null) {
            result.error("wallet_unavailable", "No activity to show Google Pay on.", null)
            return
        }
        if (walletResult != null) {
            result.error("wallet_busy", "Google Pay is already showing.", null)
            return
        }
        val client = paymentsClient(call.argument<String>("environment"))
        if (client == null) {
            result.error("wallet_unavailable", "Google Pay is not available.", null)
            return
        }
        val paymentRequest = try {
            PaymentDataRequest.fromJson(request)
        } catch (e: Exception) {
            result.error("wallet_unavailable", "The Google Pay request is not valid.", null)
            return
        }
        walletResult = result
        client.loadPaymentData(paymentRequest).addOnCompleteListener { task ->
            if (task.isSuccessful) {
                walletPaid(task.result)
                return@addOnCompleteListener
            }
            when (val e = task.exception) {
                is ResolvableApiException -> {
                    val live = activity
                    // Detached for a config change: open it on the new activity in attach().
                    if (live != null) resolve(e, live) else pendingResolution = e
                }
                is ApiException ->
                    if (e.statusCode == CommonStatusCodes.CANCELED) {
                        walletAnswer(null)
                    } else {
                        walletError("wallet_unavailable", "Google Pay status ${e.statusCode}.")
                    }
                else -> walletError("wallet_unavailable", "Google Pay failed.")
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_GOOGLE_PAY) return false
        when (resultCode) {
            Activity.RESULT_OK -> {
                val paid = data?.let { PaymentData.getFromIntent(it) }
                if (paid != null) walletPaid(paid) else walletError("wallet_unavailable", "Google Pay returned no payment.")
            }
            Activity.RESULT_CANCELED -> walletAnswer(null)
            else -> walletError("wallet_unavailable", "Google Pay ended with result $resultCode.")
        }
        return true
    }

    /** The token goes back base64; it is never logged. */
    private fun walletPaid(data: PaymentData) {
        val answer = try {
            val method = JSONObject(data.toJson()).getJSONObject("paymentMethodData")
            val token = method.getJSONObject("tokenizationData").getString("token")
            val info = method.optJSONObject("info")
            val billing = info?.optJSONObject("billingAddress")
            mapOf(
                "token" to Base64.encodeToString(token.toByteArray(Charsets.UTF_8), Base64.NO_WRAP),
                "payerName" to (billing?.optString("name") ?: ""),
                "payerCountry" to (billing?.optString("countryCode") ?: ""),
                "cardBrand" to (info?.optString("cardNetwork") ?: "").lowercase(),
                "cardLast4" to (info?.optString("cardDetails") ?: ""),
            )
        } catch (e: Exception) {
            walletError("wallet_unavailable", "Google Pay's answer could not be read.")
            return
        }
        walletAnswer(answer)
    }

    private fun walletAnswer(value: Any?) {
        pendingResolution = null
        val result = walletResult ?: return
        walletResult = null
        result.success(value)
    }

    private fun walletError(code: String, message: String) {
        pendingResolution = null
        val result = walletResult ?: return
        walletResult = null
        result.error(code, message, null)
    }

    private companion object {
        const val GOOGLE_PAY_BUTTON = "pesa_checkout/google_pay_button"
        const val REQUEST_GOOGLE_PAY = 0x5053
    }
}

/**
 * Google's PayButton, drawn only: Flutter takes the taps. The payment
 * methods only shape the button's card art; the sheet uses the session's.
 */
private class GooglePayButtonFactory : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val dark = (args as? Map<*, *>)?.get("dark") as? Boolean ?: true
        val button = PayButton(context)
        button.initialize(
            ButtonOptions.newBuilder()
                .setButtonType(ButtonConstants.ButtonType.PLAIN)
                .setButtonTheme(if (dark) ButtonConstants.ButtonTheme.DARK else ButtonConstants.ButtonTheme.LIGHT)
                .setAllowedPaymentMethods(BUTTON_METHODS)
                .build(),
        )
        return object : PlatformView {
            override fun getView(): View = button
            override fun dispose() {}
        }
    }

    private companion object {
        const val BUTTON_METHODS =
            """[{"type":"CARD","parameters":{"allowedAuthMethods":["PAN_ONLY","CRYPTOGRAM_3DS"],""" +
                """"allowedCardNetworks":["VISA","MASTERCARD"]}}]"""
    }
}
