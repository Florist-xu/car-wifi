#!/usr/bin/env sh
# 更新到最新版并启动
cd "$(dirname "$0")" || exit 1
git pull --ff-only || { echo "更新失败, 请检查网络后重试"; exit 1; }
exec sh start.sh "$@"
