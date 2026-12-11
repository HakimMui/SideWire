plugins {
    id("com.android.application")
}

android {
    namespace = "com.sidewire.receiver"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.sidewire.receiver"
        minSdk = 26
        targetSdk = 36
        versionCode = 1
        versionName = "1.0.0"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    // Zero third-party / GMS dependencies: pure Android SDK + Kotlin stdlib
}
