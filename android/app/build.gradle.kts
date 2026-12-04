// CenShare Android 客户端 — app 模块构建文件
// 依赖说明：只用 OkHttp（信令 WebSocket + 文件传输）与 NanoHTTPD（本机接收服务），无其他冷门依赖。
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "cn.cen.censhare"
    compileSdk = 34

    defaultConfig {
        applicationId = "cn.cen.censhare"
        minSdk = 26
        targetSdk = 34
        versionCode = 12
        versionName = "1.0.11"
        buildConfigField("String", "BUILD_TIME", "\"${System.getenv("CENSHARE_BUILD_TIME") ?: ""}\"")
        buildConfigField("String", "COMMIT_SHA", "\"${System.getenv("CENSHARE_COMMIT_SHA") ?: ""}\"")

        // 中转地址与口令：缺省都为空，不再编译时注入。
        // 用户在 App 设置里自己填，存在本地 SharedPreferences 里。
        // 不要在这里写死真实地址或口令，也不要从环境变量读。
    }

    // v1 + v2 都签：只签 v2 的 APK 在部分机型（Pixel）上
    // 经 Package Installer 安装会直接报“应用未安装”，
    // 连 Play Protect 提示都出不来。
    // 注意：这里引用 debug keystore，workflow 里“Ensure debug keystore
    // exists”那步会在 Gradle 配置之前先把它生成好，否则配置期
    // 读不到 keystore 文件会直接让构建失败。
    signingConfigs {
        getByName("debug") {
            isV1SigningEnabled = true
            isV2SigningEnabled = true
        }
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

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        viewBinding = true
        buildConfig = true
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("com.google.android.material:material:1.12.0")
    implementation("androidx.constraintlayout:constraintlayout:2.1.4")

    // 网络：WebSocket 信令 + 分块文件传输
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    // 协程：传输在 IO 线程跑，进度回主线程
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.0")
    // 本机接收服务：53317 端口 HTTP 接收（直连第 1、2 层）
    // 注：2.3.2 未发布到 Maven Central（最高只有 2.3.1），故用 2.3.1；API 兼容。
    implementation("org.nanohttpd:nanohttpd:2.3.1")
}
