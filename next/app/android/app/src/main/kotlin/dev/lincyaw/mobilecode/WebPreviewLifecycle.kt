package dev.lincyaw.mobilecode

import android.os.Build
import android.view.KeyEvent
import android.view.ViewGroup
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

private const val channelName = "dev.lincyaw.mobilecode/web_preview"

// Android terminates the whole app if a WebView renderer dies and the
// client does not acknowledge it. webview_flutter has no Dart callback
// for this event. Only the workbench can register a view, never the page.
internal class WebPreviewLifecycle : FlutterPlugin {
    private lateinit var channel: MethodChannel

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, channelName)
        channel.setMethodCallHandler { call, result ->
            if (call.method != "watch") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val id = call.argument<Number>("id")!!.toLong()
                val origin = call.argument<String>("origin")!!
                val view = WebViewFlutterAndroidExternalApi.getWebView(binding, id)
                if (view == null) {
                    result.error("NO_VIEW", "Web preview unavailable", null)
                    return@setMethodCallHandler
                }
                val events = MethodChannel(binding.binaryMessenger, "$channelName/$id")
                // Keep links in the watched view. The default pop-up handler
                // creates a second WebView with no renderer exit callback.
                view.settings.setSupportMultipleWindows(false)
                view.settings.javaScriptCanOpenWindowsAutomatically = false
                view.webViewClient = PreviewClient(view.webViewClient, origin, events)
            }
            result.success(null)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }
}

@RequiresApi(Build.VERSION_CODES.O)
private class PreviewClient(
    private val delegate: WebViewClient,
    private val origin: String,
    private val events: MethodChannel
) : WebViewClient() {
    // Keep the preview's same-origin navigation policy and main-frame
    // error reporting in Dart. WebChromeClient still reports progress.
    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) =
        delegate.shouldOverrideUrlLoading(view, request)

    // Android skips shouldOverrideUrlLoading for form POSTs. Apply the same
    // origin check to top-level requests without blocking subresources.
    override fun shouldInterceptRequest(
        view: WebView,
        request: WebResourceRequest
    ): WebResourceResponse? {
        val url = request.url
        if (request.isForMainFrame && "${url.scheme}://${url.authority}" != origin) {
            return WebResourceResponse(
                "text/plain", "UTF-8", "This link is outside the preview.".byteInputStream()
            )
        }
        return null
    }

    override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) =
        delegate.onReceivedError(view, request, error)

    override fun onUnhandledKeyEvent(view: WebView, event: KeyEvent) =
        delegate.onUnhandledKeyEvent(view, event)

    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
        (view.parent as? ViewGroup)?.removeView(view)
        view.destroy()
        events.invokeMethod("rendererGone", null)
        return true
    }
}
