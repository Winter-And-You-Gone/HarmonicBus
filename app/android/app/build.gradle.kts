import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing comes from app/android/key.properties (gitignored; keystore
// itself lives outside the repository, X:\keys by convention). Without the
// file the release build falls back to the debug key so `flutter build apk
// --release` stays usable for smoke tests — such an APK must never ship.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        FileInputStream(keystorePropertiesFile).use { load(it) }
    }
}

android {
    namespace = "dev.harmonicbus.harmonic_bus"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // Java 21 工具链（JAVA_HOME=jdk-21）+ 字节码目标 21；AGP 9 的 D8
        // 对 minSdk 29 做 desugar，无兼容问题。
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
    }

    defaultConfig {
        applicationId = "dev.harmonicbus.harmonic_bus"
        // minSdk 29：AudioPlaybackCapture 自 Android 10 (API 29) 起才可用，
        // 采集端系统声音采集依赖它（docs/architecture.md）。
        // targetSdk 36：Android 16 基线；compileSdk 随 Flutter 插件（36）。
        minSdk = 29
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystorePropertiesFile.exists()) {
            create("release") {
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                logger.warn(
                    "key.properties not found: release APK will be signed with the " +
                        "DEBUG key. Do not distribute it; see docs/user-guide.md.",
                )
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_21
    }
}

flutter {
    source = "../.."
}

dependencies {
    // 采集通路 Kotlin 单测（授权状态机 / AudioRecord 参数构造 / 16→32bit 转换 /
    // 锁配对）均为纯 JVM 逻辑，不引入 Robolectric。
    testImplementation("junit:junit:4.13.2")
}
