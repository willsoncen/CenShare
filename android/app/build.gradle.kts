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
        versionCode = 1
        versionName = "1.0.0"

        // 中转地址与口令：只从构建环境变量读，代码里不写死真实地址和口令。
        // RELAY_PUBLIC_URL：中转 HTTPS 根地址，如 https://relay.example.com；
        //   读不到时用占位地址。RelayClient 连的是由它推导出的 wss://…/ws。
        // RELAY_AUTH_TOKEN：中转口令（与服务端 RELAY_AUTH_TOKEN 一致）；
        //   读不到时为空，连接时不带 token。发布构建时由 CI 从 Secret 注入。
        val relayPublicUrl = System.getenv("RELAY_PUBLIC_URL")
            ?.trim()?.trimEnd('/')?.takeIf { it.isNotEmpty() }
            ?: "https://relay.example.com"
        val relayWsUrl = relayPublicUrl
            .replaceFirst(Regex("^https://"), "wss://")
            .replaceFirst(Regex("^http://"), "ws://")
            .let { if (it.endsWith("/ws")) it else "$it/ws" }
        val relayToken = System.getenv("RELAY_AUTH_TOKEN")?.trim() ?: ""
        buildConfigField("String", "RELAY_URL", "\"$relayWsUrl\"")
        buildConfigField(
            "String",
            "RELAY_TOKEN",
            "\"${relayToken.replace("\\", "\\\\").replace("\"", "\\\"")}\"",
        )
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
