package com.aicompanion.localfirst

import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.InsetDrawable
import android.graphics.drawable.RippleDrawable
import android.view.View
import android.widget.Button
import kotlin.math.roundToInt

/** Flutter is not running when some of these windows are created. */
internal object CompanionNativeStyle {
    val surface = Color.rgb(21, 19, 30)
    val raised = Color.rgb(34, 31, 46)
    val ink = Color.rgb(245, 242, 255)
    val muted = Color.rgb(192, 184, 211)
    val accent = Color.rgb(211, 182, 255)
    private val accentInk = Color.rgb(41, 24, 64)
    private val tonal = Color.rgb(55, 47, 73)

    private fun View.dp(value: Float) = (resources.displayMetrics.density * value).roundToInt()

    fun panel(view: View, radius: Float = 20f) = GradientDrawable(
        GradientDrawable.Orientation.TL_BR,
        intArrayOf(Color.rgb(41, 35, 56), Color.rgb(28, 25, 40), Color.rgb(26, 24, 36)),
    ).apply {
        cornerRadius = view.dp(radius).toFloat()
        setStroke(view.dp(1f).coerceAtLeast(1), Color.argb(40, 219, 196, 255))
    }

    fun field(view: View) = GradientDrawable().apply {
        setColor(Color.rgb(43, 39, 55))
        cornerRadius = view.dp(20f).toFloat()
        val focused = arrayOf(intArrayOf(android.R.attr.state_focused), intArrayOf())
        setStroke(
            view.dp(1f).coerceAtLeast(1),
            ColorStateList(focused, intArrayOf(Color.argb(155, 203, 165, 255), Color.argb(32, 234, 221, 255))),
        )
    }

    /** Only inset the painted surface. Callers still own the layout and touch bounds. */
    fun button(button: Button, primary: Boolean = false, compact: Boolean = false) = with(button) {
        val states = arrayOf(
            intArrayOf(-android.R.attr.state_enabled),
            intArrayOf(android.R.attr.state_selected),
            intArrayOf(),
        )
        val fill = GradientDrawable().apply {
            cornerRadius = button.dp(if (compact) 12f else 22f).toFloat()
            setColor(ColorStateList(states, intArrayOf(raised, accent, if (primary) accent else tonal)))
            setStroke(button.dp(1f).coerceAtLeast(1), Color.argb(29, 224, 204, 255))
        }
        val pressed = ColorStateList.valueOf(
            if (primary) Color.argb(42, 41, 24, 64) else Color.argb(50, 241, 228, 255),
        )
        val inset = button.dp(2f)
        backgroundTintList = null
        stateListAnimator = null
        elevation = 0f
        background = InsetDrawable(RippleDrawable(pressed, fill, null), inset)
        setTextColor(ColorStateList(states, intArrayOf(muted, accentInk, if (primary) accentInk else ink)))
        isAllCaps = false
    }
}
