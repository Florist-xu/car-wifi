#!/usr/bin/env sh
# 更新到最新版并启动 (data/ 里的密码和证书会保留)
cd "$(dirname "$0")" || exit 1
URL=https://github.com/Florist-xu/car-wifi/archive/refs/heads/main.tar.gz
if [ -d .git ]; then
  git pull --ff-only || { echo "更新失败, 请检查网络后重试"; exit 1; }
else
  # 先完整下载再解压, 断网时不会弄坏现有版本
  { curl -fL --retry 2 -o .update.tgz "$URL" && tar xzf .update.tgz --strip-components=1; } ||
    { rm -f .update.tgz; echo "更新失败, 请检查网络后重试"; exit 1; }
  rm -f .update.tgz
fi
exec sh start.sh "$@"
