plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "org.starlingsocial.starling"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "org.starlingsocial.starling"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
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

    // Merged Arti/Tor + rust-libp2p FFI bridge. `libstarling_bridge.so` is
    // produced by `native/starling_bridge/build.sh android` for arm64-v8a +
    // x86_64 and dropped into `src/main/jniLibs/<arch>/`. AGP picks up the
    // default path automatically — no sourceSets override needed — but we keep
    // the legacy packaging flag on so the .so survives APK packaging when the
    // NDK strips symbols differently across build types.
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Bespoke QR scanner (Plan 08). CameraX (AndroidX, no Google Play Services)
    // + ZXing pure-Java decoder (no Google ML Kit). The com.google.zxing
    // namespace is a historical artifact — the lib has zero runtime Google
    // dependencies.
    implementation("androidx.camera:camera-core:1.4.2")
    implementation("androidx.camera:camera-camera2:1.4.2")
    implementation("androidx.camera:camera-lifecycle:1.4.2")
    implementation("androidx.camera:camera-view:1.4.2")
    implementation("com.google.zxing:core:3.5.3")
}
