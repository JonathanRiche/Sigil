package dev.omarchy.gliff

import android.app.AlertDialog
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.graphics.drawable.StateListDrawable
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.*

/** Menus, lists and dialog chrome in the app's own style, replacing stock platform widgets. */
object DeckUi {
    const val PANEL = 0xff141417.toInt()
    const val FIELD = 0xff232327.toInt()
    const val TEXT = 0xfff1f1f3.toInt()
    const val DIM = 0xff9a9aa2.toInt()
    const val ACCENT = 0xff2fc6c8.toInt()
    const val ON_ACCENT = 0xff04292a.toInt()
    private const val STROKE = 0x26ffffff
    private const val PRESS = 0x24ffffff

    /** One row of a menu or list. A bitmap wins over a named glyph; neither falls back to initials when [monogram] is set. */
    class Item(val label: String,val icon: String? = null,val detail: String = "",val checked: Boolean = false,
        val bitmap: Bitmap? = null,val monogram: Boolean = false,val danger: Boolean = false,val action: () -> Unit)

    private fun dp(context: Context,n: Int) = (n*context.resources.displayMetrics.density).toInt()
    private fun medium() = Typeface.create("sans-serif-medium",Typeface.NORMAL)
    fun shape(context: Context,color: Int,radius: Int) = GradientDrawable().apply { setColor(color); cornerRadius = dp(context,radius).toFloat() }
    fun panel(context: Context,radius: Int = 22) = shape(context,PANEL,radius).apply { setStroke(maxOf(1,dp(context,1)/2),STROKE) }
    private fun pressable(context: Context,color: Int,radius: Int) =
        RippleDrawable(ColorStateList.valueOf(PRESS),shape(context,color,radius),shape(context,Color.WHITE,radius))

    fun row(context: Context,item: Item,onClick: () -> Unit): View = LinearLayout(context).apply {
        gravity = Gravity.CENTER_VERTICAL; setPadding(dp(context,12),0,dp(context,14),0)
        isClickable = true; isFocusable = true; contentDescription = if (item.detail.isBlank()) item.label else "${item.label}, ${item.detail}"
        background = pressable(context,Color.TRANSPARENT,12)
        val tint = if (item.danger) 0xffff6b6f.toInt() else TEXT
        val leading: View? = when {
            item.bitmap != null -> ImageView(context).apply { setImageBitmap(item.bitmap); scaleType = ImageView.ScaleType.FIT_CENTER }
            item.icon != null -> ImageView(context).apply { setImageDrawable(DeckIcon(item.icon,resources.displayMetrics.density,if (item.danger) tint else 0xffc9c9d1.toInt())); scaleType = ImageView.ScaleType.CENTER }
            item.monogram -> TextView(context).apply {
                val words = item.label.split(Regex("[\\s._-]+")).filter { it.isNotBlank() }
                text = (if (words.size > 1) words.take(2).joinToString("") { it.take(1) } else item.label.take(2)).uppercase()
                textSize = 10.5f; gravity = Gravity.CENTER; setTextColor(Color.WHITE); typeface = Typeface.DEFAULT_BOLD
                val hue = (((item.label.hashCode()%360)+360)%360).toFloat()
                background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,intArrayOf(Color.HSVToColor(floatArrayOf(hue,0.5f,0.86f)),Color.HSVToColor(floatArrayOf(hue,0.62f,0.62f)))).apply { cornerRadius = dp(context,13).toFloat() }
            }
            else -> null
        }
        if (leading != null) addView(leading,LinearLayout.LayoutParams(dp(context,26),dp(context,26)).apply { marginEnd = dp(context,12) })
        addView(LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            addView(TextView(context).apply { text = item.label; textSize = 15f; setTextColor(tint); isSingleLine = true; ellipsize = android.text.TextUtils.TruncateAt.END })
            if (item.detail.isNotBlank()) addView(TextView(context).apply { text = item.detail; textSize = 12f; setTextColor(DIM); isSingleLine = true; ellipsize = android.text.TextUtils.TruncateAt.END })
        },LinearLayout.LayoutParams(0,-2,1f))
        if (item.checked) addView(ImageView(context).apply { setImageDrawable(DeckIcon("check",resources.displayMetrics.density,ACCENT)); scaleType = ImageView.ScaleType.CENTER },LinearLayout.LayoutParams(dp(context,24),dp(context,24)).apply { marginStart = dp(context,8) })
        setOnClickListener { onClick() }
    }
    fun rows(context: Context,items: List<Item>,dismiss: () -> Unit): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL; setPadding(dp(context,6),dp(context,6),dp(context,6),dp(context,6))
        items.forEach { item -> addView(row(context,item) { dismiss(); item.action() },LinearLayout.LayoutParams(-1,dp(context,if (item.detail.isBlank()) 46 else 54))) }
    }
    fun section(context: Context,title: String) = TextView(context).apply {
        text = title; textSize = 11.5f; setTextColor(DIM); typeface = medium(); letterSpacing = 0.04f
        setPadding(dp(context,14),dp(context,12),dp(context,14),dp(context,4))
    }

    /** A floating menu anchored to a control; opens upward when the control sits in the lower half. */
    fun menu(anchor: View,items: List<Item>): PopupWindow {
        val context = anchor.context
        lateinit var popup: PopupWindow
        val list = rows(context,items) { popup.dismiss() }
        val scroll = ScrollView(context).apply { addView(list); isVerticalScrollBarEnabled = false }
        val metrics = context.resources.displayMetrics
        scroll.measure(View.MeasureSpec.makeMeasureSpec(dp(context,340),View.MeasureSpec.AT_MOST),View.MeasureSpec.makeMeasureSpec(0,View.MeasureSpec.UNSPECIFIED))
        val width = scroll.measuredWidth.coerceIn(dp(context,220),dp(context,340))
        val height = minOf(scroll.measuredHeight,(metrics.heightPixels*0.6f).toInt())
        popup = PopupWindow(scroll,width,height,true).apply {
            setBackgroundDrawable(panel(context,18)); elevation = dp(context,14).toFloat(); isOutsideTouchable = true
        }
        val at = IntArray(2); anchor.getLocationOnScreen(at)
        val gap = dp(context,8)
        val x = (at[0]).coerceIn(gap,maxOf(gap,metrics.widthPixels-width-gap))
        val above = at[1]-height-gap
        val y = if (at[1] > metrics.heightPixels/2 && above >= gap) above else minOf(at[1]+anchor.height+gap,metrics.heightPixels-height-gap)
        popup.showAtLocation(anchor.rootView,Gravity.TOP or Gravity.START,x,maxOf(gap,y))
        return popup
    }

    /** A titled list to pick from, as a dialog in the app's style. */
    fun choose(context: Context,title: String,items: List<Item>): AlertDialog {
        lateinit var dialog: AlertDialog
        val list = rows(context,items) { dialog.dismiss() }
        dialog = AlertDialog.Builder(context).setTitle(title).setView(ScrollView(context).apply { addView(list) }).setNegativeButton("Cancel",null).show()
        return style(dialog)
    }

    /** A text field in the app's style, for use inside dialogs. */
    fun field(input: EditText): EditText = input.apply {
        background = shape(context,FIELD,12); setTextColor(TEXT); setHintTextColor(0xff777782.toInt()); textSize = 15f
        setPadding(dp(context,14),dp(context,12),dp(context,14),dp(context,12)); minimumHeight = dp(context,48)
    }
    fun padded(view: View): View = FrameLayout(view.context).apply {
        setPadding(dp(context,20),dp(context,10),dp(context,20),dp(context,4)); addView(view,FrameLayout.LayoutParams(-1,-2))
    }

    /** Restyle a shown platform dialog: rounded dark panel, app typography, pill buttons. */
    fun style(dialog: AlertDialog): AlertDialog {
        val context = dialog.context
        dialog.window?.setBackgroundDrawable(panel(context,26))
        val resources = context.resources
        (dialog.findViewById<View>(resources.getIdentifier("alertTitle","id","android")) as? TextView)?.apply { setTextColor(TEXT); typeface = medium(); textSize = 19f }
        (dialog.findViewById<View>(android.R.id.message) as? TextView)?.apply { setTextColor(0xffd2d2d8.toInt()); textSize = 14.5f; setLineSpacing(0f,1.15f) }
        for ((which,primary) in listOf(AlertDialog.BUTTON_POSITIVE to true,AlertDialog.BUTTON_NEGATIVE to false,AlertDialog.BUTTON_NEUTRAL to false)) {
            val button = dialog.getButton(which) ?: continue
            button.isAllCaps = false; button.textSize = 14f; button.typeface = medium(); button.stateListAnimator = null
            button.minHeight = dp(context,38); button.minimumHeight = dp(context,38); button.minWidth = dp(context,72); button.minimumWidth = dp(context,72)
            button.setPadding(dp(context,18),0,dp(context,18),0)
            val fill = if (primary) ACCENT else FIELD
            button.setTextColor(ColorStateList(arrayOf(intArrayOf(-android.R.attr.state_enabled),intArrayOf()),intArrayOf(0xff6c6c76.toInt(),if (primary) ON_ACCENT else TEXT)))
            button.background = StateListDrawable().apply {
                addState(intArrayOf(-android.R.attr.state_enabled),shape(context,FIELD,20))
                addState(intArrayOf(),pressable(context,fill,20))
            }
            (button.layoutParams as? ViewGroup.MarginLayoutParams)?.let { it.marginStart = dp(context,8); it.height = dp(context,38); button.layoutParams = it }
        }
        return dialog
    }
}
