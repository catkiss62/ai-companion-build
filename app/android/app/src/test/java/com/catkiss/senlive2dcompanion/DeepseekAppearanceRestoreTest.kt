package com.catkiss.senlive2dcompanion

import android.content.Context
import com.aicompanion.localfirst.PortableCompanionState
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class DeepseekAppearanceRestoreTest {
    private lateinit var context: Context
    @Before fun setup() {
        context = RuntimeEnvironment.getApplication()
        for (name in listOf("deepseek_appearance","deepseek_stage","deepseek_motion","caicai_stage","caicai_appearance",Live2DProfiles.REGISTRY))
            context.getSharedPreferences(name,0).edit().clear().commit()
        Live2DProfiles.restored(context)
    }
    private fun smallTarget(value: Float) {
        val model=DeepseekAvatarModel(context)
        model.form(true)
        assertTrue(model.trace(),model.trace().contains("target=$value "))
        model.form(false)
        assertTrue(model.trace(),model.trace().contains("target=0.0 "))
        model.form(true)
        assertTrue(model.trace(),model.trace().contains("target=$value "))
    }
    @Test fun absentValueUsesNewDefaultButSavedZeroAndOldValuesAlwaysWinOnRecreation() {
        smallTarget(.55f)
        for (value in listOf(0f,.63f,.8f,1f)) {
            context.getSharedPreferences("deepseek_appearance",0).edit().putFloat("smallForm",value).commit()
            smallTarget(value)
            smallTarget(value) // A new model after switch/recreation reads the same value.
        }
        assertFalse(context.getSharedPreferences("caicai_appearance",0).contains("smallForm"))
    }
    @Test fun formPreviewTracksRealChangesAndNeverReplacesTheSavedSize() {
        val prefs = context.getSharedPreferences("deepseek_appearance", 0)
        for (saved in listOf(0f, .63f, 1f)) {
            prefs.edit().putFloat("smallForm", saved).commit()
            val model = DeepseekAvatarModel(context)
            fun target(expected: Float) {
                assertTrue(model.trace(), model.trace().contains("target=$expected "))
            }
            model.form(false)
            model.previewForm(DeepseekAvatarModel.FormPreview.SMALL)
            target(saved)
            model.previewForm(DeepseekAvatarModel.FormPreview.CHIBI)
            target(1f)
            model.previewForm(DeepseekAvatarModel.FormPreview.CURRENT)
            target(0f)
            model.previewForm(DeepseekAvatarModel.FormPreview.CHIBI)
            model.form(true)
            target(saved)
            model.previewForm(DeepseekAvatarModel.FormPreview.NORMAL)
            target(0f)
            model.previewForm(DeepseekAvatarModel.FormPreview.CURRENT)
            target(saved)
            model.previewForm(DeepseekAvatarModel.FormPreview.SMALL)
            model.form(false)
            target(0f)
            model.previewForm(DeepseekAvatarModel.FormPreview.CHIBI)
            assertEquals(saved, prefs.getFloat("smallForm", -1f), 0f)
            smallTarget(saved)
        }
    }
    @Test fun archiveRoundTripsSizeAnchorAndCaicaiHeadBoxThenNewModelUsesRestoredTarget() {
        context.getSharedPreferences("deepseek_appearance",0).edit().putFloat("smallForm",.63f).commit()
        context.getSharedPreferences("deepseek_stage",0).edit().putFloat("anchorX",.44f).putFloat("anchorY",.31f).commit()
        context.getSharedPreferences("caicai_stage",0).edit().putFloat("headLeft",.21f).putFloat("headTop",.1f)
            .putFloat("headRight",.75f).putFloat("headBottom",.4f).commit()
        var refreshes=0
        val portable=PortableCompanionState(context,CaicaiModelRepository(context),releaseModel={},refreshPreferences={refreshes++})
        val snapshot=portable.begin()
        val preferences=snapshot["preferences"] as Map<*,*>
        portable.finish(snapshot["token"] as String,true)
        context.getSharedPreferences("deepseek_appearance",0).edit().putFloat("smallForm",.9f).commit()
        context.getSharedPreferences("deepseek_stage",0).edit().putFloat("anchorY",.8f).commit()
        context.getSharedPreferences("caicai_stage",0).edit().putFloat("headLeft",.3f).commit()
        val token=portable.begin()["token"] as String
        portable.apply(token,preferences,restoreModels=false)
        portable.finish(token,true)
        assertTrue(refreshes>0)
        smallTarget(.63f)
        assertTrue(DeepseekAvatarModel(context).trace().contains("anchor=0.44,0.31"))
        val head=context.getSharedPreferences("caicai_stage",0)
        for ((key,value) in mapOf("headLeft" to .21f,"headTop" to .1f,"headRight" to .75f,"headBottom" to .4f))
            assertEquals(value,head.getFloat(key,0f),0f)
    }

    @Test fun expressionStrengthRoundTripsAcrossAvatarAndFullBackup() {
        val portable = PortableCompanionState(context, CaicaiModelRepository(context), releaseModel={}, refreshPreferences={})
        val prefs = context.getSharedPreferences("deepseek_motion", 0)
        val profile = Live2DProfiles.DEEPSEEK
        val oldState = portable.captureAvatar(profile)
        prefs.edit().putBoolean("strongExpression", false).commit()
        prefs.edit().putBoolean("continuousSpeech", false).commit()
        prefs.edit().putBoolean("expressiveSpeech", false).commit()
        prefs.edit().putInt("speechIdlePercent",31).commit()
        val light = portable.captureAvatar(profile)
        val archive = portable.begin()
        portable.finish(archive["token"] as String, true)
        prefs.edit().putBoolean("strongExpression", true).commit()
        prefs.edit().putBoolean("continuousSpeech", true).commit()
        prefs.edit().putBoolean("expressiveSpeech", true).commit()
        prefs.edit().putInt("speechIdlePercent",80).commit()
        val heavy = portable.captureAvatar(profile)
        portable.applyAvatar(profile, light)
        assertFalse(prefs.getBoolean("strongExpression", true))
        assertFalse(prefs.getBoolean("continuousSpeech", true))
        assertFalse(prefs.getBoolean("expressiveSpeech", true))
        assertEquals(31, prefs.getInt("speechIdlePercent",15))
        portable.applyAvatar(profile, heavy)
        assertEquals(80, prefs.getInt("speechIdlePercent",15))
        assertTrue(prefs.getBoolean("strongExpression", false))
        assertTrue(prefs.getBoolean("continuousSpeech", false))
        assertTrue(prefs.getBoolean("expressiveSpeech", false))
        val token = portable.begin()["token"] as String
        portable.apply(token, archive["preferences"] as Map<*, *>, restoreModels=false)
        portable.finish(token, true)
        assertFalse(prefs.getBoolean("strongExpression", true))
        assertFalse(prefs.getBoolean("continuousSpeech", true))
        assertFalse(prefs.getBoolean("expressiveSpeech", true))
        assertEquals(31, prefs.getInt("speechIdlePercent",15))
        portable.applyAvatar(profile, oldState)
        assertTrue(prefs.getBoolean("strongExpression", true))
        assertTrue(prefs.getBoolean("continuousSpeech", true))
        assertTrue(prefs.getBoolean("expressiveSpeech", true))
        assertEquals(15, prefs.getInt("speechIdlePercent",15))
    }

    @Test fun mouthDefaultsToCatAndLegacyZeroArchivesDoNotReplaceASavedArc() {
        val prefs=context.getSharedPreferences("deepseek_appearance",0)
        assertEquals(-1f,DeepseekAvatarModel(context).mouthStyle(),0f)
        for ((saved,effective) in listOf(0f to -1f,-1f to -1f,1f to 1f)) {
            prefs.edit().putFloat("MouthPressLipOpen",saved).commit()
            assertEquals(effective,DeepseekAvatarModel(context).mouthStyle(),0f)
            val portable=PortableCompanionState(context,CaicaiModelRepository(context),releaseModel={},refreshPreferences={})
            val snapshot=portable.begin();val preferences=snapshot["preferences"] as Map<*,*>
            portable.finish(snapshot["token"] as String,true)
            prefs.edit().putFloat("MouthPressLipOpen",-effective).commit()
            val token=portable.begin()["token"] as String
            portable.apply(token,preferences,restoreModels=false);portable.finish(token,true)
            assertEquals(effective,DeepseekAvatarModel(context).mouthStyle(),0f)
            assertFalse(context.getSharedPreferences("caicai_appearance",0).contains("MouthPressLipOpen"))
        }
    }
}
