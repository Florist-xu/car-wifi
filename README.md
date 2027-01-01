# car-wifi：小车局域网遥控

在局域网里控制 Cloud Rover IV / Cloud Companion 摄像头小车。不刷固件，不依赖原厂 App 和云服务。
支持实时画面、八向摇杆、镜头俯仰、灯光、电量、现场声音和按住说话。

## iPhone / iPad（iOS 16+）

原生版在 `ios/`。连接小车热点或同一 Wi-Fi，在右上角设置里填小车 IPv4 和视频 admin 密码，允许本地网络访问。控制连接成功后再解锁驾驶。控制和视频独立，显示已连接不代表视频认证成功。视频密码默认填出厂值 `admin`，改过的密码仅在本次运行中保留。没有画面时，画面区域会写明原因（缺密码、密码错误、端口无响应等），可直接输入密码或重试。

电量是小车自己上报的百分比，不是电压。主界面只采用停车 2 秒后的读数，设置里的“诊断”可以看到未处理的原始值和数据帧。

原生支持八向、镜头、灯光、电量、RTSP 视频和监听，无需电脑或 Python。按住说话、截图和自动发现仍使用原 Python 版。切后台会尝试停车并断开，网络中断可能导致停车指令无法送达。

可选网页遥控默认关闭。在设置中开启后，另一台设备在可信 Wi-Fi 内打开 `http://iPhone的无线局域网地址:8090`，输入本次访问码。这个精简页面只提供行驶、镜头和电量。手机可急停并收回控制。HTTP 明文传输，请勿暴露到公网。

[Actions 构建记录](https://github.com/Florist-xu/car-wifi/actions) 中成功的 iOS IPA 任务会提供 Rover-unsigned 压缩包。解压出的 IPA 需要使用自己的 Apple 开发签名和匹配的描述文件重新签名才能安装。工作流不保存证书。修改 ios 目录会触发构建。工作流进入默认分支后也可手动运行。

## 在手机上启动（Termux / ZeroTermux）
```bash
mkdir -p ~/car-wifi && cd ~/car-wifi && curl -fsSL https://github.com/Florist-xu/car-wifi/archive/refs/heads/main.tar.gz | tar xz --strip-components=1 && sh start.sh
```
同一条命令也能用来更新，`data/` 里的密码会保留。不需要安装 git。

第一次会自动安装 Python、ffmpeg 和 openssl，然后在局域网里找小车，并要求输入小车后台 admin 的密码。

启动后窗口里会显示地址和访问密码：

| 在哪里打开 | 地址 |
|---|---|
| 运行服务器的手机 | `http://127.0.0.1:8090` |
| 同一网络的其他设备 | `http://手机IP:8090` |
| 其他设备要用对讲 | `https://手机IP:8091`，首次提示不安全时选继续访问 |

## 更新
```bash
cd ~/car-wifi && sh update.sh
```

## 常用命令
```bash
sh start.sh --ip 192.168.100.1   # 直连小车热点时
sh start.sh test                 # 只检测端口、电量、画面和声音，车不会动
python car.py find               # 只找小车
```

## Windows
需要 Python 3.8+。双击 `start.bat` 启动，直连小车热点时用 `hotspot.bat`，检测用 `test.bat`。
Windows 默认只有本机能打开。

## 让服务器一直运行
- 在系统设置里把 Termux 的电池优化改成"不限制"，并允许后台运行。
- 脚本会自动申请唤醒锁，结束时释放。

## 数据和安全
- 访问密码在 `data/web_password.txt`，可以自己改（至少 8 位），改完重启，所有设备要重新登录。
- 选择保存的小车密码以明文存在 `data/car_password.txt`，删掉文件就会重新询问。
- `data/` 不会上传到 GitHub。
- 只适合家庭局域网，不要做端口映射。外出访问请用 VPN。
- 同一时间只有一台设备能开车。页面断开约 0.6 秒后，服务器会让车停下；如果小车自己断网，停车指令可能送不到。

## 控制协议
TCP 80 端口，每 200 毫秒一帧，共 11 字节：
```
01 55 92 09 01 左轮 云台 右轮 00 灯 校验
```
轮：0 停、1 前、2 后。云台：0 停、1 上、2 下。灯：0 关、1 开。校验：第 4～10 字节异或。
视频：`rtsp://小车IP/cam1/h264`（720P），`/cam1/h264-1`（VGA）。原厂 App 在局域网内用 UDP。对讲：`POST /audio.input`，8000 Hz 单声道 u-law。

小车回传 9 字节：`01 55 92 07 01 电量 充电 ..`。电量是 0～100 的百分比，没有电压。原厂 App 直接显示这个值，不做换算，电机转动时停止更新。
以上由原厂 Cloud Companion 1.9.1（Android）的 `CarActivity`、`Player` 反编译核对。

## 文件
- `car.py`：服务器，只依赖 Python 标准库和 ffmpeg
- `index.html`、`login.html`：界面
- `start.sh`、`update.sh`：手机启动和更新
- `start.bat`、`hotspot.bat`、`test.bat`：Windows
