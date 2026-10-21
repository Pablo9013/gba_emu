plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.whitebullstudio.gba_emu"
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
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.whitebullstudio.gba_emu"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24 // required by the native mGBA bridge
        targetSdk = flutter.targetSdkVersion
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
        }
        externalNativeBuild {
            cmake {
                // Oboe requires the shared C++ runtime (the NDK defaults to
                // static). The NDK then bundles libc++_shared.so into the APK.
                arguments += "-DANDROID_STL=c++_shared"
            }
        }
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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
