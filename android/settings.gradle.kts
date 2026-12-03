pluginManagement {
    repositories {
        // 本地镜像（tools/mirror.py 生成）：本机 JVM 不能联网，插件全部从这里取。
        // 删掉这一行即恢复在线解析。
        maven { url = uri("$rootDir/.m2repo") }
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        // 本地镜像（tools/mirror.py 生成）：本机 JVM 不能联网，依赖全部从这里取。
        maven { url = uri("$rootDir/.m2repo") }
        google()
        mavenCentral()
    }
}
rootProject.name = "CenShare"
include(":app")
