package dev.omarchy.gliff

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.view.*
import android.widget.*
import kotlin.math.abs
import kotlin.math.hypot

/** Lower control deck: side rails with remote actions around a keyboard or trackpad, plus dictation. */
class LaptopControls(
    context: Context,private val ready: () -> Boolean,
    private val move: (Float,Float,Int) -> Unit,
    private val button: (Int,Boolean,String) -> Unit,
    private val axis: (Int,Double,Boolean) -> Unit,
    private val key: (Int,Boolean,String) -> Unit,
    private val release: () -> Unit,private val text: () -> Unit,
    private val layoutChanged: (Boolean) -> Unit,
    private val remote: (Int,String) -> Boolean,
    private val refresh: () -> Unit,private val displays: () -> Unit,
    private val connection: () -> Unit,
    private val startVoice: (String) -> Unit,private val cancelVoice: () -> Unit,
    private val viewport: (Float,Float,Float) -> Unit,
    private val notice: (String) -> Unit,
    private val disconnect: () -> Unit,private val fullscreen: () -> Unit,
    private val appearance: () -> Unit,private val zoom: () -> Unit,
    private val hide: () -> Unit,
    /** Game mouse: hardware mouse captured, mouse and trackpad send relative motion. */
    private val gameMouse: () -> Boolean = { false },
    private val toggleGameMouse: () -> Unit = {},
    /** Desktop audio preference (on/off) and its current state as menu detail text. */
    private val desktopAudio: () -> Boolean = { false },
    private val desktopAudioDetail: () -> String = { "" },
    private val toggleDesktopAudio: () -> Unit = {},
    /** The one Display choice (Mirror fit/fill, Phone-sized screen): current title and the picker. */
    private val displayDetail: () -> String = { "" },
    private val chooseDisplay: () -> Unit = {},
    /** Stream quality ceiling: current title and the picker. */
    private val qualityDetail: () -> String = { "" },
    private val chooseQuality: () -> Unit = {},
    /** This session's phone-sized output name, or null when mirroring or unknown. */
    private val phoneScreen: () -> String? = { null }
) : LinearLayout(context) {
    private val preferences = context.getSharedPreferences("controls",Context.MODE_PRIVATE)
    private var theme = DeckTheme.of(context)
    private val leading = LinearLayout(context)
    private val trailing = LinearLayout(context)
    private val strip = LinearLayout(context)
    private val center = LinearLayout(context)
    private val body = FrameLayout(context)
    private val padArea = FrameLayout(context)
    private val keyboardArea = LinearLayout(context)
    private val dock = HorizontalScrollView(context)
    private val dockApps = LinearLayout(context)
    private val shortcuts = LinearLayout(context)
    private val gapCluster = LinearLayout(context)
    private val keyboardHolder = FrameLayout(context)
    private var gap: android.graphics.Rect? = null
    private val keyboard: LaptopKeyboard
    private val battery = TextView(context)
    private val pad = Pad(context)
    private val dictation = FrameLayout(context)
    private val voicePanel = LinearLayout(context)
    private val voiceButtons = LinearLayout(context)
    private val transcript = TextView(context)
    private val speechStatus = TextView(context)
    private var insert: KeyView? = null
    private var settingsKey: View = this
    private var volumeKey: View = this
    private var brightnessKey: View = this
    private var appearanceKey: View = this
    private var modeKey: KeyView? = null
    private var micKey: KeyView? = null
    private var textDraft = ""
    private val textHistory = ArrayDeque<String>()
    private var listening = false
    private var keyboardSelected = false
    private var tabletop = false
    private var manual = false
    private var wide: Boolean? = null
    private var insertEnabled = false
    private var desktop: RemoteDesktopState? = null
    private val icons = HashMap<String,android.graphics.Bitmap?>()
    private val labels = HashMap<String,String>()
    private fun dp(n: Int) = (n*resources.displayMetrics.density).toInt()
    private fun shape(color: Int,radius: Int = 12) = GradientDrawable().apply { setColor(color); cornerRadius = dp(radius).toFloat() }
    private fun control(kind: Int,glyph: String?,description: String,label: String = "",run: () -> Unit) = KeyView(context,theme,kind).apply {
        if (glyph != null) icon = DeckIcon(glyph,resources.displayMetrics.density)
        this.label = label; textSp = 12.5f; contentDescription = description; tooltipText = description
        if (kind != KeyView.KEY) radiusDp = 100f
        setOnClickListener { performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); run() }
    }
    init {
        orientation = VERTICAL; isClickable = true; setPadding(dp(12),dp(10),dp(12),dp(12))
        leading.isClickable = true; trailing.isClickable = true; strip.isClickable = true; center.isClickable = true
        strip.gravity = Gravity.CENTER_VERTICAL
        dock.isClickable = true; dock.isHorizontalScrollBarEnabled = false; dock.isFillViewport = true; dock.addView(dockApps)
        dockApps.gravity = Gravity.CENTER_VERTICAL
        body.isClickable = true
        padArea.isClickable = true; padArea.addView(pad,FrameLayout.LayoutParams(-1,-1))
        body.addView(padArea,FrameLayout.LayoutParams(-1,-1))
        keyboardArea.orientation = VERTICAL; keyboardArea.isClickable = true; keyboardArea.visibility = GONE
        val shortcutRow = HorizontalScrollView(context).apply { isFillViewport = true; isHorizontalScrollBarEnabled = false; addView(shortcuts,FrameLayout.LayoutParams(-1,-1)) }
        keyboardArea.addView(shortcutRow,LayoutParams(-1,dp(40)))
        // In the split layout the centre gap carries the deck's own buttons, so the side rails
        // can go and the keys get the full width.
        gapCluster.orientation = VERTICAL; gapCluster.gravity = Gravity.CENTER; gapCluster.visibility = GONE
        keyboardHolder.clipChildren = false; keyboardHolder.clipToPadding = false
        keyboard = LaptopKeyboard(context,ready,key,release,text,{ split -> if (wide != null) buildRails(); layoutChanged(split) },theme) { rect -> gap = rect; placeGap() }
        keyboardHolder.addView(keyboard,FrameLayout.LayoutParams(-1,-1)); keyboardHolder.addView(gapCluster,FrameLayout.LayoutParams(0,0))
        keyboardArea.addView(keyboardHolder,LayoutParams(-1,0,1f))
        body.addView(keyboardArea,FrameLayout.LayoutParams(-1,-1))
        // Dictation drops over the top of the keyboard as a dark fade; the keys stay visible
        // underneath but the overlay consumes their touches until it is closed.
        dictation.isClickable = true; dictation.visibility = GONE
        dictation.background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,intArrayOf(0xf70a0a0c.toInt(),0xee0a0a0c.toInt(),0x000a0a0c)).apply { cornerRadius = dp(18).toFloat() }
        voicePanel.orientation = VERTICAL; voicePanel.setPadding(dp(18),dp(10),dp(14),0)
        speechStatus.apply { text = "Dictation"; textSize = 12f; gravity = Gravity.CENTER_VERTICAL; setTextColor(0xff9d9da6.toInt()); typeface = Typeface.create("sans-serif-medium",Typeface.NORMAL) }
        voicePanel.addView(speechStatus,LayoutParams(-1,dp(22)))
        transcript.apply { textSize = 20f; setTextColor(Color.WHITE); setHintTextColor(0xff7c7c86.toInt()); setPadding(0,dp(2),0,dp(8)); hint = "Speak, then insert. Swipe left to delete a word." }
        var swipeX = 0f
        transcript.setOnTouchListener { _,e -> when(e.actionMasked) { MotionEvent.ACTION_DOWN -> { swipeX = e.x; true }; MotionEvent.ACTION_UP -> { if(e.x-swipeX < -dp(60)) deleteWord(); true }; else -> true } }
        voicePanel.addView(ScrollView(context).apply { addView(transcript) },LayoutParams(-1,0,1f))
        voiceButtons.gravity = Gravity.END or Gravity.CENTER_VERTICAL
        voicePanel.addView(voiceButtons,LayoutParams(-1,dp(46)))
        voicePanel.addView(View(context),LayoutParams(-1,0,0.8f))
        dictation.addView(voicePanel,FrameLayout.LayoutParams(-1,-1)); body.addView(dictation,FrameLayout.LayoutParams(-1,-1))
        battery.apply { gravity = Gravity.CENTER; textSize = 11f; typeface = Typeface.create("sans-serif-medium",Typeface.NORMAL); contentDescription = "Remote battery unavailable" }
        applyTheme(); arrange(true)
    }
    /** Re-read the saved or system appearance and repaint every deck control. Sessions are unaffected. */
    fun refreshTheme() = applyTheme()
    private fun applyTheme() {
        theme = DeckTheme.of(context)
        background = shape(theme.deck,28)
        keyboard.setTheme(theme)
        battery.setTextColor(theme.onDeck)
        voiceButtons.removeAllViews()
        fun round(view: View,width: Int = 46) = voiceButtons.addView(view,LayoutParams(dp(width),dp(40)).apply { marginStart = dp(8) })
        round(control(KeyView.RAIL,"undo","Undo dictation edit") { cancelVoice(); if (textHistory.isNotEmpty()) { textDraft = textHistory.removeLast(); transcript.text = textDraft } })
        round(control(KeyView.RAIL,"close","Close dictation") { closeDictation() })
        insert = control(KeyView.ACCENT,"return","Insert dictated text into remote app","Insert") {
            if (textDraft.isNotBlank() && ready()) {
                cancelVoice(); setListening(false)
                if (remote(15,textDraft)) { setInsertEnabled(false); speechStatus.text = "Inserting…" }
            }
        }.also { it.isEnabled = insertEnabled; round(it,112) }
        rebuildShortcuts(); updateDock(); pad.invalidate()
        if (wide != null) buildRails()
        appearance()
    }
    private fun setInsertEnabled(enabled: Boolean) { insertEnabled = enabled; insert?.isEnabled = enabled }
    private fun setListening(active: Boolean) { listening = active; micKey?.let { it.fill = if (active) theme.danger else theme.accent } }
    private fun arrange(nowWide: Boolean) {
        if (wide == nowWide) return
        wide = nowWide
        removeAllViews(); center.removeAllViews()
        for (view in listOf<View>(leading,trailing,body)) (view.parent as? ViewGroup)?.removeView(view)
        addView(strip,LayoutParams(-1,dp(38)).apply { bottomMargin = dp(8) })
        if (nowWide) {
            // Short, wide panes keep the keys full height: zoom and overview move to a left
            // rail, dictation and the mode switch to a right rail.
            center.orientation = HORIZONTAL; leading.orientation = VERTICAL; trailing.orientation = VERTICAL
            center.addView(leading,LayoutParams(dp(48),-1)); center.addView(body,LayoutParams(0,-1,1f).apply { setMargins(dp(8),0,dp(8),0) }); center.addView(trailing,LayoutParams(dp(54),-1))
        } else {
            center.orientation = VERTICAL; leading.orientation = HORIZONTAL; trailing.orientation = HORIZONTAL
            val bar = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL; isClickable = true }
            bar.addView(leading,LayoutParams(-2,-1)); bar.addView(View(context),LayoutParams(0,1,1f)); bar.addView(trailing,LayoutParams(-2,-1))
            center.addView(body,LayoutParams(-1,0,1f)); center.addView(bar,LayoutParams(-1,dp(50)).apply { topMargin = dp(8) })
        }
        addView(center,LayoutParams(-1,0,1f))
        buildRails()
    }
    /** True when the deck's buttons live in the split keyboard's centre gap instead of side rails. */
    private fun inGap() = wide == true && keyboardSelected && keyboard.name() == "Split"
    private fun placeGap() {
        val rect = gap
        if (rect == null || !inGap() || rect.width() <= 0 || rect.height() <= 0) { gapCluster.visibility = GONE; return }
        // Lay the buttons out at their natural height, centred on the gap, then shrink them to fit
        // when the deck is short; laying out inside a too-small box would clip the last row.
        val needed = dp(162); val height = maxOf(rect.height(),needed); val top = rect.top-(height-rect.height())/2
        val params = gapCluster.layoutParams as FrameLayout.LayoutParams
        if (params.width != rect.width() || params.height != height || params.leftMargin != rect.left || params.topMargin != top)
            gapCluster.layoutParams = FrameLayout.LayoutParams(rect.width(),height).apply { leftMargin = rect.left; topMargin = top }
        val fit = minOf(1f,rect.height()/needed.toFloat(),rect.width()/dp(128).toFloat())
        gapCluster.scaleX = fit; gapCluster.scaleY = fit
        gapCluster.visibility = VISIBLE
    }
    private fun buildRails() {
        val column = wide == true
        val central = inGap()
        leading.removeAllViews(); trailing.removeAllViews(); strip.removeAllViews(); gapCluster.removeAllViews()
        (dock.parent as? ViewGroup)?.removeView(dock); (battery.parent as? ViewGroup)?.removeView(battery)
        fun pill(view: View,last: Boolean = false) = strip.addView(view,LayoutParams(dp(48),dp(34)).apply { if (!last) marginEnd = dp(6) })
        val settings = control(KeyView.RAIL,"settings","Control settings") { settings() }; settingsKey = settings
        pill(settings); pill(control(KeyView.RAIL,"display","Switch remote display") { displays() })
        strip.addView(dock,LayoutParams(0,-1,1f).apply { marginEnd = dp(6) })
        strip.addView(battery,LayoutParams(-2,-1).apply { marginEnd = dp(8) })
        val brightness = control(KeyView.RAIL,"brightness_up","Remote brightness") { brightness() }; brightnessKey = brightness; pill(brightness)
        val volume = control(KeyView.RAIL,"volume","Remote volume") { volume() }; volumeKey = volume; pill(volume)
        val appearancePill = control(KeyView.RAIL,"appearance","Deck appearance") { cycleAppearance() }; appearanceKey = appearancePill; pill(appearancePill,true)
        val zoomKey = control(KeyView.RAIL,"zoom","Zoom the desktop; hold for display options") { if (ready()) zoom() else notice("Connect first") }
            .apply { setOnLongClickListener { performHapticFeedback(HapticFeedbackConstants.LONG_PRESS); chooseDisplay(); true } }
        val overview = control(KeyView.RAIL,"overview","Workspaces and open apps") { overview() }
        val mode = control(KeyView.RAIL,"keyboard","Switch to keyboard") { selectKeyboard(!keyboardSelected) }.apply { vertical = column && !central; textSp = 13.5f }; modeKey = mode
        val mic = control(KeyView.ACCENT,"mic","Start dictation") { openDictation() }; micKey = mic
        val pinned = manual && !tabletop
        leading.visibility = if (central) GONE else VISIBLE; trailing.visibility = if (central) GONE else VISIBLE
        if (central) {
            // Mic on top, then two rows of icon buttons, centred between the two key clusters.
            fun line(vararg views: View) = LinearLayout(context).apply {
                gravity = Gravity.CENTER
                views.forEach { addView(it,LayoutParams(dp(52),dp(42)).apply { setMargins(dp(5),0,dp(5),0) }) }
            }
            gapCluster.addView(mic,LayoutParams(dp(72),dp(48)).apply { bottomMargin = dp(10) })
            gapCluster.addView(line(zoomKey,overview),LayoutParams(-2,-2).apply { bottomMargin = dp(10) })
            gapCluster.addView(if (pinned) line(mode,control(KeyView.RAIL,"down","Hide controls") { hide() }) else line(mode),LayoutParams(-2,-2))
        } else if (column) {
            fun slot(length: Int) = LayoutParams(-1,dp(length)).apply { bottomMargin = dp(8) }
            leading.addView(zoomKey,slot(48)); leading.addView(overview,slot(48))
            trailing.addView(mic,slot(54)); trailing.addView(mode,slot(124))
            if (pinned) { trailing.addView(View(context),LayoutParams(-1,0,1f)); trailing.addView(control(KeyView.RAIL,"down","Hide controls") { hide() },LayoutParams(-1,dp(44))) }
        } else {
            fun slot(length: Int) = LayoutParams(dp(length),-1).apply { setMargins(dp(3),dp(3),dp(3),dp(3)) }
            leading.addView(zoomKey,slot(56)); leading.addView(overview,slot(56))
            if (pinned) leading.addView(control(KeyView.RAIL,"down","Hide controls") { hide() },slot(56))
            trailing.addView(mode,slot(136)); trailing.addView(mic,slot(68))
        }
        setListening(listening); updateMode(); placeGap()
    }
    override fun onSizeChanged(w: Int,h: Int,oldw: Int,oldh: Int) {
        super.onSizeChanged(w,h,oldw,oldh)
        val nowWide = w >= dp(560)
        if (nowWide != wide) post { arrange(nowWide) }
    }
    fun setPosture(tabletop: Boolean,manual: Boolean) { val changed = this.tabletop != tabletop || this.manual != manual; this.tabletop = tabletop; this.manual = manual; if (changed && wide != null) buildRails() else updateMode() }
    /** Dictation requested from outside the deck, for example a floating button over a flat desktop. */
    fun startDictation() { if (!listening) openDictation() }
    /** First open window class that still needs an icon lookup, or null when none is outstanding. */
    fun missingIcon(): String? = desktop?.apps?.map { it.app }?.firstOrNull { it !in icons && ICON_CLASS.matches(it) }
    fun setIcon(name: String,bitmap: android.graphics.Bitmap?,label: String = "") { if (icons.size < 96 || name in icons) { icons[name] = bitmap; if (label.isNotBlank()) labels[name] = label; if (bitmap != null || label.isNotBlank()) updateDock() } }
    fun iconResolved(name: String) { if (name !in icons) setIcon(name,null) }
    fun setSource(manual: Boolean) = setPosture(!manual,manual)
    fun keyboardLayoutName() = keyboard.name()
    fun showKeyboardSettings(anchor: View) = keyboard.showSettings(anchor)
    fun resetInputs() { keyboard.resetInputs(); pad.reset() }
    fun applyRemoteState(state: RemoteDesktopState) {
        if (DeckTheme.acceptRemote(context,state.theme) && DeckTheme.mode(context) == DeckTheme.OMARCHY) applyTheme()
        desktop = state; battery.text = state.battery ?: ""; battery.contentDescription = state.battery?.let { "Remote battery $it" } ?: "Remote battery unavailable"
        updateDock(); setInsertEnabled("text" in state.capabilities && textDraft.isNotBlank())
    }
    fun clearRemoteState() { desktop = null; updateDock(); battery.text = ""; battery.contentDescription = "Remote battery unavailable"; closeDictation() }
    fun onVoiceResult(value: String,recording: Boolean,error: String?) { textDraft = value; transcript.text = value; setListening(recording); speechStatus.text = error ?: if(recording) "Listening…" else "Dictation"; setInsertEnabled(value.isNotBlank() && desktop?.capabilities?.contains("text") == true) }
    fun insertionFinished(success: Boolean,error: String?) { setInsertEnabled(true); if(success) { textDraft = ""; transcript.text = ""; closeDictation() } else speechStatus.text = error ?: "Text was not inserted" }
    fun hasDictation() = dictation.visibility == VISIBLE
    fun closeDictation() { cancelVoice(); setListening(false); dictation.animate().cancel(); dictation.visibility = GONE; textDraft = ""; transcript.text = ""; textHistory.clear() }
    private fun openDictation() {
        if (!ready()) { notice("Connect before dictating"); return }
        if(listening) { cancelVoice(); setListening(false); speechStatus.text = "Dictation"; return }
        release(); textHistory.clear(); textHistory.addLast(textDraft); transcript.text = textDraft
        if (dictation.visibility != VISIBLE) { dictation.visibility = VISIBLE; dictation.alpha = 0f; dictation.translationY = -dp(12).toFloat(); dictation.animate().alpha(1f).translationY(0f).setDuration(180).start() }
        setInsertEnabled(textDraft.isNotBlank() && desktop?.capabilities?.contains("text") == true); speechStatus.text = "Dictation"; startVoice(textDraft)
    }
    private fun deleteWord() { cancelVoice(); setListening(false); textHistory.addLast(textDraft); if(textHistory.size > 20) textHistory.removeFirst(); textDraft = textDraft.trimEnd().replace(Regex("\\S+\\s*$"),"").trimEnd(); transcript.text = textDraft; speechStatus.text = "Dictation" }
    private fun selectKeyboard(show: Boolean) {
        if(keyboardSelected == show) return
        release(); closeDictation(); keyboardSelected = show
        val leaving = if(show) padArea else keyboardArea; val entering = if(show) keyboardArea else padArea
        leaving.animate().cancel(); entering.animate().cancel()
        // Commit the actual mode independently of animator completion/cancellation.
        leaving.visibility = GONE; leaving.alpha = 1f
        entering.visibility = VISIBLE; entering.alpha = 0f
        entering.scaleX = 0.97f; entering.scaleY = 0.97f
        entering.animate().scaleX(1f).scaleY(1f).alpha(1f).setDuration(180).start()
        if (wide != null) buildRails() else updateMode()
        refresh()
    }
    private fun updateMode() {
        modeKey?.apply {
            val target = if (keyboardSelected) "trackpad" else "keyboard"
            icon = DeckIcon(target,resources.displayMetrics.density)
            label = if (inGap()) "" else target.replaceFirstChar { it.uppercase() }
            contentDescription = "Switch to $target"; tooltipText = contentDescription
        }
    }
    private fun cycleAppearance() = appearanceMenu(appearanceKey)
    private fun appearanceMenu(anchor: View) {
        val current = DeckTheme.mode(context); val desktopTheme = DeckTheme.remoteName(context)
        fun choice(title: String,mode: String,detail: String = "") = DeckUi.Item(title,"appearance",detail = detail,checked = current == mode) {
            preferences.edit().putString("deck_theme",mode).apply(); applyTheme()
        }
        DeckUi.menu(anchor,listOf(
            choice("Follow Omarchy theme",DeckTheme.OMARCHY,desktopTheme.ifBlank { "Uses the desktop's theme once connected" }),
            choice("Follow phone",DeckTheme.AUTO,"Dark or light with the system"),
            choice("Graphite",DeckTheme.DARK), choice("Aluminium",DeckTheme.LIGHT)))
    }
    private fun brightness() = DeckUi.menu(brightnessKey,listOf(
        DeckUi.Item("Brightness up","brightness_up") { invoke(12,"brightness") },
        DeckUi.Item("Brightness down","brightness_down") { invoke(13,"brightness") }))
    private fun settings() {
        val items = ArrayList<DeckUi.Item>()
        items += DeckUi.Item("Keyboard layout","keyboard",detail = keyboard.name()) { keyboard.showSettings(settingsKey) }
        items += DeckUi.Item("Typing feedback","volume") { keyboard.showFeedbackSettings() }
        items += DeckUi.Item("Appearance","appearance",detail = when (DeckTheme.mode(context)) { DeckTheme.OMARCHY -> "Omarchy theme"; DeckTheme.DARK -> "Graphite"; DeckTheme.LIGHT -> "Aluminium"; else -> "Follows phone" }) { appearanceMenu(settingsKey) }
        items += displayItem()
        items += qualityItem()
        items += gameMouseItem()
        items += desktopAudioItem()
        items += DeckUi.Item("Search apps and controls","search") { overview() }
        items += DeckUi.Item("Fullscreen","fullscreen") { fullscreen() }
        items += DeckUi.Item("Connections","display") { connection() }
        items += DeckUi.Item("Disconnect","close",danger = true) { disconnect() }
        DeckUi.menu(settingsKey,items)
    }
    private fun displayItem() = DeckUi.Item("Display","display",detail = displayDetail()) { chooseDisplay() }
    private fun qualityItem() = DeckUi.Item("Stream quality","zoom",detail = qualityDetail()) { chooseQuality() }
    private fun desktopAudioItem() = desktopAudio().let { on ->
        DeckUi.Item("Desktop audio","volume",detail = desktopAudioDetail(),checked = on) { toggleDesktopAudio() }
    }
    private fun gameMouseItem() = gameMouse().let { on ->
        DeckUi.Item("Game mouse","mouse",detail = if (on) "On · mouse captured; tap to release" else "Off · for games that lock the pointer",checked = on) { toggleGameMouse() }
    }
    private fun invoke(kind: Int,capability: String? = null) {
        if (!ready()) { notice("Connect first"); return }
        if (capability != null && desktop?.capabilities?.contains(capability) != true) { notice("${capability.replaceFirstChar { it.uppercase() }} is unavailable on this host"); return }
        remote(kind,"")
    }
    private fun volume() = DeckUi.menu(volumeKey,listOf(
        DeckUi.Item("Volume up","volume_up") { invoke(6,"volume") },
        DeckUi.Item("Volume down","volume_down") { invoke(7,"volume") },
        DeckUi.Item("Mute","mute") { invoke(8,"volume") }))
    private fun chord(code: Int) { if(ready()) { key(29,true,"laptop-shortcut"); key(code,true,"laptop-shortcut"); key(code,false,"laptop-shortcut"); key(29,false,"laptop-shortcut") } }
    private fun rebuildShortcuts() {
        shortcuts.removeAllViews()
        val gap = (3.5f*resources.displayMetrics.density).toInt()
        fun shortcut(glyph: String?,description: String,label: String = "",run: () -> Unit) {
            shortcuts.addView(control(KeyView.KEY,glyph,description,label,run).apply { muted = true; textSp = 11.5f; minimumWidth = dp(40) },LayoutParams(0,-1,1f).apply { setMargins(gap,gap,gap,gap) })
        }
        shortcut(null,"Escape","esc") { if(ready()) { key(1,true,"laptop-esc"); key(1,false,"laptop-esc") } }
        shortcut("brightness_down","Brightness down") { invoke(13,"brightness") }; shortcut("brightness_up","Brightness up") { invoke(12,"brightness") }
        shortcut("overview","Workspace overview") { overview() }; shortcut("search","Remote launcher") { invoke(14,"launcher") }
        shortcut("undo","Undo") { chord(44) }; shortcut("copy","Copy") { chord(46) }; shortcut("paste","Paste") { chord(47) }
        shortcut("previous","Previous media") { invoke(11,"media") }; shortcut("play","Play or pause media") { invoke(9,"media") }; shortcut("next","Next media") { invoke(10,"media") }
        shortcut("mute","Mute") { invoke(8,"volume") }; shortcut("volume_down","Volume down") { invoke(7,"volume") }; shortcut("volume_up","Volume up") { invoke(6,"volume") }
    }
    private fun updateDock() {
        dockApps.removeAllViews()
        val apps = desktop?.apps.orEmpty()
        if(apps.isEmpty()) {
            dockApps.addView(TextView(context).apply {
                text = if (desktop == null) "Open apps appear here once connected" else "No open windows"
                textSize = 12f; setTextColor(theme.onDeck); alpha = 0.75f; gravity = Gravity.CENTER_VERTICAL; setPadding(dp(8),0,dp(8),0)
                setOnClickListener { refresh() }
            },LayoutParams(-2,-1))
            return
        }
        apps.forEach { app ->
            // The host supplies window class/title, not icon artwork. Keep the monogram honest.
            val name = app.app.ifBlank { "Window" }
            // Prefer the host's desktop-entry name. Otherwise use the last part of a reverse-DNS
            // class, skipping generic endings such as "native" so com.example.native reads "example".
            val parts = name.split('.').filter { it.isNotBlank() }
            val guessed = (if (parts.size > 1 && parts.last().lowercase() in GENERIC) parts[parts.size-2] else parts.lastOrNull()) ?: name
            val shortName = labels[name] ?: guessed
            val words = shortName.split(Regex("[\\s_-]+")).filter { it.isNotBlank() }
            val initials = if(words.size > 1) words.take(2).joinToString("") { it.take(1) } else shortName.take(2)
            val description = if(app.title.isBlank()) name else "$name: ${app.title}"
            val hue = ((name.hashCode()%360)+360)%360
            val chip = LinearLayout(context).apply {
                gravity = Gravity.CENTER_VERTICAL; setPadding(dp(4),0,dp(12),0); isClickable = true; isFocusable = true
                contentDescription = description; tooltipText = description
                background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(theme.railDown),shape(theme.rail,17),null)
                setOnClickListener { performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); if(ready()) remote(2,app.address) }
            }
            val artwork = icons[name]
            if (artwork != null) chip.addView(ImageView(context).apply { setImageBitmap(artwork); scaleType = ImageView.ScaleType.FIT_CENTER },LayoutParams(dp(26),dp(26)))
            else chip.addView(TextView(context).apply {
                text = initials.uppercase(); textSize = 11f; gravity = Gravity.CENTER; setTextColor(Color.WHITE); typeface = Typeface.DEFAULT_BOLD
                background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,intArrayOf(Color.HSVToColor(floatArrayOf(hue.toFloat(),0.5f,0.86f)),Color.HSVToColor(floatArrayOf(hue.toFloat(),0.62f,0.62f)))).apply { cornerRadius = dp(13).toFloat() }
            },LayoutParams(dp(26),dp(26)))
            chip.addView(TextView(context).apply {
                text = shortName; textSize = 12.5f; setTextColor(theme.railIcon); isSingleLine = true; ellipsize = android.text.TextUtils.TruncateAt.END
                maxWidth = dp(112); setPadding(dp(8),0,0,0); typeface = Typeface.create("sans-serif-medium",Typeface.NORMAL)
            })
            dockApps.addView(chip,LayoutParams(-2,dp(34)).apply { marginEnd = dp(6) })
        }
    }
    private var hostApps: List<Pair<String,String>> = emptyList()
    private var paletteRefresh: (() -> Unit)? = null
    /** Launchable desktop applications, as (desktop-entry id, name), fetched on demand. */
    fun setHostApps(apps: List<Pair<String,String>>) { hostApps = apps; paletteRefresh?.invoke() }
    private fun displayName(windowClass: String): String {
        val name = windowClass.ifBlank { "Window" }
        val parts = name.split('.').filter { it.isNotBlank() }
        val guessed = (if (parts.size > 1 && parts.last().lowercase() in GENERIC) parts[parts.size-2] else parts.lastOrNull()) ?: name
        return labels[name] ?: guessed
    }
    private fun controlItems() = listOf(
        DeckUi.Item("Volume up","volume_up") { invoke(6,"volume") }, DeckUi.Item("Volume down","volume_down") { invoke(7,"volume") }, DeckUi.Item("Mute","mute") { invoke(8,"volume") },
        DeckUi.Item("Brightness up","brightness_up") { invoke(12,"brightness") }, DeckUi.Item("Brightness down","brightness_down") { invoke(13,"brightness") },
        DeckUi.Item("Play or pause","play") { invoke(9,"media") }, DeckUi.Item("Next track","next") { invoke(10,"media") }, DeckUi.Item("Previous track","previous") { invoke(11,"media") },
        DeckUi.Item("Desktop launcher","search") { invoke(14,"launcher") }, displayItem(), qualityItem(), DeckUi.Item("Switch monitor","display") { displays() },
        DeckUi.Item("Zoom desktop","zoom") { if (ready()) zoom() }, gameMouseItem(), desktopAudioItem(), DeckUi.Item("Keyboard layout","keyboard",detail = keyboard.name()) { keyboard.showSettings(settingsKey) },
        DeckUi.Item("Typing feedback","volume") { keyboard.showFeedbackSettings() }, DeckUi.Item("Deck appearance","appearance") { appearanceMenu(settingsKey) },
        DeckUi.Item("Fullscreen","fullscreen") { fullscreen() }, DeckUi.Item("Connections","display") { connection() }, DeckUi.Item("Disconnect","close",danger = true) { disconnect() })
    /** One search box over open windows, workspaces, deck controls and the desktop's installed apps. */
    private fun overview() {
        if (!ready()) { notice("Connect first"); return }
        refresh(); if (hostApps.isEmpty()) remote(17,"")
        val input = DeckUi.field(EditText(context)).apply {
            hint = "Search apps, windows and controls"; isSingleLine = true
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            imeOptions = android.view.inputmethod.EditorInfo.IME_ACTION_GO
        }
        val results = LinearLayout(context).apply { orientation = VERTICAL }
        val content = LinearLayout(context).apply {
            orientation = VERTICAL; setPadding(dp(14),dp(14),dp(14),dp(8))
            addView(input,LayoutParams(-1,-2)); addView(ScrollView(context).apply { addView(results); isVerticalScrollBarEnabled = false },LayoutParams(-1,0,1f))
        }
        val dialog = android.app.AlertDialog.Builder(context).setView(content).create()
        var first: DeckUi.Item? = null
        fun fill() {
            results.removeAllViews(); first = null
            val query = input.text.toString().trim().lowercase(); val snapshot = desktop
            var shown = 0
            fun group(title: String,items: List<DeckUi.Item>,limit: Int) {
                val matches = items.filter { query.isEmpty() || it.label.lowercase().contains(query) || it.detail.lowercase().contains(query) }.take(limit)
                if (matches.isEmpty()) return
                results.addView(DeckUi.section(context,title))
                matches.forEach { item ->
                    if (first == null) first = item
                    results.addView(DeckUi.row(context,item) { dialog.dismiss(); item.action() },LayoutParams(-1,dp(if (item.detail.isBlank()) 46 else 54))); shown++
                }
            }
            val searching = query.isNotEmpty()
            group("Open windows",snapshot?.apps.orEmpty().map { app -> DeckUi.Item(displayName(app.app),detail = app.title,bitmap = icons[app.app.ifBlank { "Window" }],monogram = true) { remote(2,app.address) } },if (searching) 20 else 10)
            val here = phoneScreen()
            fun where(monitor: String) = if (here == null || monitor.isEmpty()) "" else if (monitor == here) "On this screen" else "On $monitor"
            group("Workspaces",snapshot?.workspaces.orEmpty().filter { it.id > 0 }.sortedBy { it.id }.map { space -> DeckUi.Item("Workspace ${space.name.ifBlank { space.id.toString() }}","overview",detail = where(space.monitor)) { remote(5,space.id.toString()) } },if (searching) 12 else 6)
            if (here != null && snapshot != null) group("Bring to this screen",bringItems(snapshot,here),if (searching) 20 else 6)
            group("Controls",controlItems(),if (searching) 20 else 5)
            group("Launch on desktop",hostApps.map { (id,name) -> DeckUi.Item(name,monogram = true) { if (ready()) remote(18,id) } },if (searching) 30 else 8)
            if (shown == 0) results.addView(DeckUi.section(context,if (hostApps.isEmpty()) "No matches yet. Desktop apps are still loading." else "No matches"))
        }
        input.addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(text: CharSequence?,start: Int,count: Int,after: Int) = Unit
            override fun onTextChanged(text: CharSequence?,start: Int,before: Int,count: Int) = Unit
            override fun afterTextChanged(text: android.text.Editable?) = fill()
        })
        input.setOnEditorActionListener { _,_,_ -> first?.let { dialog.dismiss(); it.action() }; true }
        paletteRefresh = { if (dialog.isShowing) fill() }
        dialog.setOnDismissListener { paletteRefresh = null }
        fill(); dialog.show(); DeckUi.style(dialog)
        dialog.window?.apply {
            setGravity(Gravity.TOP); attributes = attributes.apply { y = dp(20) }
            setLayout(minOf(dp(540),resources.displayMetrics.widthPixels-dp(32)),(resources.displayMetrics.heightPixels*0.47f).toInt())
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_VISIBLE)
        }
        input.requestFocus()
    }
    /**
     * Phone-sized screen: move a workspace or window from the desktop's monitors onto this session's
     * output, or send everything on it back. The host validates every identity again.
     */
    private fun bringItems(snapshot: RemoteDesktopState,output: String): List<DeckUi.Item> {
        val monitorOf = snapshot.workspaces.associate { it.id to it.monitor }
        val items = ArrayList<DeckUi.Item>()
        snapshot.workspaces.filter { it.id > 0 && it.monitor.isNotEmpty() && it.monitor != output }.sortedBy { it.id }.forEach { space ->
            val identity = PhoneScreen.workspaceIdentity(space.id,output) ?: return@forEach
            items += DeckUi.Item("Workspace ${space.name.ifBlank { space.id.toString() }} to this screen","overview",detail = "Moves the whole workspace from ${space.monitor}") { if (ready()) remote(PhoneScreen.MOVE_WORKSPACE,identity) }
        }
        snapshot.apps.filter { (monitorOf[it.workspace] ?: "") != output }.forEach { app ->
            val identity = PhoneScreen.windowIdentity(app.address,output) ?: return@forEach
            items += DeckUi.Item("${displayName(app.app)} to this screen",detail = app.title.ifBlank { "Window" },bitmap = icons[app.app.ifBlank { "Window" }],monogram = true) { if (ready()) remote(PhoneScreen.MOVE_WINDOW,identity) }
        }
        if (PhoneScreen.workspacesOn(snapshot,output).isNotEmpty()) items += DeckUi.Item("Return this screen's workspaces","undo",detail = "Back to your monitor; also done on Disconnect") { if (ready()) remote(PhoneScreen.RETURN_ALL,output) }
        return items
    }
    private companion object { val ICON_CLASS = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,127}"); val GENERIC = setOf("native","desktop","app","client","gui","main") }
    private inner class Pad(context: Context) : View(context) {
        private var x0 = 0f; private var y0 = 0f; private var lastX = 0f; private var lastY = 0f; private var distance = 0f
        private var down = 0L; private var fingers = 1; private var hold = false; private var active = false
        private var firstY = 0f; private var lastThreeY = 0f
        private var cx = 0f; private var cy = 0f; private var ring = 1f; private var used = false
        private val slop = ViewConfiguration.get(context).scaledTouchSlop
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val longPress = Runnable { if(active && ready() && fingers == 1 && distance < slop) { hold = true; button(272,true,"laptop-hold"); performHapticFeedback(HapticFeedbackConstants.LONG_PRESS) } }
        /** Two fingers: scroll, pinch (local zoom, and panning while pinched) or tap (right click), decided once per touch. */
        private val two = TwoFingerGesture(slop.toFloat())
        /** Scroll axes sent this gesture (bit 0 vertical, bit 1 horizontal), each ended with a stop. */
        private var scrolled = 0
        init { isClickable = true; contentDescription = "Remote trackpad: tap to click, hold and drag, two fingers scroll, two-finger tap to right click, pinch to zoom, three fingers up for open apps" }
        fun reset() { removeCallbacks(longPress); endScroll(); active = false; hold = false; fingers = 1; distance = 0f }
        private fun endScroll() { if(scrolled and 1 != 0) axis(0,0.0,true); if(scrolled and 2 != 0) axis(1,0.0,true); scrolled = 0 }
        private fun center(e: MotionEvent): Pair<Float,Float> { var x = 0f; var y = 0f; for(i in 0 until e.pointerCount) { x += e.getX(i); y += e.getY(i) }; return x/e.pointerCount to y/e.pointerCount }
        /** Centroid of the fingers still down after ACTION_POINTER_UP, so the next move does not jump. */
        private fun remaining(e: MotionEvent): Pair<Float,Float> { var x = 0f; var y = 0f; var n = 0; for(i in 0 until e.pointerCount) if(i != e.actionIndex) { x += e.getX(i); y += e.getY(i); n++ }; return if(n == 0) center(e) else x/n to y/n }
        /** The two fingers other than the one lifting, re-based so a locked gesture resumes smoothly. */
        private fun restartTwo(e: MotionEvent) { val i = (0 until e.pointerCount).filter { it != e.actionIndex }; if(i.size == 2) two.start(e.getX(i[0]),e.getY(i[0]),e.getX(i[1]),e.getY(i[1])) }
        private fun pulse(x: Float,y: Float) { cx = x; cy = y; ValueAnimator.ofFloat(0f,1f).apply { duration = 280; addUpdateListener { ring = it.animatedValue as Float; invalidate() }; start() }; performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY) }
        override fun onDraw(canvas: Canvas) {
            val line = maxOf(1f,dp(1).toFloat()); val radius = dp(22).toFloat()
            paint.style = Paint.Style.FILL; paint.color = theme.pad
            canvas.drawRoundRect(0f,0f,width.toFloat(),height.toFloat(),radius,radius,paint)
            paint.style = Paint.Style.STROKE; paint.strokeWidth = line; paint.color = theme.padLine
            canvas.drawRoundRect(line/2,line/2,width-line/2,height-line/2,radius,radius,paint)
            if(!used && height > dp(90)) {
                paint.style = Paint.Style.FILL; paint.color = theme.hint; paint.textAlign = Paint.Align.CENTER
                paint.textSize = 12.5f*resources.displayMetrics.scaledDensity
                val hint = if (width > dp(420)) "Tap to click  ·  Hold to drag  ·  Two fingers to scroll  ·  Pinch to zoom" else "Tap · Hold to drag · Two-finger scroll"
                canvas.drawText(hint,width/2f,height-dp(18).toFloat(),paint)
            }
            if(ring < 1f) {
                paint.style = Paint.Style.STROKE; paint.strokeWidth = dp(2).toFloat(); paint.color = theme.accent; paint.alpha = ((1f-ring)*230).toInt()
                canvas.drawCircle(cx,cy,dp(10)+dp(22)*ring,paint); paint.alpha = 255
            }
        }
        override fun onTouchEvent(e: MotionEvent): Boolean {
            if(!ready()) { if(e.actionMasked == MotionEvent.ACTION_CANCEL) release(); return true }
            if(!active && e.actionMasked != MotionEvent.ACTION_DOWN) return true
            val c = center(e)
            when(e.actionMasked) {
                MotionEvent.ACTION_DOWN -> { if(!used) { used = true; invalidate() }; active = true; fingers = 1; hold = false; distance = 0f; scrolled = 0; down = e.eventTime; x0 = c.first; y0 = c.second; lastX = c.first; lastY = c.second; two.reset(e.eventTime); postDelayed(longPress,500) }
                MotionEvent.ACTION_POINTER_DOWN -> {
                    fingers = maxOf(fingers,e.pointerCount); removeCallbacks(longPress); if(hold) { button(272,false,"laptop-hold"); hold = false }; endScroll()
                    lastX = c.first; lastY = c.second; if(e.pointerCount == 3) { firstY = c.second; lastThreeY = c.second }
                    if(e.pointerCount == 2) two.start(e.getX(0),e.getY(0),e.getX(1),e.getY(1))
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = c.first-lastX; val dy = c.second-lastY
                    if(fingers == 1) { distance += hypot(dx.toDouble(),dy.toDouble()).toFloat(); if(distance > slop) removeCallbacks(longPress); move(dx,dy,width) }
                    else if(e.pointerCount >= 3) lastThreeY = c.second
                    // Once three fingers have touched, the sequence belongs to the three-finger swipe.
                    else if(fingers == 2 && e.pointerCount == 2) {
                        val step = two.move(e.getX(0),e.getY(0),e.getX(1),e.getY(1)); val density = resources.displayMetrics.density
                        when(step.kind) {
                            TwoFingerGesture.Kind.SCROLL -> {
                                if(step.scrollY != 0f) { axis(0,TwoFingerGesture.axisValue(step.scrollY,density),false); scrolled = scrolled or 1 }
                                if(step.scrollX != 0f) { axis(1,TwoFingerGesture.axisValue(step.scrollX,density),false); scrolled = scrolled or 2 }
                            }
                            // Pinch zooms the local view; moving the pinched fingers pans it.
                            TwoFingerGesture.Kind.ZOOM -> if(step.scale != 1f || step.dx != 0f || step.dy != 0f) viewport(step.scale,step.dx,step.dy)
                            TwoFingerGesture.Kind.UNDECIDED -> {}
                        }
                    }
                    lastX = c.first; lastY = c.second
                }
                MotionEvent.ACTION_POINTER_UP -> {
                    endScroll(); if(e.pointerCount == 3 && firstY-lastThreeY > dp(60)) overview()
                    remaining(e).let { lastX = it.first; lastY = it.second }; restartTwo(e)
                }
                MotionEvent.ACTION_UP -> {
                    removeCallbacks(longPress)
                    if(hold) button(272,false,"laptop-hold")
                    else if(fingers == 1 && distance <= slop) { button(272,true,"laptop-tap"); button(272,false,"laptop-tap"); pulse(e.x,e.y) }
                    // Two-finger tap: right click, as on a laptop touchpad. (Holding one finger drags, so it is not a right click here.)
                    else if(fingers == 2 && distance <= slop && two.tap(e.eventTime)) { button(273,true,"laptop-tap"); button(273,false,"laptop-tap"); pulse(e.x,e.y) }
                    reset()
                }
                MotionEvent.ACTION_CANCEL -> { endScroll(); release(); reset() }
            }
            return true
        }
        override fun performClick(): Boolean { super.performClick(); if(ready()) { button(272,true,"laptop-accessibility"); button(272,false,"laptop-accessibility") }; return true }
    }
}
