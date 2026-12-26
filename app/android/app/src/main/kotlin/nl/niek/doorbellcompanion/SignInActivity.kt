package nl.niek.doorbellcompanion

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.MenuItem
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.LinearLayout
import android.widget.Toolbar
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher

/**
 * Shows Home Assistant's sign-in page in the app and returns its OAuth redirect as the result.
 *
 * A browser Custom Tab depends on the browser handing `doorbell-companion://` back to the app,
 * which some browsers refuse (Brave with "Allow app links to open in apps outside of Brave" off
 * drops redirects, tapped links and verified App Links alike). Catching the redirect here works
 * with any default browser.
 */
class SignInActivity : Activity() {
    private lateinit var webView: WebView
    private var backCallback: OnBackInvokedCallback? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra(EXTRA_URL)
        if (url == null) {
            finish()
            return
        }
        val toolbar = Toolbar(this)
        setActionBar(toolbar)
        title = getString(R.string.androidSignIn)
        actionBar?.apply {
            subtitle = Uri.parse(url).encodedAuthority
            setDisplayHomeAsUpEnabled(true)
            setHomeActionContentDescription(getString(R.string.androidCancelSignIn))
        }

        webView = WebView(this).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                    val uri = request.url
                    if (uri.scheme == REDIRECT_SCHEME) {
                        setResult(RESULT_OK, Intent().setData(uri))
                        finish()
                        return true
                    }
                    // Keep HTTP(S) navigation (including SSO proxies in front of Home Assistant)
                    // in the WebView and ignore other schemes.
                    return uri.scheme != "http" && uri.scheme != "https"
                }
            }
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(toolbar, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            addView(webView, LinearLayout.LayoutParams(MATCH_PARENT, 0, 1f))
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Draw edge-to-edge on every version that supports it (Android 15 enforces it) and
            // keep the toolbar and the page's fields clear of the system bars and keyboard.
            window.setDecorFitsSystemWindows(false)
            val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK ==
                Configuration.UI_MODE_NIGHT_YES
            val lightBars = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
            window.insetsController?.setSystemBarsAppearance(if (night) 0 else lightBars, lightBars)
            root.setOnApplyWindowInsetsListener { view, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                WindowInsets.CONSUMED
            }
        }
        setContentView(root)
        if (savedInstanceState == null || webView.restoreState(savedInstanceState) == null) {
            webView.loadUrl(url)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            backCallback = OnBackInvokedCallback { goBackOrCancel() }.also {
                onBackInvokedDispatcher.registerOnBackInvokedCallback(
                    OnBackInvokedDispatcher.PRIORITY_DEFAULT, it,
                )
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        webView.saveState(outState)
    }

    override fun onOptionsItemSelected(item: MenuItem): Boolean {
        if (item.itemId == android.R.id.home) {
            cancel()
            return true
        }
        return super.onOptionsItemSelected(item)
    }

    @Deprecated("Used below Android 13; newer versions use OnBackInvokedCallback")
    override fun onBackPressed() {
        goBackOrCancel()
    }

    private fun goBackOrCancel() {
        if (webView.canGoBack()) webView.goBack() else cancel()
    }

    private fun cancel() {
        setResult(RESULT_CANCELED)
        finish()
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            backCallback?.let { onBackInvokedDispatcher.unregisterOnBackInvokedCallback(it) }
        }
        if (::webView.isInitialized) webView.destroy()
        super.onDestroy()
    }

    companion object {
        const val EXTRA_URL = "url"
        const val REDIRECT_SCHEME = "doorbell-companion"
    }
}
