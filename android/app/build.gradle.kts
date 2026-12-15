import java.net.URI
import java.util.Locale

plugins { id("com.android.application") }

val staging = when (providers.gradleProperty("halleStaging")
    .orElse(providers.environmentVariable("HALLE_STAGING")).orNull ?: "0") {
    "0" -> false
    "1" -> true
    else -> error("HALLE_STAGING / -PhalleStaging must be 0 or 1")
}

val packagedAccountOrigin = providers.gradleProperty("halleAccountOrigin")
    .orElse(providers.environmentVariable("HALLE_ACCOUNT_ORIGIN")).orNull.orEmpty().let { raw ->
    if (raw.isEmpty()) return@let ""
    val uri = runCatching { URI(raw) }.getOrNull()
    require(uri != null && uri.scheme == "https" && uri.host != null && uri.userInfo == null &&
        uri.rawQuery == null && uri.rawFragment == null &&
        uri.rawPath in listOf("", "/", "/account/v1", "/account/v1/") &&
        (uri.port == -1 || uri.port in 1..65535) && !uri.rawAuthority.endsWith(':')) {
        "HALLE_ACCOUNT_ORIGIN / -PhalleAccountOrigin must be an HTTPS origin without credentials, query or fragment"
    }
    URI("https", null, uri.host.lowercase(Locale.ROOT), if (uri.port == 443) -1 else uri.port,
        null, null, null).toASCIIString()
}
if (staging) {
    require(packagedAccountOrigin.isNotEmpty()) {
        "HALLE_STAGING=1 (-PhalleStaging=1) requires HALLE_ACCOUNT_ORIGIN (-PhalleAccountOrigin) to be set to the staging HTTPS origin."
    }
}

// The App Link that brings a browser sign-in back into the app belongs to the packaged account
// service and to no other host. A build without one keeps a host that can never resolve or verify,
// so the return link stays in the browser and the typed confirmation code finishes the sign-in.
val accountLinkHost = runCatching { URI(packagedAccountOrigin).host }.getOrNull()?.takeIf { it.isNotBlank() }
    ?: "account.halle.invalid"

val verifyCustomerAccountService = tasks.register<Exec>("verifyCustomerAccountService") {
    // Validate the exact origin embedded in the APK, including Gradle property overrides.
    environment("HALLE_ACCOUNT_ORIGIN", packagedAccountOrigin)
    commandLine("python3", rootProject.file("../scripts/check-account-release.py"))
}
if (!staging) {
    tasks.matching { it.name == "packageRelease" || it.name == "packageReleaseBundle" || it.name == "signReleaseBundle" }
        .configureEach { dependsOn(verifyCustomerAccountService) }
}

android {
    namespace = "app.halle.companion"
    testOptions.unitTests.isIncludeAndroidResources = true
    compileSdk = 36
    buildFeatures { buildConfig = true }
    defaultConfig {
        applicationId = if (staging) "app.halle.companion.staging" else "app.halle.companion"
        manifestPlaceholders["appLabel"] = if (staging) "Imba Context Staging" else "Imba Context"
        manifestPlaceholders["exportPairing"] = (!staging).toString()
        manifestPlaceholders["accountHost"] = accountLinkHost
        minSdk = 31
        targetSdk = 36
        versionCode = 13
        versionName = "0.4.6"
        buildConfigField("boolean", "STAGING", staging.toString())
        buildConfigField("String", "ACCOUNT_ORIGIN", "\"$packagedAccountOrigin\"")
        // A plain Instrumentation (androidTest), so the test APK needs no runner library.
        testInstrumentationRunner = "app.halle.companion.TranscriptSharingInstrumentation"
    }

    val releaseStorePath = System.getenv("ANDROID_KEYSTORE")
    val releaseStorePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
    val releaseKeyAlias = System.getenv("ANDROID_KEY_ALIAS")
    val releaseKeyPassword = System.getenv("ANDROID_KEY_PASSWORD")
    val releaseRequested = gradle.startParameter.taskNames.any { it.contains("release", ignoreCase = true) }
    if (releaseRequested && listOf(releaseStorePath, releaseStorePassword, releaseKeyAlias, releaseKeyPassword).any { it.isNullOrBlank() }) {
        throw GradleException("Release signing requires ANDROID_KEYSTORE, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, and ANDROID_KEY_PASSWORD.")
    }
    signingConfigs {
        if (!releaseStorePath.isNullOrBlank() && !releaseStorePassword.isNullOrBlank()
            && !releaseKeyAlias.isNullOrBlank() && !releaseKeyPassword.isNullOrBlank()) {
            create("release") {
                storeFile = file(releaseStorePath)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }
    buildTypes {
        // Staging debug gets its own suffix so it installs beside the staging release build.
        debug {
            applicationIdSuffix = ".preview"
            if (!staging) manifestPlaceholders["appLabel"] = "Imba Context Preview"
        }
        release {
            isMinifyEnabled = false
            if (signingConfigs.names.contains("release")) signingConfig = signingConfigs.getByName("release")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

/** Copies the synthetic staging tone into a variant's generated asset directory. */
abstract class PrepareStagingTone : DefaultTask() {
    @get:InputFile
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val tone: RegularFileProperty

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @TaskAction
    fun copy() {
        val directory = outputDir.get().asFile
        directory.deleteRecursively()
        check(directory.mkdirs()) { "Could not create $directory" }
        tone.get().asFile.copyTo(directory.resolve("phone-tone.mp4"))
    }
}

if (staging) {
    val stagingTone = rootProject.layout.projectDirectory.file("../coordinator/test-support/phone-tone.mp4")
    androidComponents {
        onVariants { variant ->
            val task = tasks.register<PrepareStagingTone>(
                "prepare${variant.name.replaceFirstChar { it.uppercase() }}StagingTone") { tone.set(stagingTone) }
            // AGP wires asset merging to the task output, so no preBuild dependency is needed.
            variant.sources.assets?.addGeneratedSourceDirectory(task, PrepareStagingTone::outputDir)
        }
    }
}

dependencies {
    implementation("com.google.android.gms:play-services-auth:21.4.0")
    implementation("com.google.mlkit:genai-speech-recognition:1.0.0-alpha2")
    testImplementation("org.robolectric:robolectric:4.16.1")
    implementation("androidx.core:core-ktx:1.15.0")
    // QR scanning for pairing invitations (Órbita "Escanear QR del Mac").
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
