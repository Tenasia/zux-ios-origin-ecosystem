plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
}

// versionCode = commit count (same scheme as the Mac app); 1 when not in a git checkout.
val commitCount = try {
    ProcessBuilder("git", "rev-list", "--count", "HEAD").directory(rootDir).start()
        .inputStream.bufferedReader().readText().trim().toInt()
} catch (e: Exception) { 1 }

android {
    namespace = "com.tenasia.orbit"
    compileSdk = 36
    defaultConfig {
        applicationId = "com.tenasia.orbit"
        minSdk = 29
        targetSdk = 36
        versionCode = (findProperty("orbitReleaseCode") as String?)?.toInt() ?: commitCount
        versionName = (findProperty("versionName") as String?) ?: "0.0.0-dev"
    }
    // Release signing comes from env (scripts/release-android.sh); absent = unsigned release.
    val ks = System.getenv("ORBIT_KEYSTORE")
    if (ks != null) {
        signingConfigs.create("release") {
            storeFile = file(ks)
            storePassword = System.getenv("ORBIT_KEYSTORE_PASSWORD")
            keyAlias = System.getenv("ORBIT_KEY_ALIAS") ?: "orbit"
            keyPassword = System.getenv("ORBIT_KEYSTORE_PASSWORD")
        }
        buildTypes.getByName("release").signingConfig = signingConfigs.getByName("release")
    }
    buildFeatures { compose = true; buildConfig = true }
}

dependencies {
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.material3)
    implementation(libs.activity.compose)
    implementation(libs.core.ktx)
    implementation(project(":protocol"))
    implementation(libs.serialization.json)
    implementation(libs.coroutines.android)
    implementation(libs.camerax.core)
    implementation(libs.camerax.camera2)
    implementation(libs.camerax.lifecycle)
    implementation(libs.camerax.view)
    implementation(libs.zxing.core)
    implementation(libs.haze)
    testImplementation(libs.coroutines.test)
    testImplementation(libs.junit)
    testImplementation(libs.kotlin.test.junit)
}
