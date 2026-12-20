import org.gradle.api.GradleException
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: android/key.properties (never committed, see
// key.properties.example and docs/release/deploy.md). Release builds fail
// fast without it unless -PallowDebugReleaseSigning=true is explicitly passed
// for local non-distributable testing.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseKey = keystorePropertiesFile.exists()
val allowDebugReleaseSigning =
    (project.findProperty("allowDebugReleaseSigning") as String?)?.toBoolean() == true
val isReleaseTask = gradle.startParameter.taskNames.any {
    it.contains("Release", ignoreCase = true) || it.contains("bundle", ignoreCase = true)
}

if (hasReleaseKey) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
} else if (isReleaseTask && !allowDebugReleaseSigning) {
    throw GradleException(
        "Missing android/key.properties for release signing. " +
            "Copy android/key.properties.example to android/key.properties and configure your upload keystore, " +
            "or pass -PallowDebugReleaseSigning=true for local non-distributable testing."
    )
}

android {
    namespace = "com.cashiera.cashiera"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.cashiera.cashiera"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // From pubspec.yaml `version: x.y.z+code`.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKey) {
            fun requiredProp(name: String): String {
                val value = keystoreProperties.getProperty(name)?.trim()
                if (value.isNullOrEmpty()) {
                    throw GradleException("Missing required property '$name' in android/key.properties")
                }
                return value
            }

            val resolvedStoreFile = rootProject.file(requiredProp("storeFile"))
            if (isReleaseTask && !resolvedStoreFile.exists()) {
                throw GradleException(
                    "Keystore file '${resolvedStoreFile.path}' configured in android/key.properties does not exist. " +
                        "Use forward slashes (/) in storeFile on Windows."
                )
            }

            create("release") {
                keyAlias = requiredProp("keyAlias")
                keyPassword = requiredProp("keyPassword")
                storeFile = resolvedStoreFile
                storePassword = requiredProp("storePassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = when {
                hasReleaseKey -> signingConfigs.getByName("release")
                allowDebugReleaseSigning -> signingConfigs.getByName("debug")
                else -> null
            }
            // Keep R8 shrinking disabled until proguard-rules.pro is configured and
            // verified against all Flutter plugins.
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
