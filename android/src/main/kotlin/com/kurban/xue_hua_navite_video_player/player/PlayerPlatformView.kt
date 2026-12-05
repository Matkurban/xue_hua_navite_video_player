package com.kurban.xue_hua_navite_video_player.player

import android.content.Context
import android.graphics.Color
import android.view.LayoutInflater
import android.view.View
import android.widget.FrameLayout
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.kurban.xue_hua_navite_video_player.R
import com.kurban.xue_hua_navite_video_player.XueHuaNaviteVideoPlayerPlugin
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Flutter Android 端注册原生视频 `PlatformView` 的视图类型标识常量。
 *
 * PlatformView registry type identifier for the Android Media3 `PlayerView`.
 */
const val PLAYER_PLATFORM_VIEW_TYPE: String = "plugins.xuehua/navite_video_player"

/**
 * 托管 Media3 [PlayerView] 的 Flutter [PlatformView] 实现。
 *
 * 使用 `surface_type=texture_view` 渲染以确保 Flutter 覆盖控件可平滑叠放在视频层之上，
 * 并通过官方 [AspectRatioFrameLayout] 原生支持 fit / zoom / fill 画面适应模式。
 *
 * Flutter [PlatformView] hosting Media3 [PlayerView] inflated with `texture_view`
 * so Flutter UI chrome can overlay cleanly above video playback.
 *
 * @param context Android 视图上下文。Android view context.
 * @param plugin 所属主插件实例。Owning [XueHuaNaviteVideoPlayerPlugin].
 */
@UnstableApi
class PlayerPlatformView(
    context: Context,
    private val plugin: XueHuaNaviteVideoPlayerPlugin,
) : PlatformView {
    private val playerView: PlayerView =
        (LayoutInflater.from(context).inflate(
            R.layout.xue_hua_player_view,
            FrameLayout(context),
            false,
        ) as PlayerView).apply {
            useController = false
            setBackgroundColor(Color.BLACK)
            setShutterBackgroundColor(Color.BLACK)
            resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
        }

    init {
        plugin.attachPlayerView(playerView)
    }

    /**
     * 返回承载视频画面的原生 [PlayerView]。
     *
     * Returns the underlying native [PlayerView].
     *
     * @return 原生 [View] 实例。Underlying [View].
     */
    override fun getView(): View = playerView

    /**
     * 释放平台视图并解绑当前播放器引用。
     *
     * Detaches the [PlayerView] from the plugin and clears its player reference.
     */
    override fun dispose() {
        plugin.detachPlayerView(playerView)
        playerView.player = null
    }
}

/**
 * 创建 [PlayerPlatformView] 实例的 Flutter [PlatformViewFactory]。
 *
 * [PlatformViewFactory] creating [PlayerPlatformView] instances for Android.
 *
 * @param plugin 所属主插件实例。Owning [XueHuaNaviteVideoPlayerPlugin].
 */
@UnstableApi
class PlayerPlatformViewFactory(
    private val plugin: XueHuaNaviteVideoPlayerPlugin,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    /**
     * 按 Flutter 请求创建新的 [PlayerPlatformView]。
     *
     * Creates a new [PlayerPlatformView] instance.
     *
     * @param context Android 视图上下文。Android view context.
     * @param viewId Flutter 分配的视图 ID。Platform view identifier.
     * @param args 可选创建参数。Optional creation arguments.
     * @return 新建的 [PlatformView]。Created [PlatformView].
     */
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        return PlayerPlatformView(context, plugin)
    }
}
