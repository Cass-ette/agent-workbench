package com.cassette.workbench

import android.app.Activity
import android.app.KeyguardManager
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import java.security.Signature

/** Only the foreground activity owns a prompt. Nothing here is saved across recreation. */
internal class DeviceVerification(private val activity: ComponentActivity) {
    private class Prompt(val signature: Signature?, val finish: (String?) -> Unit) {
        val started = SystemClock.elapsedRealtime()
        val signal = CancellationSignal()
        var success = false
    }
    private var current: Prompt? = null
    private var resumed = false
    private val credential = activity.registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        current?.let { complete(it, result.resultCode == Activity.RESULT_OK) }
    }

    fun resume() {
        resumed = true
        current?.takeIf { it.success }?.let { complete(it, true) }
    }

    fun pause() { resumed = false }

    fun close() {
        val old = current
        current = null
        old?.signal?.cancel()
    }

    private fun complete(prompt: Prompt, success: Boolean, error: String = "未通过系统验证，操作已取消。") {
        if (current !== prompt) return
        // Device credential authentication may temporarily stop the activity.
        if (success && !resumed) { prompt.success = true; return }
        current = null
        prompt.finish(when {
            !success -> error
            SystemClock.elapsedRealtime() - prompt.started > 90_000 -> "验证已超时，请重新确认。"
            else -> null
        })
    }

    @Suppress("DEPRECATION")
    fun request(title: String, detail: String, signature: Signature?, finish: (String?) -> Unit) {
        if (current != null || !resumed) { finish("请先完成当前验证后重试。"); return }
        val prompt = Prompt(signature, finish)
        current = prompt
        try {
            val guard = activity.getSystemService(KeyguardManager::class.java)
            if (guard?.isDeviceSecure != true) {
                complete(prompt, false, "请先设置手机锁屏密码，再使用远程控制或手机验证器。")
                return
            }
            if (Build.VERSION.SDK_INT >= 30) {
                val dialog = BiometricPrompt.Builder(activity).setTitle(title).setDescription(detail)
                    .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
                    .setConfirmationRequired(true).build()
                val callback = object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationError(code: Int, message: CharSequence) =
                        complete(prompt, false, "系统验证未完成：$message")
                    override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                        complete(prompt, prompt.signature == null || result.cryptoObject?.signature === prompt.signature)
                    }
                }
                if (signature == null) dialog.authenticate(prompt.signal, activity.mainExecutor, callback)
                else dialog.authenticate(BiometricPrompt.CryptoObject(signature), prompt.signal, activity.mainExecutor, callback)
            } else {
                check(signature == null)
                credential.launch(checkNotNull(guard.createConfirmDeviceCredentialIntent(title, detail)))
            }
        } catch (_: Exception) {
            complete(prompt, false, "无法启动系统验证，请检查锁屏设置后重试。")
        }
    }
}
