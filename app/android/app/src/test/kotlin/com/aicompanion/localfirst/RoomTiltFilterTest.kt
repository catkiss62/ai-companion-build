package com.aicompanion.localfirst

import kotlin.math.cos
import kotlin.math.sin
import org.junit.Assert.*
import org.junit.Test

class RoomTiltFilterTest {
    @Test fun stationaryRoomHasOneSampleUntilResetAndSlowMotionAccumulates() {
        val room = MotionDelivery()
        assertTrue(room.accept(0f, 0f, 1))
        repeat(600) { assertFalse(room.accept(0f, 0f, it + 2L)) }
        assertFalse(room.accept(.00006f, 0f, 603))
        assertTrue(room.accept(.00012f, 0f, 604))
        assertFalse(room.accept(Float.NaN, 0f, 605))
        room.reset()
        assertTrue(room.accept(.00012f, 0f, 606))
    }

    @Test fun pendantCanTurnAloneAndThrottlingDoesNotConsumeTheFinalPose() {
        val room = MotionDelivery()
        val pendant = MotionDelivery(33_000_000L)
        assertTrue(room.accept(0f, 0f, 0))
        assertTrue(pendant.accept(0f, 1f, 0))
        assertFalse(pendant.accept(1f, 0f, 16_000_000))
        assertFalse(room.accept(0f, 0f, 33_000_000))
        assertTrue(pendant.accept(1f, 0f, 33_000_000))
        assertFalse(pendant.accept(1f, 0f, 66_000_000))
        pendant.reset()
        assertTrue(pendant.accept(1f, 0f, 67_000_000))
    }

    private fun yRotation(angle: Float) = floatArrayOf(cos(angle),0f,sin(angle), 0f,1f,0f, -sin(angle),0f,cos(angle))
    private fun xRotation(angle: Float) = floatArrayOf(1f,0f,0f, 0f,cos(angle),-sin(angle), 0f,sin(angle),cos(angle))

    @Test fun relativeReferenceAndResetWorkAcrossAngleWrap() {
        val filter=RoomTiltFilter()
        filter.update(yRotation(3.10f),1)
        assertEquals(0f,filter.x,0f)
        repeat(30) { filter.update(yRotation(-3.10f),(it+1)*33_000_000L) }
        assertTrue(filter.x in .20f.. .26f)
        assertEquals(0f,filter.y,.001f)
        filter.reset()
        filter.update(yRotation(-1f),2_000_000_000)
        assertEquals(0f,filter.x,0f)
    }
    @Test fun uprightPhoneRemainsStableAndExtremeTiltIsBounded() {
        val filter=RoomTiltFilter()
        filter.update(xRotation(1.55f),1)
        repeat(30) { filter.update(xRotation(1.65f),(it+1)*33_000_000L) }
        assertEquals(.10f/.35f,filter.y,.002f)
        assertEquals(0f,filter.x,.001f)
        repeat(30) { filter.update(xRotation(3f),(it+31)*33_000_000L) }
        assertTrue(filter.y in .99f..1f)
        assertFalse(filter.update(FloatArray(9){Float.NaN},3_000_000_000))
        assertFalse(filter.update(xRotation(1f),1))
        assertTrue(filter.x.isFinite() && filter.y.isFinite())
    }
    @Test fun smoothingIsTimeBased() {
        fun value(step:Long):Float {
            val filter=RoomTiltFilter();filter.update(yRotation(0f),1)
            var t=step
            while(t<=990_000_000L) { filter.update(yRotation(.2f),t); t+=step }
            return filter.x
        }
        assertEquals(value(16_500_000),value(33_000_000),.001f)
    }
}
