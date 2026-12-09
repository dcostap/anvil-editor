plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "io.github.dcostap.anvil"
    compileSdk = 37
    ndkVersion = "30.0.16248370"

    defaultConfig {
        applicationId = "io.github.dcostap.anvil"
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
        providers.gradleProperty("anvilReleaseVersion").orNull?.let { version ->
            val parts = version.split('.').map { it.toInt() }
            require(parts.size == 3 && parts[0] in 1..2099 && parts.drop(1).all { it in 0..999 })
            versionName = version
            versionCode = parts[0] * 1_000_000 + parts[1] * 1_000 + parts[2]
        }
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "4.1.2"
        }
    }

    buildFeatures {
        compose = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

// The desktop's terminal font, so a Terminal looks the same on the phone. It stays in the desktop's data folder.
abstract class TerminalFont : DefaultTask() {
    @get:InputFile abstract val font: RegularFileProperty
    @get:OutputDirectory abstract val output: DirectoryProperty

    @TaskAction fun copy() {
        val folder = output.get().asFile.resolve("fonts")
        folder.mkdirs()
        font.get().asFile.copyTo(folder.resolve(font.get().asFile.name), overwrite = true)
    }
}
val terminalFont = tasks.register<TerminalFont>("terminalFont") {
    font.set(rootProject.file("../data/fonts/JetBrainsMono-Regular.ttf"))
}
androidComponents {
    onVariants { variant -> variant.sources.assets?.addGeneratedSourceDirectory(terminalFont, TerminalFont::output) }
}

dependencies {
    val compose = platform("androidx.compose:compose-bom:2026.09.00")
    implementation(compose)
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")

    testImplementation("junit:junit:4.13.2")
    androidTestImplementation(compose)
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
}
