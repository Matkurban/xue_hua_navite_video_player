package com.kurban.xue_hua_navite_video_player.cast

import android.app.Activity
import android.util.Log
import android.view.ContextThemeWrapper
import androidx.mediarouter.app.MediaRouteChooserDialog
import androidx.mediarouter.app.MediaRouteControllerDialog
import com.google.android.gms.cast.framework.CastContext

private const val CAST_DIALOG_TAG = "CastDialogHelper"

/**
 * Google Cast 路由选择与会话控制对话框辅助工具（自动包装 AppCompat 主题以兼容 FlutterActivity）。
 *
 * Helper presenting MediaRoute chooser and controller dialogs wrapped in an
 * AppCompat theme so they render cleanly on top of a standard `FlutterActivity`.
 */
internal object CastDialogHelper {
    /**
     * 在主线程上展示 Google Cast 设备选择对话框或当前会话控制对话框。
     *
     * Shows either the [MediaRouteControllerDialog] (when actively casting) or the
     * [MediaRouteChooserDialog] (when idle) on the UI thread.
     *
     * @param activity 当前前景 [Activity]。Current foreground [Activity].
     * @param castContext Google Cast 上下文实例。Active [CastContext].
     * @param isCasting 当前是否已连接远程投屏设备。Whether a cast session is active.
     */
    fun showRouteDialog(activity: Activity, castContext: CastContext, isCasting: Boolean) {
        val selector = try {
            castContext.mergedSelector
        } catch (error: Throwable) {
            Log.e(CAST_DIALOG_TAG, "Cast route selector unavailable", error)
            null
        } ?: return

        try {
            val themedContext = ContextThemeWrapper(
                activity,
                androidx.appcompat.R.style.Theme_AppCompat_DayNight_NoActionBar,
            )
            if (isCasting) {
                MediaRouteControllerDialog(themedContext).show()
            } else {
                MediaRouteChooserDialog(themedContext).apply {
                    routeSelector = selector
                }.show()
            }
        } catch (error: Throwable) {
            Log.e(CAST_DIALOG_TAG, "Failed to show cast route dialog", error)
        }
    }
}
