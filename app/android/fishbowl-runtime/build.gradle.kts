import java.io.ByteArrayOutputStream
import java.net.URI
import java.security.MessageDigest
import java.util.zip.ZipFile
import javax.inject.Inject
import org.gradle.process.ExecOperations

plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.aicompanion.fishbowl"
    compileSdk = 36
    ndkVersion = "27.2.12479018"
    defaultConfig {
        minSdk = 24
        ndk { abiFilters += "arm64-v8a" }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

// This library must still be produced when CI skips the Genie CMake build.
// Only the exact pinned node library and our JNI bridge are staged. We never
// install a second STL, enable pickFirst, or replace the verified speech STL.
abstract class NativeHost : DefaultTask() {
    @get:Input abstract val version: Property<String>
    @get:Input abstract val zipHash: Property<String>
    @get:Input abstract val soHash: Property<String>
    @get:Optional @get:InputFile abstract val localZip: RegularFileProperty
    @get:InputFile abstract val bridge: RegularFileProperty
    @get:InputFiles abstract val stl: ConfigurableFileCollection
    @get:Input abstract val requireSpeechStl: Property<Boolean>
    @get:Internal abstract val ndk: DirectoryProperty
    @get:InputFile abstract val ndkRevision: RegularFileProperty
    @get:OutputDirectory abstract val output: DirectoryProperty
    @get:Inject abstract val commands: ExecOperations

    private fun digest(file: File): String {
        val hash = MessageDigest.getInstance("SHA-256")
        file.inputStream().buffered().use { input ->
            val buf = ByteArray(65536)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                hash.update(buf, 0, n)
            }
        }
        return hash.digest().joinToString("") { "%02x".format(it) }
    }

    private fun archive(): File {
        localZip.orNull?.let { return it.asFile }
        val tag = version.get()
        val target = temporaryDir.resolve("nodejs-mobile-android-$tag.zip")
        if (target.isFile && digest(target) == zipHash.get()) return target
        val url = "https://github.com/fogtape/nodejs-mobile/releases/download/v$tag/" + target.name
        URI.create(url).toURL().openConnection().apply {
            connectTimeout = 30000
            readTimeout = 120000
        }.getInputStream().use { input ->
            target.outputStream().use { input.copyTo(it) }
        }
        return target
    }

    @TaskAction fun prepare() {
        val zip = archive()
        check(digest(zip) == zipHash.get()) { "Unexpected nodejs-mobile archive" }
        val abi = "arm64-v8a"
        val out = output.get().asFile.resolve(abi).apply { mkdirs() }
        val node = out.resolve("libnode.so")
        ZipFile(zip).use { z ->
            z.getInputStream(requireNotNull(z.getEntry("bin/$abi/libnode.so"))).use { input ->
                node.outputStream().use { input.copyTo(it) }
            }
        }
        check(digest(node) == soHash.get()) { "Unexpected arm64 libnode.so" }
        val prebuilt = ndk.get().asFile.resolve("toolchains/llvm/prebuilt").listFiles()
            .orEmpty().single { it.isDirectory && it.resolve("bin").isDirectory }
        val suffix = if (prebuilt.name.startsWith("windows")) ".exe" else ""
        val bin = prebuilt.resolve("bin")
        val speech = stl.files.singleOrNull { it.isFile }
        if (requireSpeechStl.get()) check(speech != null) { "Missing verified Genie libc++_shared.so" }
        val libcpp = speech ?: prebuilt.resolve("sysroot/usr/lib/aarch64-linux-android/libc++_shared.so")
        fun symbols(file: File, filter: String): Set<String> {
            val bytes = ByteArrayOutputStream()
            commands.exec {
                commandLine(bin.resolve("llvm-nm$suffix"), "-D", filter, "--format=posix", file)
                standardOutput = bytes
            }
            return bytes.toString("UTF-8").lineSequence()
                .filter { filter != "--undefined-only" || it.substringAfter(' ').trimStart().startsWith('U') }
                .map { it.substringBefore(' ') }
                .filterNot { it.contains("@LIBC") }
                .map { it.substringBefore('@') }.toSet()
        }
        val imports = symbols(node, "--undefined-only").filter {
            it.startsWith("_Z") || it.startsWith("__cxa_") ||
                it == "__dynamic_cast" || it == "__emutls_get_address" || it == "__gxx_personality_v0"
        }
        val missing = imports - symbols(libcpp, "--defined-only")
        check(imports.isNotEmpty() && missing.isEmpty()) {
            "Existing libc++_shared.so cannot resolve libnode.so C++ imports: " + missing.take(6)
        }
        commands.exec {
            commandLine(
                bin.resolve("clang++$suffix"), "--target=aarch64-linux-android24",
                "-std=c++17", "-O2", "-fvisibility=hidden", "-fPIC", "-shared",
                "-fno-exceptions", "-fno-rtti", "-nostdlib++", "-Wl,-z,defs",
                "-Wl,-z,max-page-size=16384", "-Wl,-soname,libfishbowl_node.so",
                bridge.get().asFile, node, "-o", out.resolve("libfishbowl_node.so")
            )
        }
    }
}

abstract class HostAssets : DefaultTask() {
    @get:InputDirectory abstract val host: DirectoryProperty
    @get:InputDirectory abstract val upstream: DirectoryProperty
    @get:OutputDirectory abstract val output: DirectoryProperty

    @TaskAction fun prepare() {
        val target = output.get().asFile.resolve("fishbowl")
        target.deleteRecursively()
        val files = sortedMapOf<String, File>()
        fun collect(root: File, prefix: String, allowed: (String) -> Boolean) {
            for (file in root.walkTopDown().filter { it.isFile }) {
                val path = file.relativeTo(root).invariantSeparatorsPath
                if (allowed(path)) files["$prefix/$path"] = file
            }
        }
        collect(host.get().asFile, "island_host") {
            "node_modules" !in it.split('/') && !it.endsWith(".test.mjs") &&
                (it.endsWith(".mjs") || it.endsWith(".js") || it.endsWith(".json"))
        }
        collect(upstream.get().asFile, "vendor/fishbowl-dsh") {
            it.startsWith("lib/") && !it.endsWith(".py") && !it.endsWith(".md") ||
                it.startsWith("locale/") || it == "package.json" || it == "cordis.patch.yml" || it == "LICENSE"
        }
        check("island_host/entry.mjs" in files)
        check("vendor/fishbowl-dsh/lib/index.js" in files)
        check("vendor/fishbowl-dsh/package.json" in files)
        check("vendor/fishbowl-dsh/LICENSE" in files)
        val manifest = files.map { (path, source) ->
            val dest = source.copyTo(target.resolve(path))
            val hash = MessageDigest.getInstance("SHA-256").digest(dest.readBytes())
                .joinToString("") { "%02x".format(it) }
            "$hash  $path"
        }.joinToString("\n")
        target.resolve("manifest.sha256").writeText(manifest)
    }
}

val selectedNdk = androidComponents.sdkComponents.ndkDirectory
val sdkRoot = rootProject.layout.projectDirectory
val localArchive = providers.environmentVariable("FISHBOWL_NODE_ZIP")
val skipSpeech = providers.gradleProperty("skipGenieNativeBuild").map(String::toBoolean).orElse(false)
androidComponents.onVariants { variant ->
    val suffix = variant.name.replaceFirstChar { it.uppercase() }
    val nativeHost = tasks.register<NativeHost>("prepare" + suffix + "Node") {
        version.set("24.22.1-0")
        zipHash.set("d6fd9f610fe5d81fede8f0d400c5a62723247725a19831835f15abf4f0604250")
        soHash.set("fd0212ffe75fe0e4843642644deffc2658174a5a2bf3803fecab4e8fafec651b")
        if (localArchive.isPresent) localZip.fileValue(file(localArchive.get()))
        bridge.set(layout.projectDirectory.file("src/main/cpp/node_bridge.cpp"))
        stl.from(sdkRoot.file("app/src/main/jniLibs/arm64-v8a/libc++_shared.so"))
        requireSpeechStl.set(skipSpeech)
        ndk.set(selectedNdk)
        ndkRevision.set(selectedNdk.map { it.file("source.properties") })
    }
    val scripts = tasks.register<HostAssets>("prepare" + suffix + "IslandScripts") {
        host.set(sdkRoot.dir("../island_host"))
        upstream.set(sdkRoot.dir("../vendor/fishbowl-dsh"))
    }
    requireNotNull(variant.sources.jniLibs).addGeneratedSourceDirectory(nativeHost, NativeHost::output)
    requireNotNull(variant.sources.assets).addGeneratedSourceDirectory(scripts, HostAssets::output)
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}
