package com.tenasia.orbit.media

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.app.KeyguardManager
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.tenasia.orbit.orbit
import orbit.protocol.Message

/** Applies input locally after MediaStreams checks the paired, opted-in display session. */
class OrbitControlService : AccessibilityService() {
    private var gesturePending = false
    private var deskPointer: DeskPointer? = null
    private val hidePointer = Runnable { clearDeskPointer() }

    override fun onServiceConnected() { current = this }
    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit
    override fun onInterrupt() {
        gesturePending = false
        orbit.desk.disable()
    }

    override fun onUnbind(intent: Intent?): Boolean {
        detach()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        detach()
        super.onDestroy()
    }

    private fun detach() {
        clearDeskPointer()
        if (current === this) {
            orbit.desk.disable()
            current = null
            orbit.media.controlUnavailable()
        }
    }

    private fun input(command: Message.ScreenInput, frame: CaptureSize?) {
        if (Build.VERSION.SDK_INT < 34 || frame == null || getSystemService(KeyguardManager::class.java).isKeyguardLocked) return
        val display = getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds
        if (kotlin.math.abs(frame.width - display.width()) > 8 || kotlin.math.abs(frame.height - display.height()) > 8) return
        applyInput(command)
    }

    private fun applyInput(command: Message.ScreenInput) {
        when (command.action) {
            "tap", "hold", "swipe" -> gesture(command)
            "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            "text", "delete" -> edit(command)
        }
    }

    private fun deskInput(command: Message.ScreenInput) {
        if (Build.VERSION.SDK_INT < 34 || getSystemService(KeyguardManager::class.java).isKeyguardLocked) {
            orbit.desk.disable()
            return
        }
        when (command.action) {
            "leave" -> clearDeskPointer()
            "move" -> {
                val x = command.x?.takeIf { it in 0..10_000 } ?: return
                val y = command.y?.takeIf { it in 0..10_000 } ?: return
                val pointer = deskPointer ?: DeskPointer().also {
                    val params = WindowManager.LayoutParams(
                        WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT,
                        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                        PixelFormat.TRANSLUCENT,
                    ).apply { fitInsetsTypes = 0 }
                    if (runCatching { getSystemService(WindowManager::class.java).addView(it, params) }.isFailure) {
                        orbit.desk.disable()
                        return
                    }
                    deskPointer = it
                }
                pointer.xPosition = x / 10_000f
                pointer.yPosition = y / 10_000f
                pointer.invalidate()
                pointer.removeCallbacks(hidePointer)
                pointer.postDelayed(hidePointer, 3500)
            }
            else -> if (deskPointer != null) applyInput(command)
        }
    }

    private fun clearDeskPointer() {
        val pointer = deskPointer ?: return
        deskPointer = null
        pointer.removeCallbacks(hidePointer)
        runCatching { getSystemService(WindowManager::class.java).removeViewImmediate(pointer) }
    }

    private inner class DeskPointer : View(this@OrbitControlService) {
        var xPosition = 0f
        var yPosition = 0f
        private val size = resources.displayMetrics.density
        private val arrow = Path().apply {
            moveTo(0f, 0f); lineTo(0f, 18 * size); lineTo(5 * size, 13 * size)
            lineTo(12 * size, 13 * size); close()
        }
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        override fun onDraw(canvas: Canvas) {
            canvas.save()
            canvas.translate(xPosition * (width - 1), yPosition * (height - 1))
            paint.color = Color.BLACK
            paint.style = Paint.Style.FILL
            canvas.drawPath(arrow, paint)
            paint.color = Color.WHITE
            paint.strokeWidth = 1.5f * size
            paint.style = Paint.Style.STROKE
            canvas.drawPath(arrow, paint)
            canvas.restore()
        }
    }

    private fun gesture(command: Message.ScreenInput) {
        if (gesturePending || Build.VERSION.SDK_INT < 34) return
        val bounds = getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds
        fun point(x: Int?, y: Int?): Pair<Float, Float>? {
            if (x == null || y == null || x !in 0..10_000 || y !in 0..10_000 || bounds.width() < 2 || bounds.height() < 2) return null
            return (bounds.left + (bounds.width() - 1) * x / 10_000f) to (bounds.top + (bounds.height() - 1) * y / 10_000f)
        }
        val start = point(command.x, command.y) ?: return
        val path = Path().apply { moveTo(start.first, start.second) }
        val duration = when (command.action) {
            "hold" -> 550L
            "swipe" -> {
                val end = point(command.endX, command.endY) ?: return
                path.lineTo(end.first, end.second)
                180L
            }
            else -> 45L
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, duration)
        gesturePending = dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), object : GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) { gesturePending = false }
            override fun onCancelled(gestureDescription: GestureDescription?) { gesturePending = false }
        }, null)
    }

    private fun edit(command: Message.ScreenInput) {
        val field = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        if (!field.isEditable || field.isPassword || field.actionList.none { it.id == AccessibilityNodeInfo.ACTION_SET_TEXT }) return
        val old = field.text?.toString().orEmpty()
        val last = old.length
        val start = field.textSelectionStart.takeIf { it in 0..last } ?: last
        val end = field.textSelectionEnd.takeIf { it in 0..last } ?: start
        val after = maxOf(start, end)
        var before = minOf(start, end)
        val replacement = if (command.action == "delete") {
            if (before == after && before > 0) before -= Character.charCount(old.codePointBefore(before))
            ""
        } else {
            command.text?.takeIf { it.isNotEmpty() && it.toByteArray(Charsets.UTF_8).size <= 1024 } ?: return
        }
        if (field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, old.replaceRange(before, after, replacement))
            })) {
            field.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, before + replacement.length)
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, before + replacement.length)
            })
        }
    }

    companion object {
        @Volatile private var current: OrbitControlService? = null
        val available: Boolean get() = current != null
        fun deliverDesk(command: Message.ScreenInput) { current?.deskInput(command) }
        fun hideDeskPointer() { current?.clearDeskPointer() }
        fun deliver(command: Message.ScreenInput, frame: CaptureSize?) { current?.input(command, frame) }
    }
}
