package dev.omarchy.gliff

import android.content.Context
import android.graphics.drawable.GradientDrawable
import android.media.AudioManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.*
import android.widget.*

/** US key events with previews; globe opens real system text input instead of guessing IME commits. */
class LaptopKeyboard(
    context: Context,private val ready: () -> Boolean,
    private val key: (Int,Boolean,String) -> Unit,private val release: () -> Unit,
    private val systemText: () -> Unit,private val changed: (Boolean) -> Unit,
    private var theme: DeckTheme,
    /** Reports the empty centre of the split layout (in this view's coordinates), or null when there is none. */
    private val gapChanged: (android.graphics.Rect?) -> Unit = {}
) : LinearLayout(context) {
    private val preferences = context.getSharedPreferences("controls",Context.MODE_PRIVATE)
    private var split = preferences.getBoolean("split_keyboard",true)
    private var hapticLevel = preferences.getInt("haptic_level",2).coerceIn(0,3)
    private var soundLevel = preferences.getInt("sound_level",0).coerceIn(0,3)
    private val vibrator: Vibrator? = context.getSystemService(Vibrator::class.java)
    private val audio: AudioManager? = context.getSystemService(AudioManager::class.java)
    private val modifiers = HashSet<Int>()
    private val modifierViews = HashMap<Int,MutableList<KeyView>>()
    private val letterViews = HashMap<KeyView,String>()
    /** Ordinary keys currently held by a finger, so a rebuild or reset can never strand one. */
    private val pressed = HashSet<Int>()
    private var fn = false
    private var symbols = false
    private var preview: PopupWindow? = null
    private val gap get() = ((if (split) 6f else 3.5f)*resources.displayMetrics.density).toInt()
    private fun dp(n: Int) = (n*resources.displayMetrics.density).toInt()
    init { orientation = VERTICAL; isClickable = true; build() }
    fun name() = if (split) "Split" else "Standard"
    fun setTheme(next: DeckTheme) { release(); theme = next; build() }
    fun resetInputs() { preview?.dismiss(); preview = null; commitWaiting = null; modifiers.clear(); pressed.clear(); updateLabels() }
    fun showSettings(anchor: View) {
        DeckUi.menu(anchor,listOf("Split keyboard" to true,"Standard keyboard" to false).map { (title,value) ->
            DeckUi.Item(title,"keyboard",checked = split == value) {
                if (split != value) { release(); split = value; symbols = false; preferences.edit().putBoolean("split_keyboard",split).apply(); build(); changed(split) }
            }
        })
    }
    /** Haptic strength and key-sound volume, each from Off to Strong/Loud. Saved for this device. */
    fun showFeedbackSettings() {
        val pad = dp(22)
        val panel = LinearLayout(context).apply { orientation = VERTICAL; setPadding(pad,dp(8),pad,0) }
        fun slider(title: String,names: List<String>,value: Int,store: (Int) -> Unit) {
            val caption = TextView(context).apply { textSize = 14f; setTextColor(DeckUi.TEXT); text = "$title: ${names[value]}"; setPadding(0,dp(14),0,dp(4)) }
            panel.addView(caption)
            panel.addView(SeekBar(context).apply {
                max = 3; progress = value; contentDescription = title
                progressTintList = android.content.res.ColorStateList.valueOf(DeckUi.ACCENT); thumbTintList = android.content.res.ColorStateList.valueOf(DeckUi.ACCENT)
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    override fun onProgressChanged(bar: SeekBar,level: Int,fromUser: Boolean) {
                        caption.text = "$title: ${names[level]}"; store(level)
                        if (fromUser) feedback(30)
                    }
                    override fun onStartTrackingTouch(bar: SeekBar) = Unit
                    override fun onStopTrackingTouch(bar: SeekBar) = Unit
                })
            },LayoutParams(-1,dp(44)))
        }
        slider("Vibration",listOf("Off","Light","Medium","Strong"),hapticLevel) { hapticLevel = it; preferences.edit().putInt("haptic_level",it).apply() }
        slider("Key sound",listOf("Off","Quiet","Medium","Loud"),soundLevel) { soundLevel = it; preferences.edit().putInt("sound_level",it).apply() }
        android.app.AlertDialog.Builder(context).setTitle("Typing feedback").setView(panel).setPositiveButton("Done",null).show().also { DeckUi.style(it) }
    }
    private fun feedback(code: Int) {
        if (hapticLevel > 0) {
            val motor = vibrator
            try {
                if (motor != null && motor.hasVibrator()) {
                    if (motor.hasAmplitudeControl()) motor.vibrate(VibrationEffect.createOneShot(longArrayOf(0,8,14,22)[hapticLevel],intArrayOf(0,70,150,255)[hapticLevel]))
                    else motor.vibrate(VibrationEffect.createPredefined(intArrayOf(0,VibrationEffect.EFFECT_TICK,VibrationEffect.EFFECT_CLICK,VibrationEffect.EFFECT_HEAVY_CLICK)[hapticLevel]))
                } else performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            } catch (_: Exception) { performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP) }
        }
        if (soundLevel > 0) {
            val effect = when (code) { 57 -> AudioManager.FX_KEYPRESS_SPACEBAR; 14,111 -> AudioManager.FX_KEYPRESS_DELETE; 28 -> AudioManager.FX_KEYPRESS_RETURN; else -> AudioManager.FX_KEYPRESS_STANDARD }
            try { audio?.playSoundEffect(effect,floatArrayOf(0f,0.25f,0.55f,1f)[soundLevel]) } catch (_: Exception) { }
        }
    }
    private fun special(code: Int) = code < 0 || code in MODIFIERS
    /** A whole tap: toggles for modifiers and local keys, press and release for ordinary keys. */
    private fun activate(code: Int) {
        if (!ready()) return
        when (code) {
            -3 -> { release(); symbols = !symbols; build() }
            -2 -> { release(); fn = !fn; build() }
            -1 -> systemText()
            in MODIFIERS -> {
                val down = if (code in modifiers) { modifiers.remove(code); false } else { modifiers.add(code); true }
                key(code,down,"laptop-mod:$code"); updateLabels()
            }
            else -> { press(code); lift(code) }
        }
    }
    private fun press(code: Int) { if (pressed.add(code)) key(code,true,"laptop-key:$code") }
    private fun lift(code: Int) {
        if (!pressed.remove(code)) return
        key(code,false,"laptop-key:$code")
        // Shift applies to one ordinary key, like a phone keyboard; other modifiers stay latched.
        if (42 in modifiers) { modifiers.remove(42); key(42,false,"laptop-mod:42"); updateLabels() }
    }
    private fun describe(label: String,code: Int) = when(code) {
        -1 -> "System text input"; -2 -> "Function keys"; -3 -> if (symbols) "Letters" else "Symbols and navigation"
        57 -> "Space"; 14 -> "Backspace"; 28 -> "Enter"; 42 -> "Shift"
        103 -> "Up"; 108 -> "Down"; 105 -> "Left"; 106 -> "Right"; else -> label
    }
    /** Types a waiting top-row letter now. Set while such a key is down and undecided. */
    private var commitWaiting: (() -> Unit)? = null
    private var bubble: TextView? = null
    private fun showPreview(view: View,text: CharSequence,insetX: Int,insetY: Int) {
        val location = IntArray(2); view.getLocationOnScreen(location)
        val label = bubble ?: TextView(context).apply {
            textSize = 26f; gravity = Gravity.CENTER; elevation = dp(6).toFloat()
        }.also { bubble = it }
        label.text = text; label.setTextColor(theme.label)
        label.background = GradientDrawable().apply { setColor(theme.keyTop); cornerRadius = dp(10).toFloat(); setStroke(maxOf(1,dp(1)/2),theme.keyShine) }
        val keyWidth = view.width-2*insetX; val width = maxOf(keyWidth,dp(48))
        val x = location[0]+insetX-(width-keyWidth)/2; val y = maxOf(0,location[1]+insetY-dp(60))
        // One popup is reused: creating a window for every keystroke is slow enough to notice.
        val popup = preview
        if (popup != null && popup.isShowing) popup.update(x,y,width,dp(56))
        else preview = PopupWindow(label,width,dp(56),false).apply {
            isTouchable = false; isClippingEnabled = true; elevation = dp(8).toFloat()
            showAtLocation(rootView,Gravity.TOP or Gravity.LEFT,x,y)
        }
    }
    private fun button(label: String,code: Int,glyph: String? = null,alt: Int = 0,altLabel: String = "",insetX: Int = 0,insetY: Int = 0): KeyView = KeyView(context,theme,KeyView.KEY).apply {
        val character = label.length == 1 && glyph == null
        if (glyph != null) icon = DeckIcon(glyph,resources.displayMetrics.density) else this.label = label
        textSp = if (character) (if (split) 22f else 18f) else if (split) 13f else 11.5f; muted = !character
        hint = altLabel
        setInsets(insetX,insetY)
        contentDescription = if (alt != 0) "${describe(label,code)}, hold for $altLabel" else describe(label,code)
        if (code == -2) lit = fn
        if (code == -3) lit = symbols
        if (code in MODIFIERS) modifierViews.getOrPut(code) { ArrayList() }.add(this)
        if (character) letterViews[this] = label
        // Accessibility activation has no touch stream, so it performs a whole tap.
        setOnClickListener { activate(code) }
        var tracking = false
        var alternate = false
        var committed = false
        // Keys with a second character wait briefly: a quick tap types the letter, a hold types
        // the alternate exactly once. It is not kept down, because a desktop with a short repeat
        // delay would turn a slightly long press into a run of digits.
        val hold = Runnable {
            if (tracking && !alternate && !committed && ready()) { alternate = true; feedback(alt); bubble?.text = altLabel; press(alt); lift(alt) }
        }
        val commit = { if (tracking && !alternate && !committed) { committed = true; removeCallbacks(hold); press(code); lift(code) } }
        setOnTouchListener { view,event ->
            when(event.actionMasked) {
                MotionEvent.ACTION_DOWN -> if (ready()) {
                    // A second finger landing settles any letter still waiting on its long press,
                    // so rolled keystrokes reach the desktop in the order they were pressed.
                    commitWaiting?.invoke(); commitWaiting = null
                    tracking = true; alternate = false; committed = false; view.isPressed = true; feedback(code)
                    // Ordinary keys go down now and up on release, so the desktop sees a held key
                    // and repeats it. Modifiers and local keys act on release instead.
                    if (alt != 0) { commitWaiting = commit; view.postDelayed(hold,LONG_PRESS_MS) } else if (!special(code)) press(code)
                    if (character) showPreview(view,(view as KeyView).label,insetX,insetY)
                }
                MotionEvent.ACTION_UP,MotionEvent.ACTION_CANCEL -> if (tracking) {
                    view.removeCallbacks(hold)
                    if (alt != 0) {
                        if (commitWaiting === commit) commitWaiting = null
                        if (event.actionMasked == MotionEvent.ACTION_UP) commit()
                    } else if (!special(code)) lift(code)
                    else if (event.actionMasked == MotionEvent.ACTION_UP && event.x >= 0 && event.y >= 0 && event.x <= view.width && event.y <= view.height) activate(code)
                    tracking = false; view.isPressed = false; preview?.dismiss(); preview = null
                }
            }
            true
        }
    }
    private fun updateLabels() {
        modifierViews.forEach { (code,views) -> views.forEach { it.lit = code in modifiers } }
        val shifted = mapOf("`" to "~","1" to "!","2" to "@","3" to "#","4" to "$","5" to "%","6" to "^","7" to "&","8" to "*","9" to "(","0" to ")","-" to "_","=" to "+","[" to "{","]" to "}","\\" to "|",";" to ":","'" to "\"","," to "<","." to ">","/" to "?")
        letterViews.forEach { (view,label) -> view.label = if (42 in modifiers) shifted[label] ?: label.uppercase() else label }
    }
    private data class Cap(val label: String,val code: Int,val weight: Float = 1f,val glyph: String? = null,val alt: Int = 0,val altLabel: String = "")
    private fun caps(vararg pairs: Pair<String,Int>) = pairs.map { Cap(it.first,it.second) }
    private fun build() {
        preview?.dismiss(); preview = null
        removeAllViews(); modifierViews.clear(); letterViews.clear(); modifiers.clear(); pressed.clear(); commitWaiting = null
        if (split) buildSplit() else { setPadding(0,0,0,0); gapChanged(null); buildStandard() }
        updateLabels()
    }
    private fun margins(weight: Float) = LayoutParams(0,-1,weight).apply { setMargins(gap,gap,gap,gap) }
    /**
     * Two thumb clusters around a wide centre gap, proportioned like a phone's split keyboard.
     * Widths are in the units of [SPLIT_UNITS]: each cell is a key plus its gap, the second row
     * is indented, and shift, backspace and the bottom corners are wider.
     */
    private fun buildSplit() {
        val unit = if (width > 0) width/SPLIT_UNITS else resources.displayMetrics.density*0.4f
        val side = (unit*9.5f).toInt(); val vertical = (unit*14f).toInt()
        // Cells touch each other; the visible gap is drawn inside each key's own touch target.
        fun cell(line: LinearLayout,cap: Cap) = line.addView(button(cap.label,cap.code,cap.glyph,cap.alt,cap.altLabel,side,vertical),LayoutParams(0,-1,cap.weight))
        fun space(line: LinearLayout,weight: Float) { if (weight > 0f) line.addView(View(context),LayoutParams(0,1,weight)) }
        fun row(left: List<Cap>,right: List<Cap>,indent: Float = 0f) {
            val line = LinearLayout(context).apply { isClickable = true }
            space(line,indent); left.forEach { cell(line,it) }
            space(line,SPLIT_GAP)
            right.forEach { cell(line,it) }; space(line,indent)
            addView(line,LayoutParams(-1,0,1f))
        }
        fun keys(width: Float,vararg pairs: Pair<String,Int>) = pairs.map { Cap(it.first,it.second,width) }
        val back = Cap("⌫",14,163f,"backspace"); val shift = Cap("shift",42,163f,"shift")
        if (!symbols) {
            // No number row here: the top letters carry the digits as a long press.
            fun top(keys: List<Pair<String,Int>>,first: Int) = keys.mapIndexed { index,(label,code) -> val digit = (first+index)%10; Cap(label,code,131f,alt = if (digit == 0) 11 else digit+1,altLabel = digit.toString()) }
            row(top(listOf("q" to 16,"w" to 17,"e" to 18,"r" to 19,"t" to 20),1),top(listOf("y" to 21,"u" to 22,"i" to 23,"o" to 24,"p" to 25),6))
            // g and v sit on both halves so either thumb reaches them.
            row(keys(122.6f,"a" to 30,"s" to 31,"d" to 32,"f" to 33,"g" to 34),keys(122.6f,"g" to 34,"h" to 35,"j" to 36,"k" to 37,"l" to 38),42f)
            row(listOf(shift)+keys(123f,"z" to 44,"x" to 45,"c" to 46,"v" to 47),keys(123f,"v" to 47,"b" to 48,"n" to 49,"m" to 50)+back)
        } else {
            row((1..5).map { Cap(it.toString(),it+1,131f) },(6..9).map { Cap(it.toString(),it+1,131f) }+Cap("0",11,131f))
            row(keys(131f,"`" to 41,"-" to 12,"=" to 13,"[" to 26,"]" to 27),keys(131f,"\\" to 43,";" to 39,"'" to 40,"/" to 53)+Cap("del",111,131f))
            row(keys(122.6f,"esc" to 1,"tab" to 15,"caps" to 58,"home" to 102,"end" to 107),listOf(Cap("←",105,122.6f,"left"),Cap("↓",108,122.6f,"down"),Cap("↑",103,122.6f,"up"),Cap("→",106,122.6f,"right"),Cap("pgup",104,122.6f)),42f)
            row(listOf(shift)+keys(123f,"F5" to 63,"F11" to 87,"F12" to 88)+Cap("text",-1,123f,"globe"),keys(123f,"ins" to 110,"prt" to 99,"menu" to 127,"pgdn" to 109)+back)
        }
        // One space bar spans the gap; the weights add up to the same width as the rows above.
        val bottom = LinearLayout(context).apply { isClickable = true }
        for (cap in listOf(Cap(if (symbols) "abc" else "sym",-3,163f),Cap("ctrl",29,123f),Cap("alt",56,123f),Cap("super",125,123f),Cap("",57,853f),Cap(",",51,123f),Cap(".",52,123f),Cap("return",28,163f,"return")))
            cell(bottom,cap)
        addView(bottom,LayoutParams(-1,0,1f))
        fitSplit()
    }
    /** Keep split keys close to square: rows take a fixed share of the width and are centred vertically. */
    private fun fitSplit() {
        if (!split || width <= 0 || height <= 0) { if (paddingTop != 0 || paddingBottom != 0) setPadding(0,0,0,0); gapChanged(null); return }
        val rows = childCount.coerceAtLeast(1)
        val wanted = (width/SPLIT_UNITS*SPLIT_ROW*rows).toInt()
        val spare = maxOf(0,height-wanted)
        // A little more of the spare room goes above, so the keys sit toward the thumbs.
        val top = (spare*0.45f).toInt(); val bottom = spare-top
        if (paddingTop != top || paddingBottom != bottom) setPadding(0,top,0,bottom)
        // The gap runs beside every row except the bottom one, where the space bar crosses it.
        val unit = width/SPLIT_UNITS; val rowHeight = (height-top-bottom)/rows
        gapChanged(android.graphics.Rect((655f*unit).toInt(),top,((655f+SPLIT_GAP)*unit).toInt(),top+rowHeight*(rows-1)))
    }
    private var builtWidth = 0
    override fun onSizeChanged(w: Int,h: Int,oldw: Int,oldh: Int) {
        super.onSizeChanged(w,h,oldw,oldh)
        // Split margins depend on the width, so rebuild once it is known or changes; no key can be
        // down across a resize because the deck releases inputs on layout changes.
        if (split) post { if (width != builtWidth) { builtWidth = width; release(); build() } else fitSplit() }
    }
    private fun buildStandard() {
        fun row(keys: List<Cap>,height: Float = 1f): LinearLayout {
            val line = LinearLayout(context).apply { isClickable = true }
            keys.forEach { line.addView(button(it.label,it.code,it.glyph,insetX = gap,insetY = gap),LayoutParams(0,-1,it.weight)) }
            addView(line,LayoutParams(-1,0,height)); return line
        }
        if (fn) row((1..10).map { Cap("F$it",58+it) }+listOf(Cap("F11",87),Cap("F12",88)),0.8f)
        row(listOf(Cap("`",41))+(1..9).map { Cap(it.toString(),it+1) }+listOf(Cap("0",11),Cap("-",12),Cap("=",13),Cap("⌫",14,1.5f,"backspace")))
        row(listOf(Cap("tab",15,1.5f))+caps("q" to 16,"w" to 17,"e" to 18,"r" to 19,"t" to 20,"y" to 21,"u" to 22,"i" to 23,"o" to 24,"p" to 25,"[" to 26,"]" to 27,"\\" to 43))
        row(listOf(Cap("caps",58,1.8f))+caps("a" to 30,"s" to 31,"d" to 32,"f" to 33,"g" to 34,"h" to 35,"j" to 36,"k" to 37,"l" to 38,";" to 39,"'" to 40)+Cap("return",28,1.8f,"return"))
        row(listOf(Cap("shift",42,2.3f,"shift"))+caps("z" to 44,"x" to 45,"c" to 46,"v" to 47,"b" to 48,"n" to 49,"m" to 50,"," to 51,"." to 52,"/" to 53)+Cap("shift",42,2.3f,"shift"))
        val bottom = row(listOf(Cap("fn",-2),Cap("text",-1,1f,"globe"),Cap("ctrl",29),Cap("alt",56),Cap("super",125,1.2f),Cap("",57,5f),Cap("super",126,1.2f),Cap("alt",100)))
        // Inverted T: half-height left and right keys flank a stacked up and down pair.
        fun half(view: View) = LinearLayout(context).apply {
            orientation = VERTICAL
            addView(View(context),LayoutParams(-1,0,1f)); addView(view,LayoutParams(-1,0,1f).apply { setMargins(gap,gap/2,gap,gap) })
        }
        val middle = LinearLayout(context).apply {
            orientation = VERTICAL
            addView(button("↑",103,"up"),LayoutParams(-1,0,1f).apply { setMargins(gap,gap,gap,gap/2) })
            addView(button("↓",108,"down"),LayoutParams(-1,0,1f).apply { setMargins(gap,gap/2,gap,gap) })
        }
        bottom.addView(half(button("←",105,"left")),LayoutParams(0,-1,1f))
        bottom.addView(middle,LayoutParams(0,-1,1f))
        bottom.addView(half(button("→",106,"right")),LayoutParams(0,-1,1f))
    }
    private companion object {
        val MODIFIERS = setOf(29,42,56,100,125,126)
        /** Cell widths measured from a phone split keyboard: two 655-wide clusters and a 484 gap. */
        const val SPLIT_UNITS = 1794f
        const val SPLIT_GAP = 484f
        /** Row pitch in the same units; a key cell is about 131 wide, so keys come out near square. */
        const val SPLIT_ROW = 134f
        const val LONG_PRESS_MS = 300L
    }
}
