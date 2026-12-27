plugins {
    id("com.android.application") version "8.9.1"
    id("org.jetbrains.kotlin.android") version "2.1.0"
}

val syncImportSources = tasks.register<Sync>("syncImportSources") {
    from("../../android/app/src/main/kotlin/com/catkiss/senlive2dcompanion") {
        include("Live2DProfiles.kt", "CaicaiModelRepository.kt", "CaicaiModelPaths.kt", "CaicaiDiagnostics.kt", "CaicaiStagePreferences.kt", "CaicaiStageVisibility.kt")
    }
    from("../../android/app/src/main/kotlin/com/aicompanion/localfirst") {
        include("NativeMemoryGalaxyActivity.kt", "MemoryGalaxyFiles.kt", "PortableCompanionState.kt")
        include("CalendarReminderSchedule.kt", "CalendarReminderRuntime.kt", "CalendarReminderCard.kt", "CalendarReminderCardHost.kt")
        include("CreativeWebSandbox.kt", "PlaybackSessionRegistry.kt")
        include("OverlayHistoryRefreshState.kt", "DownloadWorkspace.kt", "WorkQuizBrowser.kt", "WorkPublicPage.kt")
        include("GeneratedImageLibrary.kt", "SongLibraryFiles.kt")
        include("singing/SingingDecode.kt", "singing/SingingPcm.kt", "singing/SingingPerformance.kt", "singing/SingingCheckpoints.kt")
    }
    into(layout.buildDirectory.dir("generated/import-sources"))
}

val syncGalaxyAssets = tasks.register<Sync>("syncGalaxyAssets") {
    from("../../assets/memory_galaxy")
    into(layout.buildDirectory.dir("generated/galaxy-assets/flutter_assets/assets/memory_galaxy"))
}

val syncSingingTestAudio = tasks.register<Sync>("syncSingingTestAudio") {
    from("../../android/app/src/main/res/raw/companion_soft.ogg")
    into(layout.buildDirectory.dir("generated/singing-test-assets"))
}

android {
    namespace = "com.catkiss.senlive2dcompanion.smoke"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.catkiss.senlive2dcompanion.smoke"
        minSdk = 26
        targetSdk = 35
        versionCode = 285
        versionName = "0.42.41"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk { abiFilters += "x86_64" }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    sourceSets.getByName("main") {
        // Compile the actual production renderer, import repository and diagnostics.
        // No copied host implementation, private model, Flutter or TTS payload.
        java.srcDirs("../../android/app/src/main/java", layout.buildDirectory.dir("generated/import-sources"))
        java.exclude("io/flutter/**")
        assets.srcDir("../../android/app/src/main/assets")
        assets.srcDir(layout.buildDirectory.dir("generated/galaxy-assets"))
        assets.include("work_page.js", "com/live2d/**", "sen-default-profile-v1.json", "maid-parameter-semantics-v1.json", "flutter_assets/assets/memory_galaxy/**")
    }
    sourceSets.getByName("androidTest").assets.srcDir(layout.buildDirectory.dir("generated/singing-test-assets"))
}
tasks.named("preBuild").configure { dependsOn(syncImportSources, syncGalaxyAssets, syncSingingTestAudio) }

dependencies {
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation(files("../../android/app/libs/Live2DCubismCore.aar"))
    androidTestImplementation("androidx.test:core:1.6.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}
