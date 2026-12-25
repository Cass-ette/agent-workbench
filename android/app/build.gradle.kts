plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

val historyAssetsDirectory = layout.buildDirectory.dir("generated/historyAssets")
val historyAssets = tasks.register<Sync>("prepareHistoryAssets") {
    from(rootProject.file("../backend/chat_runtime.py"))
    from(rootProject.file("../Resources/ChatMarkdown")) { into("ChatMarkdown") }
    from(rootProject.file("../shared/CATPPUCCIN-LICENSE"))
    from(rootProject.file("../Resources/Harness/LICENSE")) { rename { "HARNESS-ICONS-LICENSE" } }
    from(rootProject.file("../backend/agent_reasoning.py"), rootProject.file("../backend/agy_client.py"), rootProject.file("../backend/agy_history.py"))
    from(rootProject.file("../backend/session_history.py"), rootProject.file("../backend/tool_bridge.py"), rootProject.file("../backend/usage_records.py"), rootProject.file("../backend/model_pricing.py"), rootProject.file("../backend/pricing_reference.json"))
    into(historyAssetsDirectory)
}
tasks.named("preBuild") { dependsOn(historyAssets) }

android {
    namespace = "com.cassette.workbench"
    compileSdk = 34
    defaultConfig {
        applicationId = "com.cassette.workbench"
        minSdk = 26
        targetSdk = 34
        versionCode = 53
        versionName = "0.1.51"
        val publicVersion = System.getenv("WORKBENCH_RELEASE_VERSION") ?: versionName
        buildConfigField("String", "RELEASE_VERSION", "\"$publicVersion\"")
        testInstrumentationRunner = "com.cassette.workbench.TerminalInputInstrumentation"
    }
    // CI must explicitly use the restored key instead of the runner's default debug key.
    System.getenv("WORKBENCH_ANDROID_PREVIEW_KEYSTORE_PATH")?.takeIf { it.isNotBlank() }?.let { path ->
        signingConfigs.getByName("debug") {
            storeFile = file(path)
            storePassword = "android"
            keyAlias = "AndroidDebugKey"
            keyPassword = "android"
        }
        // Keep the installed certificate so preview users can upgrade without losing data.
        // The release build remains non-debuggable; the key's old alias is only its identity.
        buildTypes.getByName("release") {
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    buildFeatures { compose = true; buildConfig = true }
    composeOptions { kotlinCompilerExtensionVersion = "1.5.14" }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    packaging { resources.excludes += "/META-INF/{AL2.0,LGPL2.1}" }
    testOptions { unitTests.isReturnDefaultValues = true }
    sourceSets.getByName("main").assets.srcDir(historyAssetsDirectory)
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2024.06.00"))
    implementation("androidx.activity:activity-compose:1.9.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
    implementation("com.google.zxing:core:3.5.3")
    debugImplementation("androidx.compose.ui:ui-tooling")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
