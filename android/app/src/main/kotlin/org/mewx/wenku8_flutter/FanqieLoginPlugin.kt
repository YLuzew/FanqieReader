package org.mewx.wenku8_flutter

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebView
import android.webkit.WebViewClient
import android.text.InputType
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * 番茄登录：开一个 WebView 让用户在番茄自己的页面上登录，登完把
 * fanqienovel.com 的 cookie 串读回来。
 *
 * 为什么是这条：番茄的手机号登录带 bdturing 滑块，客户端自己跑不完；
 * 而 sessionid 是 HttpOnly 的，页面里的 JavaScript 读不到 —— 只有
 * android.webkit.CookieManager 能把 HttpOnly 一起拿出来。
 */
class FanqieLoginPlugin :
    FlutterPlugin,
    ActivityAware,
    PluginRegistry.ActivityResultListener {

    private var channel: MethodChannel? = null
    private var binding: ActivityPluginBinding? = null
    private var pending: MethodChannel.Result? = null

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(b.binaryMessenger, CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "login" -> startLogin(result)
                    "cookies" -> result.success(readCookies())
                    "logout" -> {
                        CookieManager.getInstance().removeAllCookies(null)
                        CookieManager.getInstance().flush()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onAttachedToActivity(b: ActivityPluginBinding) {
        binding = b
        b.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        binding?.removeActivityResultListener(this)
        binding = null
        pending?.error("DETACHED", "页面已关闭", null)
        pending = null
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onReattachedToActivityForConfigChanges(b: ActivityPluginBinding) = onAttachedToActivity(b)

    private fun startLogin(result: MethodChannel.Result) {
        val activity = binding?.activity
        if (activity == null) {
            result.error("NO_ACTIVITY", "登录需要在应用页面里发起", null)
            return
        }
        if (pending != null) {
            result.error("BUSY", "登录页已经开着了", null)
            return
        }
        pending = result
        try {
            activity.startActivityForResult(Intent(activity, FanqieLoginActivity::class.java), REQ)
        } catch (error: Throwable) {
            pending = null
            result.error("LAUNCH_FAILED", error.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ) return false
        val result = pending ?: return true
        pending = null
        if (resultCode == Activity.RESULT_OK) {
            result.success(data?.getStringExtra(FanqieLoginActivity.EXTRA_COOKIE) ?: readCookies())
        } else {
            result.success(null)
        }
        return true
    }

    /** 已经登过的话可以直接拿，不必再开一次页面。 */
    private fun readCookies(): String? {
        val manager = CookieManager.getInstance()
        manager.flush()
        return manager.getCookie(COOKIE_URL)
    }

    companion object {
        const val CHANNEL = "org.mewx.wenku8/fanqie_login"
        private const val REQ = 0x7A21
        const val COOKIE_URL = "https://fanqienovel.com"
    }
}

/**
 * 一个只干一件事的页面：把番茄首页装进 WebView。
 * 用户登完点右上角「完成」，这里把 cookie 递回去并关掉自己。
 */
class FanqieLoginActivity : Activity() {

    companion object {
        /** 回传给 Flutter 的 cookie 串。 */
        const val EXTRA_COOKIE = "org.mewx.wenku8/fanqie_cookie"

        /** 打开的就是番茄首页 —— 登录入口在那个页面的顶栏里。 */
        const val START_URL = "https://fanqienovel.com/"

        const val COOKIE_URL = "https://fanqienovel.com"
    }

    private lateinit var web: WebView
    private var handled = false

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // 之前这页被系统 ActionBar 压了一条黑色标题栏在头顶，番茄网页自己的
        // 登录按钮正好躲在它下面，点不到。这里去掉 ActionBar（见 manifest 的
        // theme），状态栏改浅色、图标反过来。
        window.statusBarColor = Color.WHITE
        window.navigationBarColor = Color.WHITE
        @Suppress("DEPRECATION")
        window.decorView.systemUiVisibility =
            window.decorView.systemUiVisibility or View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR

        val probe = WebView(this)
        web = probe
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance().setAcceptThirdPartyCookies(probe, true)

        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            userAgentString =
                "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 " +
                    "(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
            // 手表那类小屏设备上，番茄首页按默认比例渲染后登录按钮会被挤出
            // 可视区，点不到。三件事一起做：允许 WebView 自己缩放、
            // 让 viewport 跟屏幕宽度走、默认先缩到能看见整页。
            setSupportZoom(true)
            builtInZoomControls = true
            displayZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
        }
        // 手表屏幕哪怕按 device-width 渲染还是塞不下，先缩到 80% 让整页都在
        // 视野里，再用顶栏的 − / + 精调（手表一般没有双指缩放）。
        web.setInitialScale(80)
        // 用户登完番茄会跳一次页，sessionid 就是在这之后落进 CookieManager 的。
        // 与其让他去找「完成」，不如每次页面加载完自己探一眼。
        web.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                // 手表上那圈「已阅读并同意《用户协议》」的勾选圆点只有十几个
                // px，手指根本戳不中，于是「获取验证码」永远是灰的 —— 用户
                // 以为按钮坏了。这里直接把表单控件放大并给足点击区。
                view?.evaluateJavascript(TOUCH_ENLARGE_JS, null)
                if (!handled && readCookie().contains("sessionid=")) {
                    handled = true
                    view?.postDelayed({ finishWithCookie() }, 600)
                }
            }
        }
        web.loadUrl(START_URL)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            fitsSystemWindows = true
            setBackgroundColor(Color.WHITE)
        }

        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(14), dp(6), dp(8), dp(6))
            setBackgroundColor(Color.parseColor("#F7F7F7"))
        }
        bar.addView(
            TextView(this).apply {
                text = "没账号直接输手机号，验证后自动注册"
                textSize = 12f
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
                setTextColor(Color.parseColor("#666666"))
            },
            // 这里必须是 0 宽 + weight：给 MATCH_PARENT 的话它会先吃掉整行，
            // 后面的按钮全被挤到屏幕外，表现出来就是「+/- 点不动」。
            LinearLayout.LayoutParams(
                0,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { weight = 1f },
        )
        // 顶栏给两个缩放键：手表屏普遍不支持双指捏合，手指又粗，
        // 有个能点的按钮比什么都实在。
        bar.addView(
            Button(this).apply {
                text = "−"
                isAllCaps = false
                textSize = 13f
                minWidth = 0
                minimumWidth = 0
                minHeight = 0
                minimumHeight = 0
                setPadding(dp(10), dp(6), dp(10), dp(6))
                setOnClickListener {
                    val ok = web.zoomOut()
                    Toast.makeText(
                        this@FanqieLoginActivity,
                        if (ok) "缩小" else "已经最小",
                        Toast.LENGTH_SHORT,
                    ).show()
                }
            },
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(6) },
        )
        bar.addView(
            Button(this).apply {
                text = "+"
                isAllCaps = false
                textSize = 13f
                minWidth = 0
                minimumWidth = 0
                minHeight = 0
                minimumHeight = 0
                setPadding(dp(10), dp(6), dp(10), dp(6))
                setOnClickListener {
                    val ok = web.zoomIn()
                    Toast.makeText(
                        this@FanqieLoginActivity,
                        if (ok) "放大" else "已经最大",
                        Toast.LENGTH_SHORT,
                    ).show()
                }
            },
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(6) },
        )
        bar.addView(
            Button(this).apply {
                text = "完成"
                isAllCaps = false
                textSize = 13f
                minWidth = 0
                minimumWidth = 0
                minHeight = 0
                minimumHeight = 0
                setPadding(dp(16), dp(6), dp(16), dp(6))
                setOnClickListener { finishWithCookie() }
            },
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        root.addView(
            bar,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        // 手表上网页表单太小：原生做一份手机号/验证码输入，点按钮时用
        // evaluateJavascript 填进网页并触发网页自己的逻辑 —— 请求仍然从
        // 浏览器环境发出，cookie、ttwid、签名都由网页自己带，绕开了直接
        // 打 /passport/web/* 被拒（error 22 / 403）那条死路。
        val form = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setBackgroundColor(Color.parseColor("#FAFAFA"))
        }
        val mobileInput = EditText(this).apply {
            hint = "手机号"
            inputType = InputType.TYPE_CLASS_PHONE
            textSize = 15f
            setSingleLine(true)
        }
        val codeInput = EditText(this).apply {
            hint = "短信验证码"
            inputType = InputType.TYPE_CLASS_NUMBER
            textSize = 15f
            setSingleLine(true)
        }
        val formRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        formRow.addView(
            codeInput,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                weight = 1f
            },
        )
        formRow.addView(
            Button(this).apply {
                text = "获取验证码"
                isAllCaps = false
                textSize = 12f
                minWidth = 0
                minimumWidth = 0
                minHeight = 0
                minimumHeight = 0
                setPadding(dp(8), dp(6), dp(8), dp(6))
                setOnClickListener {
                    val mobile = mobileInput.text.toString().trim()
                    if (mobile.isEmpty()) {
                        Toast.makeText(
                            this@FanqieLoginActivity,
                            "先填手机号",
                            Toast.LENGTH_SHORT,
                        ).show()
                        return@setOnClickListener
                    }
                    web.evaluateJavascript(
                        JS_FILL_MOBILE.replace("__MOBILE__", mobile),
                    ) { result ->
                        Toast.makeText(
                            this@FanqieLoginActivity,
                            "填手机号：${'$'}result",
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                    web.evaluateJavascript(JS_CLICK_SEND) { result ->
                        Toast.makeText(
                            this@FanqieLoginActivity,
                            "发验证码：${'$'}result",
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                }
            },
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        form.addView(
            mobileInput,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        form.addView(
            formRow,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        form.addView(
            Button(this).apply {
                text = "登录 / 注册"
                isAllCaps = false
                textSize = 13f
                minWidth = 0
                minimumWidth = 0
                minHeight = 0
                minimumHeight = 0
                setPadding(dp(8), dp(6), dp(8), dp(6))
                setOnClickListener {
                    val code = codeInput.text.toString().trim()
                    if (code.isEmpty()) {
                        Toast.makeText(
                            this@FanqieLoginActivity,
                            "先填验证码",
                            Toast.LENGTH_SHORT,
                        ).show()
                        return@setOnClickListener
                    }
                    web.evaluateJavascript(
                        JS_FILL_CODE.replace("__CODE__", code),
                    ) { result ->
                        Toast.makeText(
                            this@FanqieLoginActivity,
                            "填验证码：${'$'}result",
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                    web.evaluateJavascript(JS_CLICK_LOGIN) { result ->
                        Toast.makeText(
                            this@FanqieLoginActivity,
                            "登录：${'$'}result",
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                }
            },
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        root.addView(
            form,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        val webParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            0,
        )
        webParams.weight = 1f
        root.addView(web, webParams)
        setContentView(root)
    }

    /** 让登录页的输入框/勾选框/按钮在手表上点得到。只改尺寸，不动逻辑。 */
    /** 把手机号填进网页输入框（React 受控组件要走 native setter）。 */
    private val JS_FILL_MOBILE = """
        (function () {
          var inputs = Array.prototype.slice.call(document.querySelectorAll('input'));
          var el = null;
          for (var i = 0; i < inputs.length; i++) {
            var p = inputs[i].placeholder || '';
            if (p.indexOf('手机号') >= 0) { el = inputs[i]; break; }
          }
          if (!el) {
            for (var j = 0; j < inputs.length; j++) {
              if (inputs[j].type === 'tel') { el = inputs[j]; break; }
            }
          }
          if (!el) return 'NO_INPUT';
          var setter = Object.getOwnPropertyDescriptor(
            window.HTMLInputElement.prototype, 'value'
          ).set;
          setter.call(el, '__MOBILE__');
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return 'FILL_OK';
        })()
    """.trimIndent()

    /** 勾上协议再点「获取验证码」—— 协议没勾按钮是灰的。 */
    private val JS_CLICK_SEND = """
        (function () {
          var cb = document.querySelector('input[type=checkbox]');
          if (cb && !cb.checked) { cb.click(); }
          var all = Array.prototype.slice.call(
            document.querySelectorAll('button, div, span, a')
          );
          var btn = null;
          for (var i = 0; i < all.length; i++) {
            var el = all[i];
            if (el.children.length > 0) continue;
            var t = (el.textContent || '').trim();
            if (t === '获取验证码') { btn = el; break; }
          }
          if (!btn) return 'NO_BTN';
          btn.click();
          return 'CLICKED';
        })()
    """.trimIndent()

    /** 把短信验证码填进网页的验证码输入框。 */
    private val JS_FILL_CODE = """
        (function () {
          var inputs = Array.prototype.slice.call(document.querySelectorAll('input'));
          var el = null;
          for (var i = 0; i < inputs.length; i++) {
            var p = inputs[i].placeholder || '';
            if (p.indexOf('验证码') >= 0) { el = inputs[i]; break; }
          }
          if (!el) return 'NO_CODE_INPUT';
          var setter = Object.getOwnPropertyDescriptor(
            window.HTMLInputElement.prototype, 'value'
          ).set;
          setter.call(el, '__CODE__');
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return 'FILL_OK';
        })()
    """.trimIndent()

    /** 点网页上的「登录 / 立即登录」。 */
    private val JS_CLICK_LOGIN = """
        (function () {
          var all = Array.prototype.slice.call(
            document.querySelectorAll('button, div, span, a')
          );
          var btn = null;
          for (var i = 0; i < all.length; i++) {
            var el = all[i];
            if (el.children.length > 0) continue;
            var t = (el.textContent || '').trim();
            if (t === '登录' || t === '立即登录' || t === '登录 / 注册') {
              btn = el; break;
            }
          }
          if (!btn) return 'NO_LOGIN_BTN';
          btn.click();
          return 'CLICKED';
        })()
    """.trimIndent()

    private val TOUCH_ENLARGE_JS =
        """
        (function () {
          if (document.getElementById('fq-touch-size')) return;
          var style = document.createElement('style');
          style.id = 'fq-touch-size';
          style.textContent = [
            'input[type=checkbox] { transform: scale(2.2); transform-origin: center; margin: 8px; }',
            'input, button, [role=button] { min-height: 44px !important; }',
            'input { font-size: 16px !important; }',
            'label, .protocol, [class*=protocol] { font-size: 15px !important; line-height: 1.6 !important; }',
            '[class*=getCode], [class*=get-code], [class*=send-code] { min-width: 96px !important; min-height: 44px !important; font-size: 15px !important; }',
          ].join('\n');
          document.head.appendChild(style);
        })();
        """.trimIndent()

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    private fun readCookie(): String =
        try {
            CookieManager.getInstance().getCookie(COOKIE_URL) ?: ""
        } catch (e: Throwable) {
            ""
        }

    private fun finishWithCookie() {
        CookieManager.getInstance().flush()
        setResult(RESULT_OK, Intent().putExtra(EXTRA_COOKIE, readCookie()))
        finish()
    }

    // 用户很自然就是按返回键回来 —— 以前这里只做网页后退，cookie 直接丢了，
    // 所以显示「登了还是没登录」。有会话就带回去。
    override fun onBackPressed() {
        if (readCookie().contains("sessionid=")) {
            finishWithCookie()
            return
        }
        if (::web.isInitialized && web.canGoBack()) {
            web.goBack()
            return
        }
        setResult(RESULT_CANCELED)
        finish()
    }

    override fun onDestroy() {
        if (::web.isInitialized) {
            web.stopLoading()
            web.destroy()
        }
        super.onDestroy()
    }
}
