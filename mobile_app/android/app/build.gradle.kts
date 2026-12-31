import java.util.Properties
import java.io.FileInputStream
import java.util.Base64

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Load signing config from android/key.properties (kept out of VCS).
val keystoreProperties = Properties()
// BOOKLEDGER_KEY_PROPERTIES may point at a key.properties elsewhere (another
// checkout or worktree), so a build can be release-signed without copying the
// file. Unset = android/key.properties, as before.
val keystorePropertiesFile = System.getenv("BOOKLEDGER_KEY_PROPERTIES")
    ?.takeIf { it.isNotBlank() }
    ?.let { file(it) }
    ?: rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

// Which store this build is for. The Flutter tool hands every --dart-define to
// Gradle as one base64-encoded, comma-separated property, so the same switch
// the Dart code reads (lib/core/update/distribution.dart) is decoded here:
//
//   flutter build apk --release                                       GitHub APK
//   flutter build appbundle --release --dart-define=DISTRIBUTION=play Google Play
//
// The GitHub APK is the default and is unchanged. The Play build gets the
// overlay manifest in src/play/, which removes the permissions the in-app
// updater needs (installing an APK is not allowed for a Play app).
val dartDefines: Map<String, String> =
    (project.findProperty("dart-defines") as String?)
        ?.split(",")
        ?.mapNotNull { enc ->
            runCatching { String(Base64.getDecoder().decode(enc)) }.getOrNull()
        }
        ?.mapNotNull { kv ->
            val i = kv.indexOf('=')
            if (i > 0) kv.substring(0, i) to kv.substring(i + 1) else null
        }
        ?.toMap()
        ?: emptyMap()
val isPlayBuild = dartDefines["DISTRIBUTION"]?.trim()?.lowercase() == "play"

android {
    namespace = "com.ledgr.mobile_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // Required by ota_update (in-app updater).
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.ledgr.mobile_app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    if (isPlayBuild) {
        // Release is the only variant uploaded to Play. A build-type manifest
        // outranks main and every plugin, so its tools:node="remove" wins.
        sourceSets.getByName("release").manifest.srcFile("src/play/AndroidManifest.xml")
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties["keyAlias"] as String?
            keyPassword = keystoreProperties["keyPassword"] as String?
            // Absolute paths (keystore lives outside the repo, in
            // ~/Documents/StockMate-keys) pass through; relative ones stay
            // resolved against android/ as before.
            storeFile = keystoreProperties["storeFile"]?.let {
                val p = it as String
                if (p.startsWith("/")) file(p) else file("../$p")
            }
            storePassword = keystoreProperties["storePassword"] as String?
        }
    }

    buildTypes {
        release {
            // Use release signing if keystore present, fall back to debug otherwise.
            signingConfig = if (keystorePropertiesFile.exists())
                signingConfigs.getByName("release")
            else
                signingConfigs.getByName("debug")
            // R8 for the Play bundle only (Play's DEX optimisation rule). The
            // GitHub APK is built as before. Resources are left as they are.
            isMinifyEnabled = isPlayBuild
            isShrinkResources = false
            if (isPlayBuild) {
                proguardFiles(
                    getDefaultProguardFile("proguard-android-optimize.txt"),
                    "proguard-rules.pro",
                )
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
}
