package dev.omarchy.gliff

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.view.*
import android.widget.*
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : Activity(), SurfaceHolder.Callback {
    private lateinit var status: TextView
    private lateinit var surface: SurfaceView
    private lateinit var cursorOverlay: RemoteCursorOverlay
    private lateinit var desktopViewport: DesktopViewport
    private lateinit var voice: VoiceDictation
    private var innerDisplay = false
    private var reportedTabletop = false
    private var selectedOutput: String? = null
    private var activeOutput: String? = null
    private var activePrivate = false
    private var activeHost = ""
    private var activeUser = ""
    private var activePort = 22
    private var activeUseKey = false
    private var remoteDesktop: RemoteDesktopState? = null
    private val pendingActions = HashSet<Int>()
    private var textCompletion: ((Boolean,String?) -> Unit)? = null
    private var microphonePermission = false
    private var microphoneToken = 0L
    private var startVoiceWhenResumed = false
    private var voiceDraft = ""
    private val microphoneTimeout = Runnable { if(microphonePermission) { microphonePermission = false; stopSession("Microphone permission timed out") } }
    private val desktopRefresh = object : Runnable {
        override fun run() { if(foreground && state.ready(state.token())) { queryDesktop(); ui.postDelayed(this,5000) } }
    }
    private lateinit var display: FrameLayout
    private lateinit var destination: EditText
    private lateinit var advanced: LinearLayout
    private lateinit var advancedButton: Button
    private lateinit var host: EditText
    private lateinit var port: EditText
    private lateinit var user: EditText
    private lateinit var keyButton: Button
    private lateinit var useImportedKey: CheckBox
    /** Connection-form rows for the Display choice and Stream quality; rebuilt when either changes. */
    private lateinit var displayRow: FrameLayout
    private lateinit var qualityRow: FrameLayout
    private lateinit var manualFlex: CheckBox
    private lateinit var keyboardLayoutSetting: Button
    private lateinit var flexControls: LaptopControls
    private lateinit var foldObserver: FoldLayoutObserver
    private var tabletopHinge: android.graphics.Rect? = null
    private var desktopPane = android.graphics.Rect()
    private var flexPane = android.graphics.Rect()
    private var flexActive = false
    private var pointerGeometry: SessionState.Geometry? = null
    private var pointerKnown = false
    private var lastPointerCommandMs = 0L
    private var pointerX = 0.0
    private var pointerY = 0.0
    private lateinit var keys: ImportedKey
    private val ui = Handler(Looper.getMainLooper())
    private lateinit var connectionForm: ScrollView
    private lateinit var sessionLabel: TextView
    private lateinit var statusDot: TextView
    private lateinit var idleLabel: TextView
    private lateinit var idlePanel: LinearLayout
    private lateinit var idleHint: TextView
    private lateinit var idleAction: TextView
    private lateinit var topBar: LinearLayout
    private lateinit var livePill: TextView
    private lateinit var recentList: LinearLayout
    private lateinit var floatButtons: LinearLayout
    private var iconClass = ""
    private lateinit var diagnosticsLabel: TextView
    private lateinit var tray: LinearLayout
    private lateinit var trayButton: ImageButton
    private lateinit var fullscreenButton: ImageButton
    private var connectionDialog: android.app.AlertDialog? = null
    private var diagnosticsDialog: android.app.AlertDialog? = null
    private var fullscreen = false
    private var localTest = false
    private var activeSessionLabel = "Sigil"
    private var scrollY = 0f
    private var worker: Thread? = null
    private var running = AtomicBoolean(false)
    @Volatile private var handle = 0L
    /** Why the last attempt or session ended, shown on the idle screen until the next Connect. */
    private var lastFailure: String? = null
    /** Automatic reconnects made for the current Connect tap (a display that changed while waking). */
    private var autoReconnects = 0
    /** Hello capability box of the live session: the stream can never exceed it without reconnecting. */
    @Volatile private var sessionCeiling: StreamCeiling? = null
    /** Current request box: the session's, or smaller after a live switch to a lighter quality. */
    @Volatile private var streamCeiling: StreamCeiling? = null
    /** Phone-sized session: disconnect after its workspaces are back on a real monitor (or a timeout). */
    private var afterReturn: OneShot? = null
    private val state = SessionState()
    private val held = InputOwners { kind, code, down -> control(kind,c=code,d=down) }
    /** Host input-helper channel for controllers and relative mouse; told-once notice per session. */
    private val passthrough = InputPassthrough({ if (state.ready(state.token())) handle else 0L },
        unavailable = { text -> if (foreground) Toast.makeText(this,text,Toast.LENGTH_LONG).show() })
    private lateinit var controllers: ControllerInput
    /** Game mouse: pointer captured, relative motion instead of absolute positions. Off at session end. */
    private var gameMouse = false
    private val relative = RelativeAccumulator()
    /** Last hardware mouse button state; buttons are diffed so any delivery order works. */
    private var mouseButtons = 0
    private var wheelAxes = 0
    private var touchpadScrollY = 0f
    private var touchpadScrollX = 0f
    private var capturedX = Float.NaN
    private var capturedY = Float.NaN
    private lateinit var gameMouseButton: ImageButton
    /** Desktop audio: the host's default-sink monitor played here (desktop speakers keep playing).
     * The preference persists (default off); the rest is this session's state. Main thread only. */
    private val audioPlayer by lazy { AudioPlayer(this,ui) { focus -> audioEnded(focus) } }
    /** Last event 16 state for this session, or -1. */
    private var audioState = -1
    /** Why audio is not playing although it is on (host or phone reason), shown in the menu. */
    private var audioReason = ""
    /** The session handle for which setAudio(true) was accepted, and the run it returned: event 16
     * statuses of any other run are stale (an earlier start) and ignored. */
    private var audioSession = 0L
    private var audioRun = 0L
    /** The session whose desktop reported audio as unavailable (a missing dependency): not relaunched
     * on resume and not re-announced; turning the preference off and on tries again. */
    private var audioUnavailable = 0L
    private var pillNotice: String? = null
    private var pillNoticeUntil = 0L
    /** A wheel has no lift-off; end the scroll once the notches stop. */
    private val wheelStop = Runnable {
        if (wheelAxes and 1 != 0) control(5,c=0,d=1)
        if (wheelAxes and 2 != 0) control(5,c=1,d=1)
        wheelAxes = 0
    }
    private lateinit var cover: View
    private var gestureLeft = false
    private var scrolling = false
    @Volatile private var foreground = false
    private var trustDialog: android.app.AlertDialog? = null
    private var approvalDialog: android.app.AlertDialog? = null
    @Volatile private var approvalBrowserToken = 0L
    @Volatile private var approvalExcursion = false
    @Volatile private var approvalDeadline = 0L
    private var approvalUrl: String? = null
    private val approvalTimeout = Runnable {
        if (approvalBrowserToken != 0L && state.current(approvalBrowserToken)) stopSession("Tailscale approval timed out")
    }
    private var importThread: Thread? = null
    private var importSignal: android.os.CancellationSignal? = null
    private val importSerial = java.util.concurrent.atomic.AtomicInteger()
    private val importStream = java.util.concurrent.atomic.AtomicReference<java.io.InputStream?>()
    private val surfaceVersion = java.util.concurrent.atomic.AtomicInteger()
    private val backgroundTimeout = Runnable { if(!foreground && !(approvalExcursion && state.current(approvalBrowserToken) && !state.ready(approvalBrowserToken)) && !microphonePermission) stopSession("Disconnected while app is in background") }
    private val resize = Runnable { releaseAll(); sendResize(display.width,desktopHeight()) }
    private fun post(token: Long, action: () -> Unit) { ui.post { if (state.token() == token && !isDestroyed) action() } }
    private fun message(text: String, token: Long = state.token()) { post(token) {
        android.util.Log.i("GliffSession",text); status.text = text; status.visibility = View.VISIBLE; refreshChrome()
        if (text.startsWith("LOCAL DECODER TEST PASSED") || text.startsWith("LOCAL DECODER TEST FAILED")) {
            if (foreground) diagnosticsDialog = android.app.AlertDialog.Builder(this).setTitle("Local decoder test").setMessage(text)
                .setPositiveButton("Done") { _, _ -> if (localTest && running.get()) stopSession("Local decoder test finished") }
                .apply { if (text.startsWith("LOCAL DECODER TEST PASSED")) setNegativeButton("Keep picture",null) }
                .show().also { DeckUi.style(it) }
        } else if (connectionDialog?.isShowing != true && foreground && text != "Connected" && text != "Disconnected" &&
            !text.startsWith("Connecting") && !text.startsWith("LOCAL DECODER TEST")) {
            Toast.makeText(this,text,Toast.LENGTH_LONG).show()
        }
    } }
    private fun releaseAll() {
        if (::flexControls.isInitialized) flexControls.resetInputs()
        mouseButtons = 0; relative.reset(); ui.removeCallbacks(wheelStop); wheelAxes = 0; capturedX = Float.NaN
        control(5,c=0,d=1); control(5,c=1,d=1)
        held.clear(); gestureLeft = false; scrolling = false; control(8) }
    private fun dp(value: Int) = (value*resources.displayMetrics.density).toInt()
    private fun rounded(color: Int, radius: Int = 8) = android.graphics.drawable.GradientDrawable().apply {
        setColor(color); cornerRadius = dp(radius).toFloat()
    }
    private fun pressable(color: Int, radius: Int) = android.graphics.drawable.RippleDrawable(
        android.content.res.ColorStateList.valueOf(0x30ffffff),rounded(color,radius),rounded(android.graphics.Color.WHITE,radius))
    private fun medium() = android.graphics.Typeface.create("sans-serif-medium",android.graphics.Typeface.NORMAL)
    private fun quietButton(label: String, action: () -> Unit) = Button(this).apply {
        text = label; isAllCaps = false; setSingleLine(true); textSize = 13f; typeface = medium()
        setTextColor(0xffe2e2e8.toInt()); minimumWidth = 0; minWidth = 0; minimumHeight = 0; minHeight = 0
        stateListAnimator = null; elevation = 0f
        // Inset the fill so adjacent controls keep a visible gap inside their 48dp touch targets.
        background = android.graphics.drawable.InsetDrawable(pressable(0xff232327.toInt(),12),dp(3),dp(4),dp(3),dp(4))
        setPadding(dp(12),0,dp(12),0); setOnClickListener { action() }
    }
    private fun chromeButton(icon: String, description: String, action: () -> Unit) = ImageButton(this).apply {
        setImageDrawable(DeckIcon(icon,resources.displayMetrics.density,0xffc4c4cc.toInt()))
        contentDescription = description; tooltipText = description; background = android.graphics.drawable.RippleDrawable(
            android.content.res.ColorStateList.valueOf(0x33ffffff),null,null)
        setOnClickListener { action() }
    }
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.statusBarColor = 0xff000000.toInt(); window.navigationBarColor = 0xff000000.toInt()
        keys = ImportedKey(this)
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; background = rootFill }
        root.setOnApplyWindowInsetsListener { view, insets ->
            val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            view.setPadding(bars.left,bars.top,bars.right,bars.bottom); insets
        }
        val top = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL; setPadding(dp(8),0,dp(2),0); setBackgroundColor(0xff000000.toInt()) }
        topBar = top
        val chip = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL; setPadding(dp(14),0,dp(14),0)
            background = pressable(0xff18181b.toInt(),14); isClickable = true; isFocusable = true
            contentDescription = "Current session and connection setup"
            setOnClickListener { showConnection() }
        }
        sessionLabel = TextView(this).apply {
            textSize = 14f; setTextColor(0xffe6e6ea.toInt()); typeface = medium()
            isSingleLine = true; ellipsize = android.text.TextUtils.TruncateAt.END
        }
        statusDot = TextView(this).apply { text = "●"; textSize = 10f; setPadding(0,0,dp(10),0) }
        chip.addView(statusDot); chip.addView(sessionLabel,LinearLayout.LayoutParams(0,-2,1f))
        top.addView(chip,LinearLayout.LayoutParams(0,dp(40),1f).apply { rightMargin = dp(4) })
        trayButton = chromeButton("settings","Show controls") { toggleTray() }
        top.addView(trayButton,LinearLayout.LayoutParams(dp(48),dp(48)))
        fullscreenButton = chromeButton("fullscreen","Enter fullscreen") { toggleFullscreen() }
        top.addView(fullscreenButton,LinearLayout.LayoutParams(dp(48),dp(48)))
        root.addView(top,LinearLayout.LayoutParams(-1,dp(52)))

        status = TextView(this).apply { textSize = 13f; setTextColor(0xffaaaaaa.toInt()); setPadding(0,dp(16),0,dp(12)); text = if (NativeCore.available) "Disconnected" else "Native core unavailable" }
        val form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(20),dp(4),dp(20),dp(8)) }
        fun field(label: String, value: String = "", placeholder: String = "", parent: LinearLayout = form): EditText {
            val input = EditText(this).apply {
                hint = placeholder; setText(value); isSingleLine = true; id = View.generateViewId()
                setTextColor(0xffeeeeee.toInt()); setHintTextColor(0xff777777.toInt()); textSize = 15f
                inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
                minimumHeight = dp(48); background = rounded(0xff232327.toInt(),12); setPadding(dp(14),0,dp(14),0)
            }
            parent.addView(TextView(this).apply { text = label; textSize = 12f; setTextColor(0xff9a9aa4.toInt()); labelFor = input.id; setPadding(dp(2),dp(12),0,dp(6)) })
            parent.addView(input); return input
        }
        val prefs = getSharedPreferences("connection", MODE_PRIVATE)
        host = EditText(this).apply { setText(prefs.getString("host","")) }
        user = EditText(this).apply { setText(prefs.getString("user","")) }
        val savedDestination = if (host.text.isNotEmpty() && user.text.isNotEmpty()) "${user.text}@${host.text}" else ""
        destination = field("Destination",savedDestination,"user@host")
        recentList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        form.addView(recentList)
        // The one Display choice, visible without opening Advanced: mirror (fit or fill) or a phone-sized screen.
        displayRow = FrameLayout(this); form.addView(displayRow,LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(6) })
        refreshDisplayRow()
        advanced = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; visibility = View.GONE }
        advancedButton = quietButton("Advanced") { setAdvanced(advanced.visibility != View.VISIBLE) }
        form.addView(advancedButton,LinearLayout.LayoutParams(-1,dp(48)))
        form.addView(advanced)
        qualityRow = FrameLayout(this); advanced.addView(qualityRow,LinearLayout.LayoutParams(-1,-2))
        refreshQualityRow()
        manualFlex = CheckBox(this).apply {
            text = "Manual Flex layout"; textSize = 13f; setTextColor(0xffcccccc.toInt()); minHeight = dp(48)
            isChecked = false
            setOnCheckedChangeListener { _, _ -> updateFlexLayout() }
        }
        advanced.addView(manualFlex,LinearLayout.LayoutParams(-1,dp(48)))
        advanced.addView(TextView(this).apply {
            text = "Manual split when tabletop posture is not reported."; textSize = 12f; setTextColor(0xff999999.toInt())
        })
        keyboardLayoutSetting = quietButton("Keyboard: " + if (getSharedPreferences("controls",MODE_PRIVATE).getBoolean("split_keyboard",true)) "Split" else "Standard") {
            flexControls.showKeyboardSettings(keyboardLayoutSetting)
        }
        advanced.addView(keyboardLayoutSetting,LinearLayout.LayoutParams(-1,dp(48)))
        port = field("SSH port",prefs.getString("port","22")!!,parent=advanced).apply { inputType = InputType.TYPE_CLASS_NUMBER }
        useImportedKey = CheckBox(this).apply {
            text = "Use imported SSH key (optional)"; textSize = 13f; setTextColor(0xffcccccc.toInt())
            isChecked = prefs.getBoolean("use_imported_key",false); minHeight = dp(48)
        }
        advanced.addView(useImportedKey,LinearLayout.LayoutParams(-1,dp(48)))
        keyButton = quietButton(if (keys.exists) "Replace imported key" else "Import private key") {
            if (importThread?.isAlive == true) message("Previous key import is still finishing")
            else { connectionDialog?.dismiss(); startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply { type = "*/*"; addCategory(Intent.CATEGORY_OPENABLE) },10) }
        }
        advanced.addView(keyButton,LinearLayout.LayoutParams(-1,dp(48)).apply { topMargin = dp(12) })
        advanced.addView(TextView(this).apply {
            text = "Tailscale SSH does not need a private key. Enable an imported key only for a server that requires it. Imported unencrypted OpenSSH/PEM keys are stored encrypted. Host identity is remembered after your first approval."
            textSize = 12f; setTextColor(0xff999999.toInt()); setPadding(0,dp(12),0,0)
        })
        advanced.addView(quietButton("Diagnostics") { connectionDialog?.dismiss(); showDiagnostics() },LinearLayout.LayoutParams(-1,dp(48)))
        status.visibility = if (NativeCore.available) View.GONE else View.VISIBLE
        form.addView(status)
        connectionForm = ScrollView(this).apply { addView(form); isFillViewport = false }

        surface = SurfaceView(this).apply { isFocusableInTouchMode = true; holder.addCallback(this@MainActivity) }
        cursorOverlay = RemoteCursorOverlay(this)
        desktopViewport = DesktopViewport(this,surface,cursorOverlay,{ viewportReady() },{ x,y -> remoteTap(x,y) },{ releaseAll() },{ direction -> performRemote(if(direction > 0) 4 else 3,"") },{ event -> hardwareMouse(event) },
            secondary = { x,y -> remoteTap(x,y,273) }, scroll = { x,y,orientation,value,stop -> remoteScroll(x,y,orientation,value,stop) })
        surface.setOnCapturedPointerListener { _, event -> capturedPointer(event) }
        display = FrameLayout(this).apply {
            setBackgroundColor(android.graphics.Color.BLACK)
            addView(desktopViewport,FrameLayout.LayoutParams(-1,-1))
            cover = View(this@MainActivity).apply { setBackgroundColor(android.graphics.Color.BLACK) }
            addView(cover,FrameLayout.LayoutParams(-1,-1))
            idleLabel = TextView(this@MainActivity).apply { text = "Not connected"; textSize = 17f; gravity = Gravity.CENTER; setTextColor(0xffe6e6ea.toInt()); typeface = medium() }
            idleHint = TextView(this@MainActivity).apply { text = "Mirror and control your desktop over SSH"; textSize = 13f; gravity = Gravity.CENTER; setTextColor(0xff8a8a94.toInt()) }
            idleAction = TextView(this@MainActivity).apply {
                textSize = 14f; gravity = Gravity.CENTER; typeface = medium(); setPadding(dp(26),0,dp(26),0)
                isClickable = true; isFocusable = true
                setOnClickListener { if (running.get()) stopSession("Connection cancelled") else showConnection() }
            }
            idlePanel = LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER; setPadding(dp(24),0,dp(24),0)
                addView(ImageView(this@MainActivity).apply { setImageDrawable(DeckIcon("sigil",resources.displayMetrics.density,0xff2fc6c8.toInt())); importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO },LinearLayout.LayoutParams(dp(40),dp(40)).apply { bottomMargin = dp(10) })
                addView(idleLabel,LinearLayout.LayoutParams(-2,-2))
                addView(idleHint,LinearLayout.LayoutParams(-2,-2).apply { topMargin = dp(4) })
                addView(idleAction,LinearLayout.LayoutParams(-2,dp(44)).apply { topMargin = dp(16) })
            }
            addView(idlePanel,FrameLayout.LayoutParams(-1,-1))
            diagnosticsLabel = TextView(this@MainActivity).apply {
                text = "LOCAL DECODER TEST · NO NETWORK"; textSize = 11f; setTextColor(0xffd7b873.toInt())
                setPadding(dp(12),dp(8),dp(12),dp(8)); visibility = View.GONE
            }
            addView(diagnosticsLabel,FrameLayout.LayoutParams(-2,-2,Gravity.TOP or Gravity.CENTER_HORIZONTAL))
            livePill = TextView(this@MainActivity).apply {
                textSize = 11.5f; setTextColor(0xfff1f1f3.toInt()); typeface = medium(); gravity = Gravity.CENTER_VERTICAL; isSingleLine = true
                setPadding(dp(10),0,dp(12),0); compoundDrawablePadding = dp(7); visibility = View.GONE
                background = pressable(0xb3101012.toInt(),14); isClickable = true; contentDescription = "Session status and connection"
                setCompoundDrawablesRelative(android.graphics.drawable.GradientDrawable().apply { shape = android.graphics.drawable.GradientDrawable.OVAL; setColor(0xff2fc6c8.toInt()); setBounds(0,0,dp(7),dp(7)) },null,null,null)
                setOnClickListener { showConnection() }
            }
            addView(livePill,FrameLayout.LayoutParams(-2,dp(28),Gravity.TOP or Gravity.END).apply { setMargins(0,dp(8),dp(10),0) })
            // Over a flat, full-screen desktop: dictation and the keyboard deck are one tap away.
            fun floating(icon: String,description: String,fill: Int,tint: Int,action: () -> Unit) = ImageButton(this@MainActivity).apply {
                setImageDrawable(DeckIcon(icon,resources.displayMetrics.density,tint)); contentDescription = description; tooltipText = description
                background = pressable(fill,24); setOnClickListener { performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); action() }
            }
            floatButtons = LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL; visibility = View.GONE
                addView(floating("mic","Start dictation",0xe62fc6c8.toInt(),0xff04292a.toInt()) { manualFlex.isChecked = true; ui.post { if (flexActive) flexControls.startDictation() } },LinearLayout.LayoutParams(dp(48),dp(48)).apply { bottomMargin = dp(10) })
                addView(floating("keyboard","Show keyboard and trackpad",0xb3101012.toInt(),0xfff1f1f3.toInt()) { manualFlex.isChecked = true },LinearLayout.LayoutParams(dp(48),dp(48)))
                // While the mouse is captured this is the visible way out over a flat desktop.
                gameMouseButton = floating("mouse","Turn off game mouse",0xe62fc6c8.toInt(),0xff04292a.toInt()) { setGameMouse(false) }.apply { visibility = View.GONE }
                addView(gameMouseButton,LinearLayout.LayoutParams(dp(48),dp(48)).apply { topMargin = dp(10) })
            }
            addView(floatButtons,FrameLayout.LayoutParams(-2,-2,Gravity.END or Gravity.CENTER_VERTICAL).apply { rightMargin = dp(10) })
            addOnLayoutChangeListener { _, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
                if (right-left != oldRight-oldLeft || bottom-top != oldBottom-oldTop) {
                    updateFlexLayout(); state.displayed()?.let { fitSurface(it) }
                    ui.removeCallbacks(resize); ui.postDelayed(resize,200)
                }
            }
        }
        tray = LinearLayout(this).apply {
            // ViewGroup dispatch still offers events to child controls first. Clickability makes
            // unhandled padding/gap events stop here instead of reaching the SurfaceView below.
            isClickable = true
            orientation = LinearLayout.VERTICAL; setPadding(dp(8),dp(6),dp(8),dp(6)); visibility = View.GONE
            background = android.graphics.drawable.GradientDrawable().apply { setColor(0xf20e0e10.toInt()); cornerRadius = dp(20).toFloat(); setStroke(maxOf(1,dp(1)/2),0x26ffffff) } }
        val shortcuts = LinearLayout(this)
        for ((label,code) in shortcutKeys) {
            shortcuts.addView(quietButton(label) {
                if (state.ready(state.token())) {
                    val kind = if (code == 273) 4 else 2
                    held.set(kind,code,"accessibility:$code",true); held.set(kind,code,"accessibility:$code",false)
                }
            }.apply {
                contentDescription = if (code == 273) "Right mouse button" else label
                setOnTouchListener { _, event ->
                    if (state.ready(state.token())) {
                        val kind = if (code == 273) 4 else 2
                        if (event.actionMasked == MotionEvent.ACTION_DOWN) held.set(kind,code,"screen:$code",true)
                        if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) held.set(kind,code,"screen:$code",false)
                    }
                    true
                }
            },LinearLayout.LayoutParams(dp(64),dp(48)))
        }
        tray.addView(HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(shortcuts) },LinearLayout.LayoutParams(-1,dp(48)))
        val actions = LinearLayout(this)
        actions.addView(quietButton("Send text") { sendText() },LinearLayout.LayoutParams(0,dp(48),1f))
        actions.addView(quietButton("Get text") {
            if (!state.ready(state.token())) message("Wait for Connected before requesting text")
            else if (!NativeCore.requestClipboard(handle)) stopSession("Clipboard request rejected")
        },LinearLayout.LayoutParams(0,dp(48),1f))
        actions.addView(quietButton("Disconnect") { userDisconnect() },LinearLayout.LayoutParams(0,dp(48),1f))
        tray.addView(actions)
        display.addView(tray,FrameLayout.LayoutParams(-1,-2,Gravity.BOTTOM).apply { setMargins(dp(8),0,dp(8),dp(8)) })
        flexControls = LaptopControls(this,
            ready = { flexActive && inputReady() },
            move = { dx,dy,width -> relativeMotion(dx,dy,width) },
            button = { code,down,owner -> if (inputReady()) held.set(4,code,owner,down) },
            axis = { orientation,value,stop -> control(5,value,c=orientation,d=if (stop) 1 else 0) },
            key = { code,down,owner -> if (inputReady()) held.set(2,code,owner,down) },
            release = { releaseAll() }, text = { systemTextInput() },
            layoutChanged = { split -> keyboardLayoutSetting.text = "Keyboard: " + if (split) "Split" else "Standard" },
            remote = { kind,identity -> performRemote(kind,identity) }, refresh = { queryDesktop() },
            displays = { selectDisplay() }, connection = { showConnection() },
            startVoice = { seed -> beginDictation(seed) }, cancelVoice = { if(::voice.isInitialized) voice.cancel() },
            viewport = { factor,dx,dy -> desktopViewport.transform(factor,dx,dy) }, notice = { text -> message(text) },
            disconnect = { userDisconnect() }, fullscreen = { toggleFullscreen() },
            appearance = { refreshSystemBars() }, zoom = { desktopViewport.toggleZoom() }, hide = { manualFlex.isChecked = false },
            gameMouse = { gameMouse }, toggleGameMouse = { setGameMouse(!gameMouse) },
            desktopAudio = { desktopAudioPreferred() }, desktopAudioDetail = { audioDetail() },
            toggleDesktopAudio = { setDesktopAudio(!desktopAudioPreferred()) },
            displayDetail = { displayMode().title }, chooseDisplay = { chooseDisplayMode() },
            qualityDetail = { streamQuality().title }, chooseQuality = { chooseStreamQuality() },
            phoneScreen = { phoneOutput() }
        ).apply { visibility = View.GONE }
        display.addView(flexControls,FrameLayout.LayoutParams(-1,0))
        root.addView(display,LinearLayout.LayoutParams(-1,0,1f))
        voice = VoiceDictation(this) { text,listening,error -> voiceDraft = text; flexControls.onVoiceResult(text,listening,error) }
        controllers = ControllerInput(this,ui,passthrough,live = { state.ready(state.token()) },
            forward = { foreground && state.ready(state.token()) && handle != 0L },
            // Same rule as the physical keyboard: a focused local text field keeps its input. Dialogs
            // and other windows take window focus.
            local = { !hasWindowFocus() || currentFocus is EditText }, notice = { text -> briefNotice(text) })
        controllers.start()
        // Focus moving to a local text field ends any held controller input on the host.
        root.viewTreeObserver.addOnGlobalFocusChangeListener { _, now -> if (now is EditText) controllers.releaseAll() }
        foldObserver = FoldLayoutObserver(this) { posture -> tabletopHinge = posture.horizontalBounds; innerDisplay = posture.inner; reportedTabletop = posture.tabletop; updateFlexLayout() }
        applyViewMode()
        setContentView(root); root.requestApplyInsets(); refreshChrome()
    }
    private val rootFill = android.graphics.drawable.ColorDrawable(0xff000000.toInt())
    private fun refreshSystemBars() = Unit
    private var liveMetrics: StreamDiagnostics? = null
    private var liveFrames = 0L
    private var liveStamp = 0L
    private var liveTicking = false
    /** Once a second, refresh the frame rate shown in the pill over a live desktop. */
    private val liveTick = object : Runnable {
        override fun run() {
            liveTicking = false
            if (!::livePill.isInitialized || livePill.visibility != View.VISIBLE || isDestroyed) return
            val now = android.os.SystemClock.elapsedRealtime(); val frames = liveMetrics?.renderedCount() ?: 0L
            val fps = if (liveStamp == 0L || now <= liveStamp) 0 else ((frames-liveFrames)*1000/(now-liveStamp)).toInt().coerceAtLeast(0)
            liveFrames = frames; liveStamp = now
            // A still desktop sends no frames; show the rate only while something is moving.
            livePill.text = pillText(if (fps > 0) "$activeSessionLabel  ·  $fps fps" else activeSessionLabel)
            liveTicking = true; ui.postDelayed(this,1000)
        }
    }
    /** Live pill text: a brief notice while one is showing, and a standing game mouse marker. */
    private fun pillText(base: String): String {
        val notice = pillNotice?.takeIf { android.os.SystemClock.elapsedRealtime() < pillNoticeUntil }
        if (notice == null) pillNotice = null
        if (notice != null) return notice
        val audio = audioState == AudioStatus.STREAMING && audioSession != 0L
        return base + (if (gameMouse) "  ·  game mouse" else "") + (if (audio) "  ·  audio" else "")
    }
    /** Short, unobtrusive notice: in the live pill when it is showing, otherwise a short toast. */
    private fun briefNotice(text: String) {
        if (!foreground) return
        if (::livePill.isInitialized && livePill.visibility == View.VISIBLE) {
            pillNotice = text; pillNoticeUntil = android.os.SystemClock.elapsedRealtime()+3000; livePill.text = text
        } else Toast.makeText(this,text,Toast.LENGTH_SHORT).show()
    }
    private fun refreshChrome() {
        if (!::sessionLabel.isInitialized) return
        val ready = state.ready(state.token()) && handle != 0L
        val name = host.text.toString().trim(); val username = user.text.toString().trim()
        sessionLabel.text = if (localTest && running.get()) "Local diagnostics" else if (running.get()) activeSessionLabel else if (name.isEmpty()) "Sigil" else if (username.isEmpty()) name else "$username@$name"
        val connecting = running.get() && !localTest
        statusDot.setTextColor(if (ready) 0xff2fc6c8.toInt() else if (connecting) 0xffe0b25a.toInt() else 0xff5c5c66.toInt())
        statusDot.contentDescription = if (ready) "Connected" else "Not connected"
        // Retry detail ("waiting for host or network (attempt 3)") reads as a subtitle, not a headline.
        val progress = status.text.toString().takeIf { !ready && it.startsWith("Connecting") }?.removePrefix("Connecting…")?.removePrefix("Connecting...")?.trim().orEmpty()
        idleLabel.text = if (connecting) { if (ready) "Waiting for desktop…" else "Connecting…" } else "Not connected"
        idleHint.text = if (!connecting) lastFailure ?: "Mirror and control your desktop over SSH" else if (progress.isEmpty()) activeSessionLabel else "$activeSessionLabel · $progress"
        idleAction.text = if (connecting) "Cancel" else "Connect"
        idleAction.setTextColor(if (connecting) 0xffe2e2e8.toInt() else 0xff04292a.toInt())
        idleAction.background = pressable(if (connecting) 0xff232327.toInt() else 0xff2fc6c8.toInt(),22)
        // Cancel stays reachable while a connected session waits for its first picture.
        idleAction.visibility = View.VISIBLE
        idlePanel.visibility = if (cover.visibility == View.VISIBLE && !localTest) View.VISIBLE else View.GONE
        // With the control deck open, a live session takes the whole upper pane. Connection,
        // fullscreen and disconnect stay reachable from the deck's settings button. Keyed on
        // session readiness, not the transition cover, so a resize cannot toggle it repeatedly.
        val immersive = ready && !localTest
        topBar.visibility = if (immersive) View.GONE else View.VISIBLE
        livePill.visibility = if (immersive && cover.visibility != View.VISIBLE) View.VISIBLE else View.GONE
        floatButtons.visibility = if (immersive && !flexActive && cover.visibility != View.VISIBLE) View.VISIBLE else View.GONE
        if (livePill.visibility == View.VISIBLE && !liveTicking) { liveStamp = 0L; livePill.text = pillText(activeSessionLabel); liveTicking = true; ui.postDelayed(liveTick,1000) }
        if (::gameMouseButton.isInitialized) gameMouseButton.visibility = if (gameMouse && floatButtons.visibility == View.VISIBLE) View.VISIBLE else View.GONE
        diagnosticsLabel.visibility = if (localTest && running.get()) View.VISIBLE else View.GONE
        refreshSetupState()
    }
    private fun refreshSetupState(target: android.app.AlertDialog? = connectionDialog) {
        val dialog = target ?: return
        if (!dialog.isShowing) return
        // Session-active state updates immediately on stop. Connect keeps its separate worker
        // shutdown guard, so a still-finishing worker cannot be replaced by an early tap.
        val busy = running.get()
        dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE)?.isEnabled = !busy
        dialog.getButton(android.app.AlertDialog.BUTTON_NEUTRAL)?.visibility = if (busy) View.VISIBLE else View.GONE
        for (input in listOf(destination,port)) input.isEnabled = !busy
        keyButton.isEnabled = !busy
        useImportedKey.isEnabled = !busy
        manualFlex.isEnabled = true
    }
    private data class Recent(val user: String,val host: String,val port: Int,val key: Boolean)
    /** Desktops that have connected successfully, most recent first. Host trust is stored separately. */
    private fun recents(): List<Recent> = runCatching {
        val saved = org.json.JSONArray(getSharedPreferences("connection",MODE_PRIVATE).getString("recent","[]"))
        (0 until minOf(saved.length(),12)).mapNotNull { index ->
            val entry = saved.optJSONObject(index) ?: return@mapNotNull null
            val user = entry.optString("user"); val host = entry.optString("host"); val number = entry.optInt("port",22)
            if (ConnectionDestination.parse("$user@$host") != null && number in 1..65535) Recent(user,host,number,entry.optBoolean("key")) else null
        }
    }.getOrDefault(emptyList())
    private fun saveRecents(list: List<Recent>) {
        val saved = org.json.JSONArray()
        list.take(8).forEach { saved.put(org.json.JSONObject().put("user",it.user).put("host",it.host).put("port",it.port).put("key",it.key)) }
        getSharedPreferences("connection",MODE_PRIVATE).edit().putString("recent",saved.toString()).apply()
    }
    private fun rememberConnection(user: String,host: String,number: Int,key: Boolean) =
        saveRecents(listOf(Recent(user,host,number,key))+recents().filterNot { it.user == user && it.host == host && it.port == number })
    private fun refreshRecents() {
        recentList.removeAllViews()
        val list = recents(); if (list.isEmpty()) return
        recentList.addView(DeckUi.section(this,"Recent").apply { setPadding(dp(2),dp(14),0,dp(4)) })
        list.forEach { recent ->
            val detail = listOfNotNull(if (recent.port != 22) "port ${recent.port}" else null,if (recent.key) "SSH key" else null).joinToString(" · ")
            val line = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
            line.addView(DeckUi.row(this,DeckUi.Item("${recent.user}@${recent.host}","display",detail = detail) {}) {
                if (running.get()) message("Disconnect before switching desktops")
                else { destination.setText("${recent.user}@${recent.host}"); port.setText(recent.port.toString()); useImportedKey.isChecked = recent.key; selectedOutput = null; connect() }
            },LinearLayout.LayoutParams(0,dp(if (detail.isEmpty()) 46 else 54),1f))
            line.addView(ImageButton(this).apply {
                setImageDrawable(DeckIcon("close",resources.displayMetrics.density,0xff8a8a94.toInt())); contentDescription = "Forget ${recent.user}@${recent.host}"
                background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x33ffffff),null,null)
                setOnClickListener { saveRecents(recents().filterNot { it == recent }); refreshRecents() }
            },LinearLayout.LayoutParams(dp(44),dp(44)))
            recentList.addView(line)
        }
    }
    private fun showConnection() {
        if (connectionDialog?.isShowing == true) return
        (connectionForm.parent as? android.view.ViewGroup)?.removeView(connectionForm)
        connectionForm.visibility = View.VISIBLE
        advanced.visibility = View.GONE; advancedButton.text = "Advanced"
        if (status.text.startsWith("LOCAL DECODER TEST")) status.visibility = View.GONE
        refreshRecents()
        connectionDialog = android.app.AlertDialog.Builder(this).setTitle("Connections").setView(connectionForm)
            .setNegativeButton("Close",null).setNeutralButton("Disconnect") { _, _ -> userDisconnect() }.setPositiveButton("Connect",null).create().also { dialog ->
                dialog.setOnShowListener {
                    dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE).setOnClickListener { connect() }
                    refreshSetupState(dialog)
                    DeckUi.style(dialog)
                    dialog.window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
                    resizeConnectionDialog()
                    dialog.window?.setLayout(minOf(dp(480),resources.displayMetrics.widthPixels-dp(24)),WindowManager.LayoutParams.WRAP_CONTENT)
                }
                dialog.show()
            }
    }
    private fun setAdvanced(show: Boolean) {
        advanced.visibility = if (show) View.VISIBLE else View.GONE
        advancedButton.text = if (show) "Hide advanced" else "Advanced"
        resizeConnectionDialog()
    }
    private fun resizeConnectionDialog() {
        if (connectionForm.parent == null) return
        connectionForm.layoutParams = connectionForm.layoutParams.apply {
            height = if (advanced.visibility == View.VISIBLE) minOf(dp(520),(resources.displayMetrics.heightPixels*0.58).toInt()) else WindowManager.LayoutParams.WRAP_CONTENT
        }
    }
    private fun showDiagnostics() {
        diagnosticsDialog = android.app.AlertDialog.Builder(this).setTitle("Diagnostics")
            .setMessage("Local decoder test uses synthetic video. It does not connect to a host.\n\nPhysical keyboard: US layout. Controllers and game mouse use the host input helper when it is available. Text transfer: explicit clipboard offer.\n\nStream ceiling (${streamQuality().title}): ${runCatching { StreamCeilings.select(AvcDecoder.limits(),streamQuality()).toString() }.getOrElse { "unavailable" }}${sessionCeiling?.let { "\nThis or last session: $it" } ?: ""}\n\nLast status: ${status.text}")
            .setNegativeButton("Close",null).setPositiveButton("Local decoder test (no network)") { _, _ -> localDecoderTest() }.show().also { DeckUi.style(it) }
    }
    private fun toggleTray() {
        if (tray.visibility == View.VISIBLE) for ((_,code) in shortcutKeys) {
            held.set(if (code == 273) 4 else 2,code,"screen:$code",false)
        }
        tray.visibility = if (tray.visibility == View.VISIBLE) View.GONE else View.VISIBLE
        trayButton.contentDescription = if (tray.visibility == View.VISIBLE) "Hide controls" else "Show controls"
        trayButton.isSelected = tray.visibility == View.VISIBLE
    }
    private fun toggleFullscreen() {
        releaseAll(); fullscreen = !fullscreen
        window.insetsController?.let {
            it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            if (fullscreen) it.hide(WindowInsets.Type.systemBars()) else it.show(WindowInsets.Type.systemBars())
        }
        fullscreenButton.contentDescription = if (fullscreen) "Exit fullscreen" else "Enter fullscreen"
    }
    @Deprecated("Legacy picker callback")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode,resultCode,data)
        if (requestCode != 10 || resultCode != RESULT_OK) return
        val uri = data?.data ?: return
        ui.post { if (!isDestroyed && !isFinishing) showConnection() }
        cancelImport()
        val serial = importSerial.incrementAndGet()
        val signal = android.os.CancellationSignal().also { importSignal = it }
        message("Importing selected key...")
        importThread = Thread({
            var bytes: ByteArray? = null
            var opened: java.io.InputStream? = null
            try {
                val descriptor = contentResolver.openAssetFileDescriptor(uri,"r",signal) ?: error("No key data")
                descriptor.use { asset ->
                    asset.createInputStream().use { stream ->
                        opened = stream; importStream.set(stream)
                        val out = java.io.ByteArrayOutputStream(); val chunk = ByteArray(4096)
                        while (out.size() <= 65536) {
                            signal.throwIfCanceled()
                            val n = stream.read(chunk,0,minOf(chunk.size,65537-out.size()))
                            if (n < 0) break
                            out.write(chunk,0,n)
                        }
                        bytes = out.toByteArray(); chunk.fill(0)
                    }
                }
                signal.throwIfCanceled()
                if (serial == importSerial.get()) keys.save(bytes!!) { serial == importSerial.get() && !signal.isCanceled }
                ui.post { if (serial == importSerial.get() && foreground && !isDestroyed) {
                    keyButton.text = "Replace imported key"; status.text = "Key imported into encrypted app storage"
                } }
            } catch (_: Exception) {
                ui.post { if (serial == importSerial.get() && foreground && !isDestroyed) status.text = "Key import failed (maximum 64 KiB)" }
            } finally { bytes?.fill(0); importStream.compareAndSet(opened,null) }
        },"gliff-key-import").apply { start() }
    }
    private fun cancelImport() {
        importSerial.incrementAndGet()
        val signal = importSignal; importSignal = null
        val stream = importStream.getAndSet(null)
        importThread?.interrupt()
        if (signal != null || stream != null) Thread({ signal?.cancel(); try { stream?.close() } catch (_: Exception) { } },"gliff-import-cancel").start()
    }

    private fun connect(nativeCloseDeadline: Long = android.os.SystemClock.elapsedRealtime()+1500, automatic: Boolean = false) {
        if (importThread?.isAlive == true) { message("Wait for key import to finish"); return }
        // A just-cancelled attempt needs a moment to stop; wait for it (bounded) instead of ignoring the tap.
        if (worker?.isAlive == true) {
            if (android.os.SystemClock.elapsedRealtime() < nativeCloseDeadline) ui.postDelayed({ if (!running.get()) connect(nativeCloseDeadline,automatic) },25)
            else message("Wait for previous session to stop")
            return
        }
        if (!NativeCore.available || !surface.holder.surface.isValid) { message("Native core or display unavailable"); return }
        val parsed = ConnectionDestination.parse(destination.text.toString())
        if (parsed == null) { message("Enter a destination as user@host"); return }
        val hostname = parsed.host; val username = parsed.user
        host.setText(hostname); user.setText(username)
        val number = port.text.toString().toIntOrNull()
        if (number == null || number !in 1..65535) { setAdvanced(true); message("Enter a valid SSH port in Advanced"); return }
        val fingerprint = savedHostPin(hostname,number)
        val useKey = useImportedKey.isChecked
        val privateMode = displayMode() == DisplayMode.PHONE
        val quality = streamQuality()
        val longestSide = windowManager.maximumWindowMetrics.bounds.let { maxOf(it.width(),it.height()) }
        val outputName = selectedOutput
        if (useKey && !keys.exists) { setAdvanced(true); message("Import a key or turn off Use imported SSH key for Tailscale SSH."); return }
        getSharedPreferences("connection",MODE_PRIVATE).edit().putBoolean("use_imported_key",useKey).putString("host",hostname).putString("port",number.toString()).putString("user",username).remove("pin").apply()
        activeSessionLabel = "$username@$hostname"
        lastFailure = null; if (!automatic) autoReconnects = 0
        activeOutput = outputName; activePrivate = privateMode
        activeHost = hostname; activeUser = username; activePort = number; activeUseKey = useKey; pendingActions.clear(); remoteDesktop = null; flexControls.clearRemoteState(); desktopViewport.reset()
        afterReturn = null
        endHardwareInput()
        running = AtomicBoolean(true); val active = running; val token = state.begin()
        applyViewMode()
        (getSystemService(INPUT_METHOD_SERVICE) as android.view.inputmethod.InputMethodManager).hideSoftInputFromWindow(destination.windowToken,0)
        localTest = false; connectionDialog?.dismiss(); surface.requestFocus(); cover.visibility = View.VISIBLE; cursorOverlay.reset(); pointerKnown = false; lastPointerCommandMs = 0; refreshChrome()
        message(if (automatic) "Connecting… again while the desktop display wakes" else "Connecting…",token)
        val initialWidth = display.width; val initialHeight = desktopHeight()
        val metrics = StreamDiagnostics().apply { start() }; liveMetrics = metrics
        val cursors = CursorUpdates(cursorOverlay,{ state.current(token) }) { x,y,visible ->
            if (visible && android.os.SystemClock.elapsedRealtime()-lastPointerCommandMs > 150) {
                pointerGeometry = state.displayed(); pointerX = x; pointerY = y; pointerKnown = true
            }
        }
        worker = Thread({
            var decoder: AvcDecoder? = null
            val frames = FrameTracker()
            val renderTokens = RenderTokens()
            var config: StreamConfiguration? = null
            var geometry: SessionState.Geometry? = null
            var decoderSurfaceVersion = surfaceVersion.get()
            var surfaceMissingSince = 0L
            var session = 0L
            var discoveredPin: String? = null
            // A sleeping desktop: the display can stay dark (no picture) or drop and re-add its
            // output while waking, which ends the remote capture. Either is retried once.
            var connectedAt = 0L
            val pictured = java.util.concurrent.atomic.AtomicBoolean(false)
            var wakeRetry: String? = null
            var failure: String? = null
            try {
                metrics.phase = "native-open"
                // Hello capability and stream ceiling: what this phone's decoder declares, by setting.
                val limits = AvcDecoder.limits()
                val caps = if (privateMode) StreamCeilings.forPhone(limits,quality,longestSide) else StreamCeilings.select(limits,quality)
                sessionCeiling = caps; streamCeiling = caps
                android.util.Log.i("GliffStream","ceiling=$caps quality=${quality.key} private=$privateMode")
                val bytes = if (useKey) keys.read() else ByteArray(0)
                try {
                    do {
                        session = if (outputName != null && !privateMode) NativeCore.openSessionOnOutput(hostname,number,username,bytes.toString(Charsets.UTF_8),"",fingerprint,caps.width,caps.height,outputName)
                        else if (privateMode) NativeCore.openSessionWithMode(hostname,number,username,bytes.toString(Charsets.UTF_8),"",fingerprint,caps.width,caps.height,true)
                        else NativeCore.openSession(hostname,number,username,bytes.toString(Charsets.UTF_8),"",fingerprint,caps.width,caps.height)
                        if (session != 0L || android.os.SystemClock.elapsedRealtime() >= nativeCloseDeadline) break
                        Thread.sleep(25)
                    } while (active.get() && state.current(token))
                } finally { bytes.fill(0) }
                check(session > 0) { "Session could not start" }
                if (!state.current(token)) return@Thread
                handle = session
                fun freshDecoder() = AvcDecoder(surface.holder.surface, { pts ->
                    // Output identity is independent of transport flow credit. MediaCodec can
                    // retain reference/reorder frames beyond the server's byte window.
                    frames.processed(pts)
                    metrics.pendingOutput = frames.pendingCount()
                }, { pts ->
                    metrics.rendered(); pictured.set(true)
                    val generation = renderTokens.rendered(pts)
                    metrics.pendingRender = renderTokens.pendingCount()
                    // Already delivered on the main thread by MediaCodec.
                    if (generation != null && foreground && state.current(token)) {
                        state.rendered(token,generation)?.let { geometry ->
                            fitSurface(geometry)
                            // Keep the cover through the layout traversal so new input and pixels agree.
                            surface.postOnAnimation { if (state.pending(token,generation) && state.displayed() == geometry) { cover.visibility = View.GONE; refreshChrome() } }
                        }
                    }
                },metrics)
                fun requestKeyframe() { if (control(7)) metrics.keyframe() }
                sendResize(initialWidth,initialHeight)
                while (active.get() && state.current(token)) {
                    if (connectedAt != 0L && !pictured.get() && android.os.SystemClock.elapsedRealtime()-connectedAt > 12000) {
                        wakeRetry = "The desktop sent no picture"; failure = "The desktop display did not wake. Wake it, then tap Connect."
                        active.set(false); state.end(token); break
                    }
                    if (approvalBrowserToken == token && (!foreground || !surface.holder.surface.isValid)) {
                        check(android.os.SystemClock.elapsedRealtime() < approvalDeadline) { "Tailscale approval timed out" }
                        Thread.sleep(10); continue
                    }
                    if (!surface.holder.surface.isValid) {
                        if(surfaceMissingSince == 0L) surfaceMissingSince = android.os.SystemClock.elapsedRealtime()
                        check(android.os.SystemClock.elapsedRealtime()-surfaceMissingSince < 3000) { "Display surface did not return" }
                        metrics.phase = "waiting-surface"; Thread.sleep(10); continue
                    }
                    surfaceMissingSince = 0L
                    if(decoderSurfaceVersion != surfaceVersion.get()) {
                        decoder?.close(); decoder = null
                        metrics.discarded(frames.pendingCount()); frames.reset(); renderTokens.reset()
                        metrics.pendingOutput = 0; metrics.pendingRender = 0
                        decoderSurfaceVersion = surfaceVersion.get()
                        config?.let { saved ->
                            geometry = state.configure(token,saved.width,saved.height,saved.scale,saved.viewWidth,saved.viewHeight)
                            post(token) { releaseAll(); cover.visibility = View.VISIBLE; refreshChrome() }
                            decoder = freshDecoder(); decoder!!.configure(saved.width,saved.height); requestKeyframe()
                        }
                    }
                    metrics.phase = "poll-event"
                    val event = NativeCore.pollEvent(session)
                    if (event == null) { decoder?.pump(); metrics.phase = "waiting-video"; Thread.sleep(5); continue }
                    require(event.isNotEmpty())
                    val b = ByteBuffer.wrap(event).order(ByteOrder.LITTLE_ENDIAN)
                    when (b.get().toInt()) {
                        1 -> {
                            val text = event.copyOfRange(1,event.size).toString(Charsets.UTF_8)
                            if (text == "Connected") {
                                connectedAt = android.os.SystemClock.elapsedRealtime()
                                state.connected(token)
                                post(token) {
                                    clearApproval(); rememberConnection(username,hostname,number,useKey); queryDesktop(); ui.removeCallbacks(desktopRefresh); ui.postDelayed(desktopRefresh,5000); controllers.sessionReady(); startAudio()
                                    if (privateMode) ui.postDelayed({ if (state.ready(token)) briefNotice("Phone-sized screen · search to bring a workspace or window here") },1200)
                                }
                            }
                            message(text,token)
                        }
                        2 -> {
                            require(event.size == 25)
                            val next = StreamConfiguration(b.int,b.int,b.int,b.int,b.int,b.int)
                            metrics.config(next); metrics.phase = "configuration"
                            val resetDecoder = next.resetsDecoder(config)
                            if (next.changesGeometry(config)) {
                                val replacement = state.configure(token,next.width,next.height,next.scale,next.viewWidth,next.viewHeight)
                                geometry = replacement
                                val prepared = java.util.concurrent.CountDownLatch(1)
                                post(token) { if (state.pending(token,replacement.generation)) { releaseAll(); cover.visibility = View.VISIBLE }; prepared.countDown() }
                                check(prepared.await(2,java.util.concurrent.TimeUnit.SECONDS)) { "Display transition timed out" }
                            }
                            if (resetDecoder || decoder == null) {
                                metrics.discarded(frames.pendingCount())
                                frames.reset(); renderTokens.reset(); metrics.pendingOutput = 0; metrics.pendingRender = 0
                                decoder?.close(); decoder = freshDecoder()
                                decoder!!.configure(next.width,next.height)
                                requestKeyframe()
                            }
                            config = next
                        }
                        3 -> {
                            metrics.received(); metrics.phase = "video"
                            require(event.size > 18); val id = b.long; b.long; b.get()
                            val generation = checkNotNull(geometry) { "Video before stream configuration" }.generation
                            val pts = frames.submit(id); renderTokens.submit(pts,generation)
                            val admitted = checkNotNull(decoder).frame(event.copyOfRange(18,event.size),pts)
                            if (!admitted) {
                                // Deliberate keyframe recovery discard, never successful decoding.
                                metrics.rejected(); frames.processed(pts); renderTokens.discard(pts)
                            }
                            // Exactly one flow ACK after bounded codec admission (or explicit
                            // recovery discard), never again from output/render callbacks.
                            metrics.phase = "queue-flow-ack"
                            if (state.current(token) && control(6,c=id.toInt(),d=(id ushr 32).toInt())) metrics.ack()
                            if (!admitted) requestKeyframe()
                            metrics.pendingOutput = frames.pendingCount(); metrics.pendingRender = renderTokens.pendingCount()
                        }
                        4 -> {
                            val text = event.copyOfRange(1,event.size).toString(Charsets.UTF_8)
                            post(token) { if (foreground && state.ready(token)) {
                                (getSystemService(CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("Remote text",text))
                                status.text = "Remote text copied to local clipboard"
                            } }
                        }
                        5 -> {
                            val text = event.copyOfRange(1,event.size).toString(Charsets.UTF_8)
                            message(text,token); failure = text; active.set(false); state.end(token)
                            if (connectedAt != 0L && (!pictured.get() || android.os.SystemClock.elapsedRealtime()-connectedAt < 20000)) wakeRetry = "The desktop display changed while waking"
                        }
                        6 -> {
                            message("Remote session closed",token); failure = "Remote session closed"; active.set(false); state.end(token)
                            if (connectedAt != 0L && (!pictured.get() || android.os.SystemClock.elapsedRealtime()-connectedAt < 20000)) wakeRetry = "The desktop display changed while waking"
                        }
                        7 -> {
                            val url = event.copyOfRange(1,event.size).toString(Charsets.UTF_8)
                            require(HostIdentity.approvalUrl(url)) { "Unsupported Tailscale approval link" }
                            post(token) { if (foreground && state.current(token) && !state.ready(token)) showApproval(token,url) }
                        }
                        11 -> {
                            val snapshot = runCatching { RemoteDesktopState.parse(event.copyOfRange(1,event.size).toString(Charsets.UTF_8)) }.getOrNull()
                            post(token) { if(snapshot != null && state.ready(token)) { remoteDesktop = snapshot; flexControls.applyRemoteState(snapshot); requestIcon() } }
                        }
                        12 -> {
                            if(event.size >= 6) {
                                val kind = b.int; val success = b.get().toInt() == 1
                                val error = if(event.size > 6) event.copyOfRange(6,event.size).toString(Charsets.UTF_8) else null
                                post(token) { remoteCompleted(kind,success,error) }
                            }
                        }
                        13 -> {
                            // [class length][class][name length][name][optional PNG]
                            val length = if (event.size >= 2) event[1].toInt() and 0xff else 0
                            val nameAt = 2+length
                            val nameLength = if (length in 1..128 && event.size > nameAt) event[nameAt].toInt() and 0xff else -1
                            val imageAt = nameAt+1+nameLength
                            if (nameLength in 0..64 && event.size >= imageAt && event.size <= imageAt+60000) {
                                val name = event.copyOfRange(2,nameAt).toString(Charsets.US_ASCII)
                                val label = event.copyOfRange(nameAt+1,imageAt).toString(Charsets.UTF_8).filterNot { it.isISOControl() }.trim()
                                val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                                if (event.size > imageAt) android.graphics.BitmapFactory.decodeByteArray(event,imageAt,event.size-imageAt,bounds)
                                val bitmap = if (bounds.outWidth in 1..256 && bounds.outHeight in 1..256) android.graphics.BitmapFactory.decodeByteArray(event,imageAt,event.size-imageAt) else null
                                post(token) { if (state.ready(token)) flexControls.setIcon(name,bitmap,label) }
                            }
                        }
                        14 -> {
                            val apps = runCatching {
                                val listed = org.json.JSONArray(event.copyOfRange(1,event.size).toString(Charsets.UTF_8))
                                (0 until minOf(listed.length(),400)).mapNotNull { index ->
                                    val pair = listed.optJSONArray(index) ?: return@mapNotNull null
                                    val id = pair.optString(0); val name = pair.optString(1).filterNot { it.isISOControl() }.take(64)
                                    if (id.matches(Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,127}")) && name.isNotBlank()) id to name else null
                                }
                            }.getOrDefault(emptyList())
                            post(token) { if (state.ready(token)) flexControls.setHostApps(apps) }
                        }
                        15 -> {
                            // Host input helper: [state u8 1 ready / 0 unavailable][UTF-8 reason].
                            if (event.size >= 2) {
                                val ready = event[1].toInt() == 1
                                val text = event.copyOfRange(2,event.size).toString(Charsets.UTF_8).filterNot { it.isISOControl() }
                                post(token) { if (state.ready(token)) passthrough.hostStatus(ready,text) }
                            }
                        }
                        16 -> {
                            // Desktop audio status: [state u8][run u32][fixed UTF-8 message from the core].
                            AudioStatus.parse(event)?.let { status -> post(token) { if (state.ready(token)) audioStatus(status) } }
                        }
                        9 -> cursors.image(event)
                        10 -> cursors.position(event)
                        8 -> {
                            require(fingerprint.isEmpty()) { "Unexpected host identity replacement" }
                            val pin = event.copyOfRange(1,event.size).toString(Charsets.UTF_8)
                            require(HostIdentity.validPin(pin)) { "Invalid host fingerprint" }
                            discoveredPin = pin; active.set(false); state.end(token)
                        }
                    }
                }
            } catch (_: InterruptedException) { message("Disconnected",token) }
            catch (_: LinkageError) { message("Native session bridge unavailable; install a complete matching build",token) }
            catch (e: Exception) { failure = "Session stopped: ${e.message ?: e.javaClass.simpleName}"; message(failure!!,token) }
            finally {
                metrics.phase = "closing"; metrics.stop(); cursors.clear()
                state.end(token); active.set(false)
                try { decoder?.close() } catch (_: Exception) { }
                if (handle == session) handle = 0
                if (session != 0L) NativeCore.closeSession(session)
                post(token) {
                    ui.removeCallbacks(desktopRefresh); pendingActions.clear(); textCompletion = null; flexControls.clearRemoteState()
                    held.clear(); endHardwareInput(); endAudio("the session ended"); cover.visibility = View.VISIBLE; cursorOverlay.reset(); localTest = false; clearApproval()
                    lastFailure = if (wakeRetry != null && failure?.startsWith("The desktop") != true) "The desktop display changed while waking. Tap Connect to try again." else failure
                    refreshChrome()
                    discoveredPin?.let { if (foreground) showHostTrust(token,username,hostname,number,it,useKey,privateMode,outputName) }
                    // One automatic second attempt: by now the display has woken, as a second Connect tap would find it.
                    if (wakeRetry != null && discoveredPin == null && foreground && autoReconnects < 1) {
                        autoReconnects++
                        android.util.Log.i("GliffSession","$wakeRetry; reconnecting once")
                        destination.setText("$username@$hostname"); port.setText(number.toString()); useImportedKey.isChecked = useKey; selectedOutput = outputName
                        val deadline = android.os.SystemClock.elapsedRealtime()+2000
                        fun again() {
                            if (!foreground || state.token() != token || running.get()) return
                            if ((worker?.isAlive == true || handle != 0L) && android.os.SystemClock.elapsedRealtime() < deadline) ui.postDelayed({ again() },25)
                            else connect(deadline,automatic = true)
                        }
                        again()
                    }
                }
            }
        }, "gliff-session").apply { start() }
    }

    private fun performRemote(kind: Int,identity: String): Boolean {
        if (!foreground || !state.ready(state.token()) || handle == 0L) return false
        if (kind in pendingActions) { if(kind !in QUIET) message("Previous action is still running"); return false }
        if(kind == 15 && (identity.indexOf('\u0000') >= 0 || identity.toByteArray(Charsets.UTF_8).size > 16384)) { message("Text exceeds the remote input limit"); return false }
        val accepted = try { NativeCore.remoteAction(handle,kind,identity) } catch (_: LinkageError) { false }
        if(accepted) pendingActions.add(kind) else if(kind !in QUIET) message("Remote action unavailable or busy")
        return accepted
    }
    private fun queryDesktop() { performRemote(1,"") }
    /** Fetch artwork for one open app at a time; hosts without a matching icon keep the monogram. */
    private fun requestIcon() {
        if (16 in pendingActions) return
        val name = flexControls.missingIcon() ?: return
        iconClass = name
        if (!performRemote(16,name)) flexControls.setIcon(name,null)
    }
    private fun remoteCompleted(kind: Int,success: Boolean,error: String?) {
        if(!pendingActions.remove(kind)) return
        if(kind == PhoneScreen.RETURN_ALL) afterReturn?.let { finish ->
            // Leaving a phone-sized session: go now, moved or not. Hyprland still moves whatever is
            // left when Gliff removes the screen.
            afterReturn = null
            if(!success) message("Workspaces were not moved back (${error?.take(120) ?: "failed"}); Hyprland moves them when the screen closes")
            finish.fire(); return
        }
        if(kind == 15) { flexControls.insertionFinished(success,error); textCompletion?.invoke(success,error); textCompletion = null }
        if(kind == 16) { flexControls.iconResolved(iconClass); requestIcon(); return }
        if(!success && kind !in QUIET) message(error?.take(256) ?: "Remote action failed")
        if(success && (kind in 2..5 || kind in PhoneScreen.MOVE_WORKSPACE..PhoneScreen.RETURN_ALL)) queryDesktop()
    }
    private fun selectDisplay() {
        if(!inputReady()) return
        if(activePrivate) { message("Display selection is available when mirroring"); return }
        val outputs = remoteDesktop?.outputs.orEmpty()
        if(outputs.isEmpty()) { queryDesktop(); message("No remote displays reported yet"); return }
        DeckUi.choose(this,"Mirror which monitor",outputs.map { output ->
            DeckUi.Item(output.name,"display",detail = "${output.width} × ${output.height}",checked = if (activeOutput != null) output.name == activeOutput else output.focused) {
                selectedOutput = output.name
                reconnect("Switching display")
            }
        })
    }
    /** Ends the session, then reconnects with the current Display and Stream quality settings. */
    private fun reconnect(reason: String) {
        destination.setText("$activeUser@$activeHost"); port.setText(activePort.toString()); useImportedKey.isChecked = activeUseKey
        leaveSession(reason) {
            val stopped = state.token(); val deadline = android.os.SystemClock.elapsedRealtime()+2000
            fun again() {
                if(!foreground || state.token() != stopped) return
                if(worker?.isAlive == true || handle != 0L) {
                    if(android.os.SystemClock.elapsedRealtime() < deadline) ui.postDelayed({ again() },25)
                    else message("Previous session is still closing; tap Connect again")
                } else connect(deadline)
            }
            again()
        }
    }
    private fun userDisconnect() = leaveSession("Disconnected")
    /**
     * Ends the session. A phone-sized one first moves its workspaces back to a real monitor, waiting
     * at most five seconds, so they keep their numbers there. Gliff itself then removes the screen on
     * the normal Bye path, after ending its capture (the Hyprland 0.56 cursor-capture hazard).
     * Sigil never removes an output itself.
     */
    private fun leaveSession(reason: String,then: () -> Unit = {}) {
        // A second Disconnect while returning means now.
        afterReturn?.let { pending -> afterReturn = null; pending.fire(); return }
        val output = phoneOutput()
        if (PhoneScreen.shouldReturnFirst(activePrivate && inputReady(),output,remoteDesktop) && output != null && performRemote(PhoneScreen.RETURN_ALL,output)) {
            val token = state.token()
            val finish = OneShot { if (state.token() == token) { stopSession(reason); then() } }
            afterReturn = finish
            briefNotice("Moving this screen's workspaces back to your monitor…")
            ui.postDelayed({ if (afterReturn === finish) { afterReturn = null; finish.fire() } },5000)
            return
        }
        stopSession(reason); then()
    }
    /** This session's phone-sized output, when connected in that mode and the host has reported it. */
    private fun phoneOutput(): String? {
        if (!activePrivate || localTest || !state.ready(state.token())) return null
        val geometry = state.displayed() ?: return null
        return PhoneScreen.sessionOutput(remoteDesktop?.outputs.orEmpty(),geometry.width,geometry.height)
    }
    private fun controlPrefs() = getSharedPreferences("controls",MODE_PRIVATE)
    private fun displayMode() = DisplayMode.parse(controlPrefs().getString(DisplayMode.PREFERENCE,null))
    private fun streamQuality() = StreamQuality.parse(controlPrefs().getString(StreamQuality.PREFERENCE,null))
    /** Fill applies to mirroring only; a phone-sized screen already has this pane's shape. */
    private fun applyViewMode() {
        val phoneLive = running.get() && activePrivate && !localTest
        desktopViewport.setFill(displayMode() == DisplayMode.FILL && !phoneLive)
    }
    private fun refreshDisplayRow() {
        if (!::displayRow.isInitialized) return
        val mode = displayMode()
        displayRow.removeAllViews()
        displayRow.addView(DeckUi.row(this,DeckUi.Item("Display: ${mode.title}","display",detail = mode.detail) {}) { chooseDisplayMode() },FrameLayout.LayoutParams(-1,dp(54)))
    }
    private fun refreshQualityRow() {
        if (!::qualityRow.isInitialized) return
        val quality = streamQuality()
        qualityRow.removeAllViews()
        qualityRow.addView(DeckUi.row(this,DeckUi.Item("Stream quality: ${quality.title}","zoom",detail = quality.detail) {}) { chooseStreamQuality() },FrameLayout.LayoutParams(-1,dp(54)))
    }
    /** The one Display picker: deck settings, the search palette's controls and the Connections dialog. */
    private fun chooseDisplayMode() {
        val current = displayMode()
        val icons = mapOf(DisplayMode.FIT to "display",DisplayMode.FILL to "fullscreen",DisplayMode.PHONE to "overview")
        DeckUi.choose(this,"Display",DisplayMode.entries.map { mode ->
            DeckUi.Item(mode.title,icons[mode],detail = mode.detail,checked = mode == current) { setDisplayMode(mode) }
        })
    }
    private fun setDisplayMode(mode: DisplayMode) {
        if (mode == displayMode()) return
        fun save() { controlPrefs().edit().putString(DisplayMode.PREFERENCE,mode.key).apply(); applyViewMode(); refreshDisplayRow() }
        // Fit and Fill switch live. Entering or leaving the phone-sized screen changes what the host
        // serves, which Gliff fixes per connection, so that needs a confirmed reconnect.
        val live = running.get() && !localTest
        if (!live || mode.mirror == !activePrivate) {
            save(); briefNotice(if (live || localTest) "Display: ${mode.title}" else "Display: ${mode.title} · used when you connect"); return
        }
        val why = if (mode == DisplayMode.PHONE) "Sigil has to disconnect and reconnect to create a phone-sized screen. It is a separate, empty desktop; use search to bring a workspace or window onto it."
            else "Sigil has to disconnect and reconnect to mirror your monitor. The phone-sized screen closes; its workspaces are moved back to your monitor first."
        android.app.AlertDialog.Builder(this).setTitle("Reconnect for ${mode.title}?").setMessage(why)
            .setNegativeButton("Cancel",null).setPositiveButton("Reconnect") { _, _ -> save(); reconnect("Changing display") }
            .show().also { DeckUi.style(it) }
    }
    private fun chooseStreamQuality() {
        val current = streamQuality()
        DeckUi.choose(this,"Stream quality",StreamQuality.entries.map { quality ->
            DeckUi.Item(quality.title,"zoom",detail = quality.detail,checked = quality == current) { setStreamQuality(quality) }
        })
    }
    private fun setStreamQuality(quality: StreamQuality) {
        if (quality == streamQuality()) return
        fun save() { controlPrefs().edit().putString(StreamQuality.PREFERENCE,quality.key).apply(); refreshQualityRow() }
        val session = sessionCeiling
        if (!running.get() || localTest || session == null || handle == 0L) { save(); briefNotice("Stream quality: ${quality.title} · used when you connect"); return }
        val limits = AvcDecoder.limits()
        val next = if (activePrivate) StreamCeilings.forPhone(limits,quality,windowManager.maximumWindowMetrics.bounds.let { maxOf(it.width(),it.height()) }) else StreamCeilings.select(limits,quality)
        // The server never streams beyond the size agreed at connection; anything within it is a Resize.
        if (session.contains(next)) {
            save(); streamCeiling = next; ui.removeCallbacks(resize); releaseAll(); sendResize(display.width,desktopHeight())
            briefNotice("Stream quality: ${quality.title}"); return
        }
        android.app.AlertDialog.Builder(this).setTitle("Reconnect for ${quality.title}?")
            .setMessage("This connection agreed a smaller video size when it started (${session.width} × ${session.height}). Sigil has to disconnect and reconnect to stream up to ${next.width} × ${next.height}.")
            .setNegativeButton("Cancel",null).setPositiveButton("Reconnect") { _, _ -> save(); reconnect("Changing stream quality") }
            .show().also { DeckUi.style(it) }
    }
    private fun systemTextInput() {
        if(!inputReady()) return
        val token = state.token()
        val input = DeckUi.field(EditText(this)).apply { hint = "Text to type in the focused remote app"; inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE }
        val dialog = android.app.AlertDialog.Builder(this).setTitle("Type remote text").setView(DeckUi.padded(input))
            .setNegativeButton("Cancel",null).setPositiveButton("Insert",null).create()
        dialog.setOnShowListener { dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE).setOnClickListener {
            if(state.current(token) && performRemote(15,input.text.toString())) { input.text.clear(); dialog.dismiss() }
        } }
        dialog.show(); DeckUi.style(dialog); input.requestFocus(); dialog.window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_VISIBLE)
    }
    private fun beginDictation(seed: String) {
        if(!inputReady()) return
        releaseAll(); voiceDraft = seed
        if(checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED) { voice.start(seed); return }
        microphoneToken = state.token(); microphonePermission = true
        ui.removeCallbacks(microphoneTimeout); ui.postDelayed(microphoneTimeout,30000)
        requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO),44)
    }
    override fun onRequestPermissionsResult(requestCode: Int,permissions: Array<out String>,grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode,permissions,grantResults)
        if(requestCode != 44) return
        microphonePermission = false; ui.removeCallbacks(microphoneTimeout)
        if(!state.current(microphoneToken)) return
        if(grantResults.firstOrNull() == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            if(foreground && state.ready(microphoneToken)) voice.start(voiceDraft) else startVoiceWhenResumed = true
        } else flexControls.onVoiceResult(voiceDraft,false,"Microphone permission denied")
    }
    @Deprecated("Legacy Activity back dispatch")
    override fun onBackPressed() { if(flexControls.hasDictation()) flexControls.closeDictation() else super.onBackPressed() }
    private fun savedHostPin(hostname: String, number: Int): String {
        val trust = getSharedPreferences("host_trust",MODE_PRIVATE)
        val key = HostIdentity.key(hostname,number)
        trust.getString(key,null)?.let { return if (HostIdentity.validPin(it)) it else "" }
        // Preserve explicit trust entered in earlier versions for this same endpoint only.
        val old = getSharedPreferences("connection",MODE_PRIVATE)
        val oldHost = old.getString("host","")!!; val oldPort = old.getString("port","22")!!.toIntOrNull()
        val oldPin = old.getString("pin","")!!
        if (oldPort == number && HostIdentity.key(oldHost,number) == key && HostIdentity.validPin(oldPin)) {
            trust.edit().putString(key,oldPin).apply(); return oldPin
        }
        return ""
    }
    private fun showHostTrust(token: Long, username: String, hostname: String, number: Int, fingerprint: String, useKey: Boolean, privateMode: Boolean, outputName: String?) {
        if (state.token() != token || !foreground) return
        trustDialog?.dismiss()
        trustDialog = android.app.AlertDialog.Builder(this).setTitle("Trust this host?")
            .setMessage("$hostname:$number\n\n$fingerprint\n\nRemember this host identity for future connections?")
            .setNegativeButton("Cancel") { _, _ -> stopSession("Connection cancelled") }
            .setOnCancelListener { stopSession("Connection cancelled") }
            .setPositiveButton("Trust and connect") { _, _ ->
                if (state.token() == token && foreground) {
                    getSharedPreferences("host_trust",MODE_PRIVATE).edit().putString(HostIdentity.key(hostname,number),fingerprint).apply()
                    destination.setText("$username@$hostname"); port.setText(number.toString())
                    // The Display preference still holds the mode this attempt used.
                    useImportedKey.isChecked = useKey; selectedOutput = outputName
                    val deadline = android.os.SystemClock.elapsedRealtime()+2000
                    fun retryWhenClosed() {
                        if (state.token() != token || !foreground) return
                        if (worker?.isAlive == true || handle != 0L) {
                            if (android.os.SystemClock.elapsedRealtime() < deadline) ui.postDelayed({ retryWhenClosed() },25)
                            else message("Previous session is still closing; tap Connect again")
                        } else connect(deadline)
                    }
                    retryWhenClosed()
                }
            }.show().also { DeckUi.style(it) }
    }
    private fun showApproval(token: Long, url: String) {
        if (!state.current(token) || state.ready(token) || !foreground || !HostIdentity.approvalUrl(url)) return
        approvalUrl = url; approvalDialog?.dismiss()
        approvalDialog = android.app.AlertDialog.Builder(this).setTitle("Approve Tailscale SSH")
            .setMessage("Your tailnet requires approval. Continue in your browser, then return here.")
            .setNegativeButton("Cancel") { _, _ -> stopSession("Connection cancelled") }
            .setOnCancelListener { stopSession("Connection cancelled") }
            .setPositiveButton("Open browser") { _, _ ->
                if (foreground && state.current(token) && !state.ready(token)) {
                    approvalBrowserToken = token; approvalExcursion = true
                    approvalDeadline = android.os.SystemClock.elapsedRealtime()+120000
                    ui.removeCallbacks(approvalTimeout); ui.postDelayed(approvalTimeout,120000)
                    try { startActivity(Intent(Intent.ACTION_VIEW,android.net.Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE)) }
                    catch (_: Exception) { approvalExcursion = false; stopSession("Could not open approval browser") }
                }
            }.show().also { DeckUi.style(it) }
    }
    private fun clearApproval() {
        ui.removeCallbacks(approvalTimeout); approvalBrowserToken = 0; approvalExcursion = false
        approvalDeadline = 0; approvalUrl = null; approvalDialog?.dismiss(); approvalDialog = null
    }
    private fun localDecoderTest() {
        if (worker?.isAlive == true || !surface.holder.surface.isValid) { message("Stop the current session first"); return }
        running = AtomicBoolean(true); val active = running; val token = state.begin()
        localTest = true; connectionDialog?.dismiss(); diagnosticsDialog?.dismiss(); surface.requestFocus(); desktopViewport.reset(); applyViewMode(); refreshChrome()
        cover.visibility = View.VISIBLE; message("LOCAL DECODER TEST: synthetic video, no network session",token)
        worker = Thread({
            var decoder: AvcDecoder? = null
            var outputs = 0
            val rendered = java.util.concurrent.atomic.AtomicInteger(0)
            try {
                decoder = AvcDecoder(surface.holder.surface, { outputs++ }, {
                    if (state.current(token) && foreground) {
                        rendered.incrementAndGet()
                        fitSurface(SessionState.Geometry(0,640,360,1000))
                        surface.postOnAnimation { if (state.current(token)) { cover.visibility = View.GONE; refreshChrome() } }
                    }
                })
                decoder.configure(640,360)
                val frames = DecoderFixture.accessUnits(assets)
                for ((n,frame) in frames.withIndex()) {
                    if (!active.get()) throw InterruptedException()
                    check(decoder.frame(frame,n*100000L)) { "Synthetic IDR setup failed" }
                    Thread.sleep(100)
                    decoder.pump()
                }
                val deadline = android.os.SystemClock.elapsedRealtime()+1000
                while (outputs < frames.size && android.os.SystemClock.elapsedRealtime() < deadline && active.get()) {
                    decoder.pump(); Thread.sleep(5)
                }
                check(outputs == frames.size && rendered.get() > 0) { "Decoded $outputs/${frames.size} frames; rendered ${rendered.get()}" }
                message("LOCAL DECODER TEST PASSED: $outputs synthetic frames decoded, surface rendering observed. No network session.\n\nKeep picture leaves the last frame up to check Display (fit or fill), zoom, pan and tap placement; Disconnect ends it.",token)
                // The last frame stays on the surface while the decoder is open.
                while (active.get() && state.current(token)) Thread.sleep(50)
            } catch (_: InterruptedException) { message("Local decoder test stopped. No network session.",token) }
            catch (e: Exception) { message("LOCAL DECODER TEST FAILED: ${e.message}",token) }
            finally {
                try { decoder?.close() } catch (_: Exception) { }
                active.set(false); state.end(token)
                post(token) { cover.visibility = View.VISIBLE; localTest = false; refreshChrome() }
            }
        },"gliff-local-decoder-test").apply { start() }
    }
    private fun sendResize(width: Int, height: Int) {
        if (handle == 0L || width <= 0 || height <= 0) return
        val ceiling = streamCeiling ?: return
        val mode = if (activePrivate) DisplayMode.PHONE else DisplayMode.FIT
        val request = StreamRequest.of(mode,streamQuality(),width,height,ceiling,resources.displayMetrics.density) ?: return
        if (!AvcDecoder.supportsSize(request.width,request.height)) {
            stopSession("AVC decoder does not support requested stream ${request.width} x ${request.height}")
            return
        }
        control(1,request.width.toDouble(),request.height.toDouble(),request.scaleMilli)
    }
    private fun control(kind: Int, a: Double = 0.0, b: Double = 0.0, c: Int = 0, d: Int = 0): Boolean {
        if (kind in 2..5 && !state.ready(state.token())) return false
        val h = handle
        if (h == 0L) return false
        val queued = NativeCore.sendControl(h,kind,a,b,c,d)
        if (!queued) stopSession("Control queue rejected input; disconnected to release held keys")
        return queued
    }
    private fun stopSession(reason: String) {
        microphonePermission = false; startVoiceWhenResumed = false; ui.removeCallbacks(microphoneTimeout)
        state.stop(); val stoppedToken = state.token(); running.set(false)
        lastFailure = reason.takeUnless { it == "Disconnected" || it == "Connection cancelled" }
        post(stoppedToken) {
            trustDialog?.dismiss(); trustDialog = null; clearApproval(); ui.removeCallbacks(desktopRefresh)
            pendingActions.clear(); textCompletion = null
            if(::flexControls.isInitialized) flexControls.clearRemoteState()
        }
        val h = handle; handle = 0
        if (h != 0L) { NativeCore.sendControl(h,8,0.0,0.0,0,0); NativeCore.closeSession(h) }
        worker?.interrupt()
        post(state.token()) { held.clear(); endHardwareInput(); endAudio("the session ended: $reason"); gestureLeft = false; scrolling = false; cover.visibility = View.VISIBLE; cursorOverlay.reset(); localTest = false; status.text = reason; refreshChrome() }
    }
    private fun sendText() {
        val token = state.token(); val session = handle
        if (!state.ready(token)) { message("Wait for Connected before offering text"); return }
        val input = DeckUi.field(EditText(this)).apply { hint = "Explicit text offer (remote may request it)" }
        android.app.AlertDialog.Builder(this).setTitle("Offer text to remote clipboard").setView(DeckUi.padded(input)).setNegativeButton("Cancel",null).setPositiveButton("Offer") { _, _ ->
            if (foreground && state.ready(token) && handle == session) {
                if (!NativeCore.setClipboard(session,input.text.toString())) message("Text offer rejected (maximum 256 KiB)",token)
                else message("Text offered. Use the remote app's paste shortcut.",token)
            }
            input.text.clear()
        }.show().also { DeckUi.style(it) }
    }
    private fun desktopHeight() = if (desktopPane.height() > 0) desktopPane.height() else display.height
    private fun inputReady() = foreground && state.ready(state.token()) && state.displayed() != null && cover.visibility != View.VISIBLE
    /** Local gestures (zoom, pan, tap feedback) also run over the local decoder test picture, which has no host. */
    private fun viewportReady() = inputReady() || (localTest && running.get() && foreground && cover.visibility != View.VISIBLE)
    private fun updateFlexLayout() {
        if (!::flexControls.isInitialized || display.width <= 0 || display.height <= 0) return
        val location = IntArray(2); display.getLocationInWindow(location)
        val hinge = tabletopHinge
        var top = hinge?.top?.minus(location[1]) ?: -1
        var bottom = hinge?.bottom?.minus(location[1]) ?: -1
        // Open flat, the desktop takes the whole screen. The deck appears when the device reports a
        // half-opened horizontal fold, or when the user pins it; a pinned deck still starts at the
        // hinge when one is reported so keys never straddle the crease.
        val hinged = hinge != null && top >= dp(96) && bottom >= top && display.height-bottom >= dp(144)
        val actual = hinged && reportedTabletop
        if (!actual && manualFlex.isChecked && !hinged) { top = display.height/2; bottom = top }
        val active = actual || manualFlex.isChecked
        val upper = if (active) android.graphics.Rect(0,0,display.width,top) else android.graphics.Rect(0,0,display.width,display.height)
        val lower = if (active) android.graphics.Rect(0,bottom,display.width,display.height) else android.graphics.Rect()
        val changed = upper != desktopPane || lower != flexPane || flexActive != active
        if (changed) { releaseAll(); desktopPane = upper; flexPane = lower; flexActive = active }
        flexControls.visibility = if (active) View.VISIBLE else View.GONE
        flexControls.setPosture(actual && reportedTabletop,manualFlex.isChecked && !(actual && reportedTabletop))
        if (active) flexControls.layoutParams = FrameLayout.LayoutParams(lower.width(),lower.height(),Gravity.TOP or Gravity.LEFT).apply { topMargin = lower.top }
        desktopViewport.layoutParams = FrameLayout.LayoutParams(upper.width(),upper.height(),Gravity.TOP or Gravity.LEFT)
        val coverParams = FrameLayout.LayoutParams(upper.width(),upper.height(),Gravity.TOP or Gravity.LEFT)
        cover.layoutParams = coverParams
        idlePanel.layoutParams = FrameLayout.LayoutParams(upper.width(),upper.height(),Gravity.TOP or Gravity.LEFT)
        (tray.layoutParams as FrameLayout.LayoutParams).let { params ->
            val margin = display.height-upper.bottom+dp(8)
            if (params.bottomMargin != margin) { params.bottomMargin = margin; tray.layoutParams = params }
        }
        state.displayed()?.let { fitSurface(it) }
        if (changed) {
            android.util.Log.i("GliffFlex","active=$active source=${if (actual) "horizontal-half-opened" else if (active) "pinned" else "flat"} desktop=${upper.width()}x${upper.height()} lowerTop=${lower.top} lowerHeight=${lower.height()}")
            ui.removeCallbacks(resize); ui.postDelayed(resize,200)
            refreshChrome(); refreshSystemBars()
        }
    }
    private fun fitSurface(geometry: SessionState.Geometry) { desktopViewport.fit(geometry) }
    private fun remoteTap(x: Float,y: Float,code: Int = 272) {
        if (localTest) {
            // No host: report where the tap would land on a desktop of the test picture's size.
            val position = PointerMapping.remote(x.toDouble(),y.toDouble(),surface.width,surface.height,SessionState.Geometry(0,640,360,1000))
            android.util.Log.i("GliffTap","local=${x.toInt()},${y.toInt()} surface=${surface.width}x${surface.height} remote=${position?.let { "%.1f,%.1f".format(it.first,it.second) } ?: "outside"} fill=${desktopViewport.fill} button=$code")
            return
        }
        val geometry = state.displayed() ?: return
        if(!inputReady()) return
        val position = PointerMapping.remote(x.toDouble(),y.toDouble(),surface.width,surface.height,geometry) ?: return
        pointerGeometry = geometry; pointerX = position.first; pointerY = position.second; pointerKnown = true
        lastPointerCommandMs = android.os.SystemClock.elapsedRealtime()
        control(3,pointerX,pointerY); held.set(4,code,"desktop-tap",true); held.set(4,code,"desktop-tap",false)
    }
    /** Two-finger scroll on the desktop picture: the pointer goes to where the fingers came down, then the axis follows. */
    private fun remoteScroll(x: Float,y: Float,orientation: Int,value: Double,stop: Boolean) {
        if (localTest) { android.util.Log.i("GliffScroll","local=${x.toInt()},${y.toInt()} axis=$orientation value=${"%.1f".format(value)} stop=$stop"); return }
        if (stop) { control(5,c=orientation,d=1); return }
        val geometry = state.displayed() ?: return
        if (!inputReady()) return
        val position = PointerMapping.remote(x.toDouble(),y.toDouble(),surface.width,surface.height,geometry) ?: return
        if (!pointerKnown || pointerGeometry != geometry || position.first != pointerX || position.second != pointerY) {
            pointerGeometry = geometry; pointerX = position.first; pointerY = position.second; pointerKnown = true
            lastPointerCommandMs = android.os.SystemClock.elapsedRealtime()
            control(3,pointerX,pointerY)
        }
        control(5,value.coerceIn(-10000.0,10000.0),c=orientation)
    }
    private fun relativeMotion(dx: Float, dy: Float, trackpadWidth: Int) {
        val geometry = state.displayed() ?: return
        if (!inputReady() || !flexActive || trackpadWidth <= 0) return
        if (pointerGeometry != geometry) {
            pointerGeometry = geometry
            if (!pointerKnown) { pointerX = geometry.width*500.0/geometry.scale; pointerY = geometry.height*500.0/geometry.scale; pointerKnown = true }
        }
        val gain = geometry.width*1000.0/geometry.scale/trackpadWidth
        // Game mouse: the same feel (a full-width swipe crosses the desktop), sent as relative counts.
        if (gameMouse) relativeMouse(dx*gain,dy*gain) else nudgePointer(dx*gain,dy*gain)
    }
    /** Move the absolute remote pointer by logical units from its last known position. */
    private fun nudgePointer(dx: Double, dy: Double) {
        val geometry = state.displayed() ?: return
        if (pointerGeometry != geometry) {
            pointerGeometry = geometry
            if (!pointerKnown) { pointerX = geometry.width*500.0/geometry.scale; pointerY = geometry.height*500.0/geometry.scale; pointerKnown = true }
        }
        val logicalWidth = geometry.width*1000.0/geometry.scale
        val logicalHeight = geometry.height*1000.0/geometry.scale
        pointerX = (pointerX+dx).coerceIn(0.0,maxOf(0.0,logicalWidth-1))
        pointerY = (pointerY+dy).coerceIn(0.0,maxOf(0.0,logicalHeight-1))
        lastPointerCommandMs = android.os.SystemClock.elapsedRealtime()
        control(3,pointerX,pointerY)
    }
    /** Relative counts to the host helper; without it, fall back to moving the absolute pointer. */
    private fun relativeMouse(dx: Double, dy: Double) {
        if (!inputReady()) return
        if (!passthrough.open()) { nudgePointer(dx,dy); return }
        // Motion the helper cannot take now (full queue or closed) is dropped, not replayed late.
        for (packet in relative.add(dx,dy)) if (passthrough.send(packet) != InputStatus.QUEUED) { relative.reset(); break }
    }
    private fun setGameMouse(on: Boolean) {
        if (on == gameMouse) { if (on) captureMouse(); return }
        if (on && !inputReady()) { message("Connect before turning on game mouse"); return }
        releaseAll(); gameMouse = on
        // Turning game mouse on is an explicit reopen point for a helper that stopped earlier.
        if (on) { passthrough.open(reopen = true); controllers.resend(); ui.post { captureMouse() } }
        else if (surface.hasPointerCapture()) surface.releasePointerCapture()
        briefNotice(if (on) "Game mouse on · settings or the mouse button turns it off" else "Game mouse off")
        refreshChrome()
    }
    /** Capture needs window focus; menus that toggled the mode return it a moment later (see onWindowFocusChanged). */
    private fun captureMouse() {
        if (!gameMouse || !hasWindowFocus() || !inputReady() || surface.hasPointerCapture()) return
        surface.requestFocus(); surface.requestPointerCapture()
    }
    private fun desktopAudioPreferred() = getSharedPreferences("controls",MODE_PRIVATE).getBoolean("desktop_audio",false)
    /** Starts desktop audio for the live session when it is on and the app is in front. Idempotent. */
    private fun startAudio() {
        val session = handle
        if (!desktopAudioPreferred() || !foreground || !state.ready(state.token()) || session == 0L) return
        // The desktop lacks something audio needs: the menu says what; no relaunch, no repeated notice.
        if (audioUnavailable == session) return
        // Audio focus first: when the phone refuses it (during a call), the desktop is never asked to
        // start a capture that would only be stopped again at once.
        if (!audioPlayer.start(session)) { audioEnded(true); return }
        if (audioSession != session) {
            val run = try { NativeCore.setAudio(session,true) } catch (_: LinkageError) { audioPlayer.stop("native core lacks setAudio"); briefNotice("Desktop audio needs a newer Sigil build"); return }
            if (run <= 0) { audioPlayer.stop("the core refused setAudio (session closing)"); return }
            audioSession = session; audioRun = run.toLong(); audioState = AudioStatus.STARTING; audioReason = ""
        }
        // The phone's volume keys control desktop audio while it plays.
        volumeControlStream = android.media.AudioManager.STREAM_MUSIC
        refreshChrome()
    }
    /** Silences at once and stops the host capture. The preference is unchanged. */
    private fun stopAudio(reason: String) {
        audioPlayer.stop(reason); volumeControlStream = android.media.AudioManager.USE_DEFAULT_STREAM_TYPE
        val session = audioSession; audioSession = 0L; audioRun = 0L
        if (session != 0L && session == handle) try { NativeCore.setAudio(session,false) } catch (_: LinkageError) { }
        if (audioState == AudioStatus.STARTING || audioState == AudioStatus.STREAMING) audioState = AudioStatus.STOPPED
        refreshChrome()
    }
    /** The session ended; the core has already stopped the host side. */
    private fun endAudio(reason: String) {
        audioPlayer.stop(reason); volumeControlStream = android.media.AudioManager.USE_DEFAULT_STREAM_TYPE
        audioSession = 0L; audioRun = 0L; audioState = -1; audioReason = ""; audioUnavailable = 0L
    }
    /** The phone side stopped by itself: another app took audio focus (or refused it), or playback failed. */
    private fun audioEnded(focus: Boolean) {
        stopAudio(if (focus) "audio focus lost or refused (another app plays, or a call)" else "playback error on the phone")
        // It stays on and pauses: returning to Sigil, or turning it off and on, tries again.
        audioReason = if (focus) "Paused: another app is playing audio" else "Stopped: playback error"
        briefNotice(if (focus) "Desktop audio paused: another app is playing" else "Desktop audio stopped: playback error")
    }
    /** Event 16 from the core. Messages are fixed client text, never host output. */
    private fun audioStatus(status: AudioStatus.Status) {
        // Only the run this activity started counts: a late status of an earlier start is stale.
        if (audioSession == 0L || audioSession != handle || status.run != audioRun) return
        audioState = status.state
        when (status.state) {
            AudioStatus.STREAMING -> { audioReason = ""; briefNotice(status.text) }
            AudioStatus.UNAVAILABLE, AudioStatus.FAILED -> {
                // The core has turned this run off; a failure retries on the next resume or toggle,
                // "unavailable" only on an explicit toggle (see startAudio).
                audioPlayer.stop("the desktop side reported state ${status.state} (${if (status.state == AudioStatus.UNAVAILABLE) "unavailable" else "failed"}): ${status.text}")
                audioSession = 0L; audioRun = 0L; volumeControlStream = android.media.AudioManager.USE_DEFAULT_STREAM_TYPE
                if (status.state == AudioStatus.UNAVAILABLE) audioUnavailable = handle
                audioReason = AudioStatus.reason(status.text); briefNotice(status.text)
            }
        }
        refreshChrome()
    }
    private fun setDesktopAudio(on: Boolean) {
        getSharedPreferences("controls",MODE_PRIVATE).edit().putBoolean("desktop_audio",on).apply()
        audioReason = ""
        // An explicit toggle is the user's retry, also after "unavailable".
        if (on) audioUnavailable = 0L
        val live = state.ready(state.token()) && handle != 0L
        if (on && live) { startAudio(); briefNotice("Desktop audio starting · desktop speakers keep playing") }
        else if (on) briefNotice("Desktop audio plays once connected · desktop speakers keep playing")
        else { stopAudio("turned off in the menu"); briefNotice("Desktop audio off") }
    }
    /** Menu detail: the preference, what is happening now, and that the desktop keeps its sound. */
    private fun audioDetail(): String {
        // Single line in the menu: short enough that the speakers note is never cut off.
        if (!desktopAudioPreferred()) return "Off · desktop speakers keep playing"
        return when {
            audioReason.isNotEmpty() -> "On · $audioReason"
            !(state.ready(state.token()) && handle != 0L) -> "On · desktop speakers keep playing"
            audioState == AudioStatus.STREAMING && audioSession != 0L -> "On · playing here and on the desktop"
            else -> "On · starting; desktop keeps playing"
        }
    }
    private fun endHardwareInput() {
        if (gameMouse && ::surface.isInitialized && surface.hasPointerCapture()) surface.releasePointerCapture()
        gameMouse = false; relative.reset(); mouseButtons = 0; ui.removeCallbacks(wheelStop); wheelAxes = 0
        if (::controllers.isInitialized) controllers.sessionEnded()
        passthrough.reset()
    }
    /** Press/release whichever of left, right and middle changed. Only 272..274 are valid remote buttons. */
    private fun mouseButtonState(state: Int) {
        val changed = state xor mouseButtons
        mouseButtons = state
        if (changed == 0) return
        for ((bit,code) in MOUSE_BUTTONS) if (changed and bit != 0) held.set(4,code,"mouse",state and bit != 0)
    }
    private fun wheel(vertical: Float, horizontal: Float) {
        // Android: +VSCROLL is away from the user (up), +HSCROLL right. Wayland: +axis is down/right.
        if (vertical != 0f && vertical.isFinite()) { control(5,(-vertical*WHEEL_STEP).toDouble().coerceIn(-10000.0,10000.0),c=0); wheelAxes = wheelAxes or 1 }
        if (horizontal != 0f && horizontal.isFinite()) { control(5,(horizontal*WHEEL_STEP).toDouble().coerceIn(-10000.0,10000.0),c=1); wheelAxes = wheelAxes or 2 }
        ui.removeCallbacks(wheelStop); if (wheelAxes != 0) ui.postDelayed(wheelStop,150)
    }
    /** Touchpad two-finger swipes arrive as synthetic fingers already following the user's scroll direction. */
    private fun touchpadScroll(e: MotionEvent) {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> { touchpadScrollX = e.x; touchpadScrollY = e.y }
            MotionEvent.ACTION_MOVE -> {
                val dy = touchpadScrollY-e.y; val dx = touchpadScrollX-e.x; touchpadScrollX = e.x; touchpadScrollY = e.y
                if (dy != 0f) control(5,dy.toDouble().coerceIn(-10000.0,10000.0),c=0)
                if (dx != 0f) control(5,dx.toDouble().coerceIn(-10000.0,10000.0),c=1)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { control(5,c=0,d=1); control(5,c=1,d=1) }
        }
    }
    /** Uncaptured hardware mouse over the desktop: absolute position, real buttons, wheel. */
    private fun hardwareMouse(e: MotionEvent): Boolean {
        val action = e.actionMasked
        if (action == MotionEvent.ACTION_CANCEL) { if (state.ready(state.token())) mouseButtonState(0); return true }
        val geometry = state.displayed()
        if (!inputReady() || geometry == null) return true
        when (e.classification) {
            MotionEvent.CLASSIFICATION_TWO_FINGER_SWIPE -> { touchpadScroll(e); return true }
            // 4 is the platform's multi-finger swipe classification (not exposed in this SDK's stubs).
            CLASSIFICATION_MULTI_FINGER_SWIPE, MotionEvent.CLASSIFICATION_PINCH -> return true
        }
        if (action == MotionEvent.ACTION_SCROLL) { wheel(e.getAxisValue(MotionEvent.AXIS_VSCROLL),e.getAxisValue(MotionEvent.AXIS_HSCROLL)); return true }
        // Hover exit precedes every press and sits wherever the pointer left; it is not a move.
        if (action != MotionEvent.ACTION_HOVER_EXIT) PointerMapping.remoteClamped(e.x.toDouble(),e.y.toDouble(),surface.width,surface.height,geometry)?.let { (x,y) ->
            if (!pointerKnown || pointerGeometry != geometry || x != pointerX || y != pointerY) {
                pointerGeometry = geometry; pointerX = x; pointerY = y; pointerKnown = true
                lastPointerCommandMs = android.os.SystemClock.elapsedRealtime()
                control(3,x,y)
            }
        }
        mouseButtonState(e.buttonState)
        return true
    }
    /** Captured (game mouse) pointer: relative motion to the helper, buttons and wheel as Gliff controls. */
    private fun capturedPointer(e: MotionEvent): Boolean {
        if (!gameMouse || !inputReady()) return true
        if (e.actionMasked == MotionEvent.ACTION_SCROLL) { wheel(e.getAxisValue(MotionEvent.AXIS_VSCROLL),e.getAxisValue(MotionEvent.AXIS_HSCROLL)); return true }
        if (e.isFromSource(InputDevice.SOURCE_TOUCHPAD)) {
            // A captured touchpad reports absolute finger positions on the pad; follow the first finger.
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> { capturedX = e.x; capturedY = e.y }
                MotionEvent.ACTION_MOVE -> if (e.pointerCount == 1 && capturedX.isFinite()) { relativeMouse((e.x-capturedX).toDouble(),(e.y-capturedY).toDouble()); capturedX = e.x; capturedY = e.y }
                else -> capturedX = Float.NaN
            }
        } else {
            // Relative samples: each batched historical sample is its own delta.
            var dx = e.x.toDouble(); var dy = e.y.toDouble()
            for (i in 0 until e.historySize) { dx += e.getHistoricalX(i); dy += e.getHistoricalY(i) }
            if (dx != 0.0 || dy != 0.0) relativeMouse(dx,dy)
        }
        mouseButtonState(e.buttonState)
        return true
    }
    private fun touch(e: MotionEvent): Boolean {
        if (e.actionMasked == MotionEvent.ACTION_CANCEL) { releaseAll(); return true }
        if (e.actionMasked == MotionEvent.ACTION_UP) {
            if (gestureLeft) held.set(4,272,"gesture",false)
            if (scrolling) control(5,c=0,d=1)
            gestureLeft = false; scrolling = false; return true
        }
        val geometry = state.displayed() ?: return true
        if (cover.visibility == View.VISIBLE) return true
        if (flexActive) {
            val position = IntArray(2); display.getLocationOnScreen(position)
            if (!desktopPane.contains((e.rawX-position[0]).toInt(),(e.rawY-position[1]).toInt())) return true
        }
        val remote = PointerMapping.remote(e.x.toDouble(),e.y.toDouble(),surface.width,surface.height,geometry) ?: return true
        pointerGeometry = geometry; pointerX = remote.first; pointerY = remote.second; pointerKnown = true
        lastPointerCommandMs = android.os.SystemClock.elapsedRealtime()
        control(3,remote.first,remote.second)
        if (e.actionMasked == MotionEvent.ACTION_DOWN) { gestureLeft = true; held.set(4,272,"gesture",true) }
        if (e.actionMasked == MotionEvent.ACTION_POINTER_DOWN) { held.set(4,272,"gesture",false); gestureLeft = false; scrolling = true; scrollY = e.y }
        if (e.pointerCount >= 2 && e.actionMasked == MotionEvent.ACTION_MOVE) { control(5,(scrollY-e.y).toDouble(),c=0); scrollY = e.y }
        if (e.actionMasked == MotionEvent.ACTION_POINTER_UP && scrolling) { control(5,c=0,d=1); scrolling = false }
        return true
    }
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (controllers.handles(event) && controllers.key(event)) return true
        // Mouse side buttons arrive as Back/Forward keys; during a session they must not close it.
        if (state.ready(state.token()) && event.isFromSource(InputDevice.SOURCE_MOUSE) && (event.keyCode == KeyEvent.KEYCODE_BACK || event.keyCode == KeyEvent.KEYCODE_FORWARD)) return true
        if (!state.ready(state.token()) || state.displayed() == null || cover.visibility == View.VISIBLE || flexControls.hasDictation() || currentFocus is EditText) return super.dispatchKeyEvent(event)
        val code = keyMap[event.keyCode] ?: return super.dispatchKeyEvent(event)
        // Auto-repeat is the host's job; repeated downs are consumed, never re-sent.
        if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) held.set(2,code,"physical:${event.keyCode}",true)
        if (event.action == KeyEvent.ACTION_UP) held.set(2,code,"physical:${event.keyCode}",false)
        // Consumed here, so Android does not also act on it (Tab/arrow focus moves, Escape as Back,
        // Menu, Ctrl shortcuts). System-reserved Meta and Alt+Tab shortcuts never reach the app.
        return true
    }
    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        if (controllers.handles(event) && controllers.motion(event)) return true
        if (gameMouse && surface.hasPointerCapture() && (event.isFromSource(InputDevice.SOURCE_MOUSE_RELATIVE) || event.isFromSource(InputDevice.SOURCE_TOUCHPAD))) return capturedPointer(event)
        return super.dispatchGenericMotionEvent(event)
    }
    override fun onPointerCaptureChanged(hasCapture: Boolean) { super.onPointerCaptureChanged(hasCapture); if (!hasCapture) { mouseButtonState(0); relative.reset() } }
    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        // System light/dark changes repaint the deck in place instead of recreating the session.
        // Attaching a controller or keyboard (keyboard/navigation/keyboardHidden) needs nothing here:
        // devices are picked up by ControllerInput's device listener and the key dispatch path.
        if (::flexControls.isInitialized) flexControls.refreshTheme()
    }
    override fun onStart() { super.onStart(); foldObserver.start() }
    override fun onStop() { foldObserver.stop(); super.onStop() }
    override fun surfaceCreated(holder: SurfaceHolder) { surfaceVersion.incrementAndGet() }
    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit
    override fun surfaceDestroyed(holder: SurfaceHolder) {
        surfaceVersion.incrementAndGet(); releaseAll(); cover.visibility = View.VISIBLE
        // A fold can recreate the Surface without changing the authenticated session.
        // The worker waits at most three seconds, then recreates only its decoder.
    }
    override fun onResume() {
        super.onResume(); foreground = true; ui.removeCallbacks(backgroundTimeout)
        startAudio()
        if(startVoiceWhenResumed && state.current(microphoneToken) && state.ready(microphoneToken)) { startVoiceWhenResumed = false; voice.start(voiceDraft) }
        if (approvalBrowserToken != 0L && android.os.SystemClock.elapsedRealtime() >= approvalDeadline) {
            stopSession("Tailscale approval timed out"); return
        }
        if (approvalExcursion) {
            approvalExcursion = false
            val token = approvalBrowserToken
            if (state.current(token) && !state.ready(token) && android.os.SystemClock.elapsedRealtime() < approvalDeadline) {
                approvalUrl?.let { showApproval(token,it) }
            }
        }
    }
    override fun onPause() {
        // Neutral pad state goes out while still foreground; afterwards nothing is forwarded.
        controllers.releaseAll(); foreground = false; cancelImport(); voice.cancel()
        // Desktop audio goes silent at once and the host capture stops; onResume restarts it.
        stopAudio("Sigil left the foreground (onPause)")
        if(!microphonePermission) flexControls.closeDictation()
        releaseAll()
        if (!(microphonePermission && state.current(microphoneToken)) && !(approvalExcursion && state.current(approvalBrowserToken) && !state.ready(approvalBrowserToken))) {
            ui.removeCallbacks(backgroundTimeout); ui.postDelayed(backgroundTimeout,1500)
        }
        super.onPause()
    }
    override fun onDestroy() { ui.removeCallbacks(backgroundTimeout); voice.cancel(); ui.removeCallbacks(microphoneTimeout); ui.removeCallbacks(desktopRefresh); trustDialog?.dismiss(); clearApproval(); connectionDialog?.dismiss(); diagnosticsDialog?.dismiss(); ui.removeCallbacks(resize); controllers.stop(); endAudio("the activity was destroyed"); stopSession("Disconnected"); super.onDestroy() }
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // Android drops pointer capture with focus; game mouse stays on and recaptures when focus returns.
        if (!hasFocus) { releaseAll(); controllers.releaseAll() } else ui.post { captureMouse() }
    }
    companion object {
        /** Background lookups that never interrupt the user with a message. */
        private val QUIET = setOf(1,16,17)
        private const val WHEEL_STEP = 15f
        private const val CLASSIFICATION_MULTI_FINGER_SWIPE = 4
        private val MOUSE_BUTTONS = listOf(MotionEvent.BUTTON_PRIMARY to 272,MotionEvent.BUTTON_SECONDARY to 273,MotionEvent.BUTTON_TERTIARY to 274)
        private val shortcutKeys = listOf("Esc" to 1,"Tab" to 15,"Ctrl" to 29,"Alt" to 56,"Super" to 125,"Right" to 273)
        private val keyMap = buildMap<Int,Int> {
            val letters = intArrayOf(30,48,46,32,18,33,34,35,23,36,37,38,50,49,24,25,16,19,31,20,22,47,17,45,21,44)
            letters.forEachIndexed { i,c -> put(KeyEvent.KEYCODE_A+i,c) }
            for (i in 0..8) put(KeyEvent.KEYCODE_1+i,2+i)
            put(KeyEvent.KEYCODE_0,11)
            putAll(mapOf(KeyEvent.KEYCODE_ENTER to 28,KeyEvent.KEYCODE_DEL to 14,KeyEvent.KEYCODE_SPACE to 57,KeyEvent.KEYCODE_TAB to 15,KeyEvent.KEYCODE_ESCAPE to 1,KeyEvent.KEYCODE_CTRL_LEFT to 29,KeyEvent.KEYCODE_CTRL_RIGHT to 97,KeyEvent.KEYCODE_ALT_LEFT to 56,KeyEvent.KEYCODE_ALT_RIGHT to 100,KeyEvent.KEYCODE_SHIFT_LEFT to 42,KeyEvent.KEYCODE_SHIFT_RIGHT to 54,KeyEvent.KEYCODE_META_LEFT to 125,KeyEvent.KEYCODE_DPAD_UP to 103,KeyEvent.KEYCODE_DPAD_DOWN to 108,KeyEvent.KEYCODE_DPAD_LEFT to 105,KeyEvent.KEYCODE_DPAD_RIGHT to 106,KeyEvent.KEYCODE_FORWARD_DEL to 111,KeyEvent.KEYCODE_MOVE_HOME to 102,KeyEvent.KEYCODE_MOVE_END to 107,KeyEvent.KEYCODE_PAGE_UP to 104,KeyEvent.KEYCODE_PAGE_DOWN to 109,KeyEvent.KEYCODE_MINUS to 12,KeyEvent.KEYCODE_EQUALS to 13,KeyEvent.KEYCODE_LEFT_BRACKET to 26,KeyEvent.KEYCODE_RIGHT_BRACKET to 27,KeyEvent.KEYCODE_BACKSLASH to 43,KeyEvent.KEYCODE_SEMICOLON to 39,KeyEvent.KEYCODE_APOSTROPHE to 40,KeyEvent.KEYCODE_GRAVE to 41,KeyEvent.KEYCODE_COMMA to 51,KeyEvent.KEYCODE_PERIOD to 52,KeyEvent.KEYCODE_SLASH to 53))
            // Linux evdev KEY_* codes (input-event-codes.h). F1-F10 are 59-68, F11/F12 87/88.
            for (i in 0..9) put(KeyEvent.KEYCODE_F1+i,59+i)
            put(KeyEvent.KEYCODE_F11,87); put(KeyEvent.KEYCODE_F12,88)
            putAll(mapOf(KeyEvent.KEYCODE_META_RIGHT to 126,KeyEvent.KEYCODE_CAPS_LOCK to 58,KeyEvent.KEYCODE_INSERT to 110,
                KeyEvent.KEYCODE_SYSRQ to 99,KeyEvent.KEYCODE_SCROLL_LOCK to 70,KeyEvent.KEYCODE_BREAK to 119,
                // The PC context-menu key is KEY_COMPOSE on Linux; Android reports it as Menu.
                KeyEvent.KEYCODE_MENU to 127,KeyEvent.KEYCODE_NUM_LOCK to 69))
            // Keypad: KP7 71, KP8 72, KP9 73, KP4 75, KP5 76, KP6 77, KP1 79, KP2 80, KP3 81, KP0 82.
            intArrayOf(82,79,80,81,75,76,77,71,72,73).forEachIndexed { i,c -> put(KeyEvent.KEYCODE_NUMPAD_0+i,c) }
            putAll(mapOf(KeyEvent.KEYCODE_NUMPAD_DOT to 83,KeyEvent.KEYCODE_NUMPAD_DIVIDE to 98,KeyEvent.KEYCODE_NUMPAD_MULTIPLY to 55,
                KeyEvent.KEYCODE_NUMPAD_SUBTRACT to 74,KeyEvent.KEYCODE_NUMPAD_ADD to 78,KeyEvent.KEYCODE_NUMPAD_ENTER to 96,
                KeyEvent.KEYCODE_NUMPAD_EQUALS to 117,KeyEvent.KEYCODE_NUMPAD_COMMA to 121,
                KeyEvent.KEYCODE_NUMPAD_LEFT_PAREN to 179,KeyEvent.KEYCODE_NUMPAD_RIGHT_PAREN to 180))
            // JIS and ISO extras found on standard non-US keyboards.
            putAll(mapOf(KeyEvent.KEYCODE_ZENKAKU_HANKAKU to 85,KeyEvent.KEYCODE_RO to 89,KeyEvent.KEYCODE_HENKAN to 92,
                KeyEvent.KEYCODE_KATAKANA_HIRAGANA to 93,KeyEvent.KEYCODE_MUHENKAN to 94,KeyEvent.KEYCODE_YEN to 124))
        }
    }
}
