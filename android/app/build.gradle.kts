import java.net.URI
import java.util.Base64
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

val keystoreProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}

val allowDebugSignedRelease = System.getenv("ALLOW_DEBUG_SIGNED_RELEASE") == "true"

// Fail early, before any task runs, when a release (apk, appbundle, Shorebird) is built
// without the upload key (GAP-056).
val buildsRelease = gradle.startParameter.taskNames.any { it.contains("Release", ignoreCase = true) }
if (buildsRelease && keystoreProperties.isEmpty && !allowDebugSignedRelease) {
    throw GradleException(
        "Release build without android/key.properties: the app would be signed with the debug key. " +
            "Provide key.properties and the upload keystore (CI: ANDROID_* secrets), or set " +
            "ALLOW_DEBUG_SIGNED_RELEASE=true for a local test build that is never distributed."
    )
}

// Android App Links host: the Supabase project this build talks to. Flutter hands every
// --dart-define / --dart-define-from-file entry to Gradle in the `dart-defines` property,
// comma-separated, each entry base64 of "KEY=VALUE". The manifest placeholder below keeps
// the HTTPS intent filter on the same project as the Dart code, with no code edit per
// environment (env/README.md). No define -> stage, exactly as before.
val stageSupabaseHost = "tbcmgdwzarfdgzzmmele.supabase.co"

val dartDefines: Map<String, String> =
    ((project.findProperty("dart-defines") as String?) ?: "")
        .split(",")
        .filter { it.isNotBlank() }
        .mapNotNull { entry ->
            val decoded = runCatching {
                String(Base64.getDecoder().decode(entry.trim()), Charsets.UTF_8)
            }.getOrNull() ?: return@mapNotNull null
            val sep = decoded.indexOf('=')
            if (sep <= 0) null else decoded.substring(0, sep) to decoded.substring(sep + 1)
        }
        .toMap()

val supabaseHost: String = dartDefines["SUPABASE_URL"]
    ?.let { url -> runCatching { URI(url).host }.getOrNull() }
    ?.takeIf { it.isNotBlank() }
    ?: stageSupabaseHost

logger.lifecycle("WASH UP: App Links host = $supabaseHost")

android {
    namespace = "com.alnagar.washup"
    compileSdk = 36
    ndkVersion = "27.0.12077973"

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        applicationId = "com.alnagar.washup"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Read by the App Links intent filters in AndroidManifest.xml.
        manifestPlaceholders["supabaseHost"] = supabaseHost
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties.getProperty("keyAlias")
            keyPassword = keystoreProperties.getProperty("keyPassword")
            storeFile = keystoreProperties.getProperty("storeFile")?.let { file(it) }
            storePassword = keystoreProperties.getProperty("storePassword")
        }
    }

    buildTypes {
        release {
            // GAP-056: a release is always signed with the upload key from
            // android/key.properties. Without it the build fails (check above) instead
            // of silently producing a debug-signed app that Play and later updates
            // reject. For a local test of a release build only, set
            // ALLOW_DEBUG_SIGNED_RELEASE=true to sign it with the debug key.
            signingConfig = signingConfigs.getByName(
                if (keystoreProperties.isEmpty && allowDebugSignedRelease) "debug" else "release"
            )
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
