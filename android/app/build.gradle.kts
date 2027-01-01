import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Upload-key signing. The keystore and its passwords live in android/key.properties
// (git-ignored, never committed). When the file is absent — e.g. a fresh checkout or
// CI without the secret — we fall back to debug signing so `flutter run --release`
// still works. See README "Release signing" for the keytool command.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseSigning = keystorePropertiesFile.exists()
if (hasReleaseSigning) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "com.whitebullstudio.gbabullemulator"
    // Raised to 36: file_picker and other plugins require compiling against API 36+.
    compileSdk = 36
    // Pinned to an NDK version installed on this machine (SDK Manager → SDK Tools).
    // Must be >= the highest version any plugin requires (file_picker needs 28.2.13676358).
    ndkVersion = "28.2.13676358"

    externalNativeBuild {
        cmake {
            path = file("../../native/CMakeLists.txt")
            version = "3.22.1" // matches the CMake installed via the SDK Manager
        }
    }

    // Oboe ships as an AAR with a prefab package, consumed by find_package(oboe)
    // in native/CMakeLists.txt.
    buildFeatures {
        prefab = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Permanent Play identity — must never change after the first upload.
        applicationId = "com.whitebullstudio.gbabullemulator"
        minSdk = 24 // required by the native mGBA bridge
        // Google Play requires new apps to target API 36 (Android 16) as of the
        // 31 Aug 2026 deadline. compileSdk is 36 to match.
        targetSdk = 36
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
        }
        externalNativeBuild {
            cmake {
                // Oboe requires the shared C++ runtime (the NDK defaults to
                // static). The NDK then bundles libc++_shared.so into the APK.
                arguments += "-DANDROID_STL=c++_shared"
                // v2.2 Together netplay (docs §16-17): shipped as of I2.5 (real two-phone trade
                // bit-identical, per-console saves, audio). Compiled into ALL build types.
                arguments += "-DGBA_ENABLE_TOGETHER=ON"
            }
        }
        // Version name + monotonically increasing build number come from
        // pubspec.yaml (version: x.y.z+BUILD). See README "Versioning".
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            if (hasReleaseSigning) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = (keystoreProperties["storeFile"] as String?)?.let { file(it) }
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                // Fall back to debug keys so release builds still run locally.
                signingConfigs.getByName("debug")
            }
        }
        debug {
            externalNativeBuild {
                cmake {
                    // Native diagnostic logs (gba.netlink / gba.link / gba.audio / mGBA) to logcat
                    // in dev builds only; release stays silent. Merges with defaultConfig's args.
                    arguments += "-DGBA_DEBUG_LOG=ON"
                }
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Low-latency audio for the native emulation thread (see native/audio_android.cpp).
    // Provides the prefab package used by find_package(oboe REQUIRED CONFIG).
    implementation("com.google.oboe:oboe:1.9.3")
}
