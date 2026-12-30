#!/usr/bin/env sh
# Termux / ZeroTermux / Linux 启动
#   sh start.sh                      自动找小车
#   sh start.sh --ip 192.168.1.6     指定小车地址
#   sh start.sh test                 只检测, 车不会动
cd "$(dirname "$0")" || exit 1
if command -v pkg >/dev/null 2>&1; then
  # 不只看有没有装, 还要真的能运行 (Termux 新旧组件混装会报 CANNOT LINK EXECUTABLE)
  works() {
    python -c "import ssl, hashlib" >/dev/null 2>&1 &&
    ffmpeg -version >/dev/null 2>&1 && openssl version >/dev/null 2>&1
  }
  if ! works; then
    echo "正在安装或修复组件, 可能要几分钟..."
    apt update && apt full-upgrade -y -o Dpkg::Options::=--force-confold &&
      apt install -y python ffmpeg openssl-tool ||
      { echo "安装失败。运行 termux-change-repo 换一个国内镜像源, 再重试"; exit 1; }
    works || { echo "组件仍然不能运行, 请把下面的信息截图发给我:"
      python -c "import ssl"; ffmpeg -version | head -1; openssl version; exit 1; }
  fi
fi
PY=python; command -v python >/dev/null 2>&1 || PY=python3
pkill -f "car.py run" 2>/dev/null && sleep 1
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock
if [ "$1" = "test" ]; then shift; $PY car.py test --ip auto "$@"
else $PY car.py run --lan --ip auto "$@"; fi
command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock
exit 0
