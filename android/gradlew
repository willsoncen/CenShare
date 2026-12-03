#!/bin/sh
# CenShare Gradle Wrapper 启动脚本（极简版）。
# 优先用 gradle/wrapper/gradle-wrapper.jar；若无 wrapper jar 且本机装了 Gradle，
# 直接用本机 gradle。推荐在 Android Studio 里打开一次项目以生成完整 wrapper。
set -e
APP_HOME="$(cd "$(dirname "$0")" && pwd)"
WRAPPER_JAR="$APP_HOME/gradle/wrapper/gradle-wrapper.jar"
if [ -f "$WRAPPER_JAR" ]; then
    exec java -jar "$WRAPPER_JAR" "$@"
elif command -v gradle >/dev/null 2>&1; then
    echo "未找到 gradle-wrapper.jar，改用本机 gradle（建议在 Android Studio 里打开一次以生成 wrapper）" >&2
    exec gradle "$@"
else
    echo "错误：找不到 gradle-wrapper.jar，且本机未安装 Gradle。" >&2
    echo "请在 Android Studio 里打开本项目（会自动下载 Gradle 8.5），或先安装 Gradle 8.5 再跑 gradle wrapper。" >&2
    exit 1
fi
