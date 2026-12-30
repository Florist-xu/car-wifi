#!/usr/bin/env sh
# Termux / ZeroTermux / Linux 启动
#   sh start.sh                      自动找小车
#   sh start.sh --ip 192.168.1.6     指定小车地址
#   sh start.sh test                 只检测, 车不会动
cd "$(dirname "$0")" || exit 1
if command -v pkg >/dev/null 2>&1; then
  need=""
  command -v python >/dev/null 2>&1 || need="$need python"
  command -v ffmpeg >/dev/null 2>&1 || need="$need ffmpeg"
  command -v openssl >/dev/null 2>&1 || need="$need openssl-tool"
  if [ -n "$need" ]; then pkg install -y $need || exit 1; fi
fi
PY=python; command -v python >/dev/null 2>&1 || PY=python3
pkill -f "car.py run" 2>/dev/null && sleep 1
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock
if [ "$1" = "test" ]; then shift; $PY car.py test --ip auto "$@"
else $PY car.py run --lan --ip auto "$@"; fi
command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock
exit 0
