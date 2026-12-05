package com.kurban.xue_hua_navite_video_player.platform

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.provider.Settings

/**
 * Android 活动窗口亮度控制器：负责读取、设置并在退出或解绑时恢复原始窗口亮度。
 *
 * Android [Activity] window brightness controller supporting reading, applying,
 * and restoring the original window brightness override on teardown.
 */
internal class BrightnessController {
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private var activity: Activity? = null
    private var savedBrightness: Float? = null

    /**
     * 绑定当前前景 [Activity]。
     *
     * Binds the current foreground [Activity].
     *
     * @param act 当前关联的 [Activity]。Attached [Activity].
     */
    fun bind(act: Activity?) {
        activity = act
    }

    /**
     * 解绑当前 [Activity]，并可选恢复修改前的原始窗口亮度。
     *
     * Unbinds the current [Activity], optionally restoring the saved brightness.
     *
     * @param restoreWindowBrightness 为 `true` 时恢复进入前的窗口亮度。Whether to restore brightness.
     */
    fun unbind(restoreWindowBrightness: Boolean) {
        if (restoreWindowBrightness) {
            restore()
        }
        activity = null
    }

    /**
     * 读取当前窗口或系统屏幕亮度（归一化至 `0.0..1.0`）。
     *
     * Reads the current window override or system screen brightness (`0.0..1.0`).
     *
     * @return 当前屏幕亮度值（`0.0..1.0`）；无窗口上下文时返回 `1.0`。Brightness in `0.0..1.0`.
     */
    fun getBrightness(): Double {
        val act = activity ?: return 1.0
        val window = act.window ?: return 1.0
        val override = window.attributes.screenBrightness
        if (override >= 0f) {
            return override.toDouble()
        }
        val system = try {
            Settings.System.getInt(act.contentResolver, Settings.System.SCREEN_BRIGHTNESS) / 255.0
        } catch (_: Exception) {
            1.0
        }
        return system.coerceIn(0.0, 1.0)
    }

    /**
     * 设置当前窗口屏幕亮度 [value]（自动钳制在 `0.0..1.0`），并在首次修改前保存原始值。
     *
     * Sets the window brightness to [value] (clamped to `0.0..1.0`), saving the
     * previous window override on first modification.
     *
     * @param value 目标屏幕亮度值（`0.0..1.0`）。Target brightness value (`0.0..1.0`).
     */
    fun setBrightness(value: Double) {
        val window = activity?.window ?: return
        val clamped = value.toFloat().coerceIn(0f, 1f)
        runOnMain {
            val lp = window.attributes
            if (savedBrightness == null) {
                savedBrightness = lp.screenBrightness
            }
            lp.screenBrightness = clamped
            window.attributes = lp
        }
    }

    /**
     * 恢复首次修改前保存的窗口亮度值。
     *
     * Restores the original window brightness saved prior to modification.
     */
    fun restore() {
        val original = savedBrightness ?: return
        savedBrightness = null
        val window = activity?.window ?: return
        runOnMain {
            val lp = window.attributes
            lp.screenBrightness = original
            window.attributes = lp
        }
    }

    private inline fun runOnMain(crossinline block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post { block() }
        }
    }
}
