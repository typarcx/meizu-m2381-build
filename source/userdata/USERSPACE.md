# m2381 userspace services, scripts and configs

归属原则：内核、设备树与内核驱动源码归 `m2381-linux`；设备运行所需的服务、
脚本、用户态程序源码与配置归本仓 `source/userdata/`，按组件分目录，与既有
`audio/`、`rmtfs/`、`qbt/` 保持一致。

## 目录与目标路径映射

| 源文件（本目录） | 设备目标路径 | 说明 |
|---|---|---|
| `camera/m2381-cam` | `/usr/local/bin/m2381-cam` | 纯开源软件 ISP：自动发现 media 拓扑、采 10-bit packed Bayer、去马赛克/AWB/JPEG |
| `camera/m2381-cam-v2` | `/usr/local/bin/m2381-cam-v2` | V4L2 软件 ISP 增强版：迭代 AE 闭环（曝光/增益）、CCM、AWB、JSON 统计 |
| `camera/m2381-libcamera` | `/usr/local/bin/m2381-libcamera` | libcamera 0.7.2 `simple` pipeline (qcom-camss)：<=1920x1440 走 soft IPA 直出 ABGR8888；更大尺寸自动走 Raw 流 + CPU 去马赛克（主摄 4080x3060 全分辨率），支持 `--mode/--all/--json/--raw` |
| `camera/ipa/{s5kgn5sp,s5kgd2sp03,s5k3p9sx,s5k5e9yx04}.yaml` | `/usr/share/libcamera/ipa/simple/` | 四摄 soft-IPA 独立调校文件，消除 `uncalibrated.yaml` 回退；AWB 20 帧收敛 |
| `modem/m2381-gnss` | `/usr/local/bin/m2381-gnss` | QMI LOC over QRTR 定位守护进程，解析 SV_INFO 输出追踪星数 |
| `modem/modem-bringup` | `/usr/local/bin/modem-bringup` | remoteproc + QMI online + USIM provisioning（无卡正常退出、真故障失败） |
| `modem/modem-data` | `/usr/local/bin/modem-data` | ModemManager/Bearer 拨号与默认路由、DNS |
| `modem/sim-watch` | `/usr/local/bin/sim-watch` | D-Bus 事件驱动 SIM 热插自愈；`--check` 供 timer 兜底调用 |
| `modem/modem.target` | `/etc/systemd/system/modem.target` | 蜂窝栈一键入口，配合四单元 `PartOf=modem.target` |
| `modem/{modem-bringup,modem-data,gnss,sim-watch}.service` | `/etc/systemd/system/` | 蜂窝与定位单元 |
| `modem/{sim-recover.service,sim-recover.timer}` | `/etc/systemd/system/` | 60 s 兜底检查，`WakeSystem=false`，不唤醒 suspend |
| `modem/10-modem-bringup.conf` | `/etc/systemd/system/ModemManager.service.d/` | `After=modem-bringup.service` |
| `powerkey/powerkey-policy.c` | 编译为 `/usr/local/bin/powerkey-policy` | 电源键策略 + s2idle 前后临时禁用/恢复 `cpuidle/state1+`（用户态程序源码，非内核驱动） |
| `powerkey/powerkey-policy.service` | `/etc/systemd/system/powerkey-policy.service` | 开机拉起电源键策略守护进程 |
| `systemd/{audiod,inputd,cpufreq-governor,hexagonrpcd,slot-mark,tqftpserv}.service` | `/etc/systemd/system/` | 音频/输入/调频/SPSC/槽位标记/TFTP 服务（`audiod`/`inputd` 对应 `/usr/local/bin/audiod`、`/usr/local/bin/inputd`） |
| `systemd/wired.network` | `/etc/systemd/network/wired.network` | `en*`/`eth*` DHCP，取代旧 `en.network` + `eth.network` |
| `systemd/10-watchdog.conf` | `/etc/systemd/system.conf.d/10-watchdog.conf` | `RuntimeWatchdogSec=30s` + `RebootWatchdogSec=2min`，配合 `CONFIG_SOFT_WATCHDOG=y` |
| `ssh/10-password-auth.conf` | `/etc/ssh/sshd_config.d/10-password-auth.conf` | `PasswordAuthentication no`，仅允许公钥认证；保留默认 `0.0.0.0:22` / `[::]:22` 监听，USB 与 Wi-Fi 均可 SSH |

既有 `audio/setup_audio.sh`、`rmtfs/rmtfs.service` 已由 `build.sh` 安装，本目录不重复收录。

## 编译与部署（在设备 root 下执行）

```sh
# 编译电源键策略（需要 cc/gcc）
cc -O2 -Wall -Wextra -o /usr/local/bin/powerkey-policy \
   source/userdata/powerkey/powerkey-policy.c

# 拷贝脚本与单元（示例：从构建仓同步到设备）
install -m 0755 source/userdata/camera/m2381-cam /usr/local/bin/
install -m 0755 source/userdata/camera/m2381-cam-v2 source/userdata/camera/m2381-libcamera /usr/local/bin/
install -m 0644 source/userdata/camera/ipa/*.yaml /usr/share/libcamera/ipa/simple/
for f in m2381-gnss modem-bringup modem-data sim-watch; do
    install -m 0755 "source/userdata/modem/$f" "/usr/local/bin/$f"
done
install -m 0644 source/userdata/modem/*.service \
                 source/userdata/modem/*.target \
                 source/userdata/modem/*.timer \
                 /etc/systemd/system/
install -D -m 0644 source/userdata/modem/10-modem-bringup.conf \
                   /etc/systemd/system/ModemManager.service.d/10-modem-bringup.conf
install -m 0644 source/userdata/powerkey/powerkey-policy.service \
                 source/userdata/systemd/*.service /etc/systemd/system/
install -D -m 0644 source/userdata/systemd/10-watchdog.conf \
                   /etc/systemd/system.conf.d/10-watchdog.conf
install -D -m 0644 source/userdata/systemd/wired.network \
                   /etc/systemd/network/wired.network
install -D -m 0644 source/userdata/ssh/10-password-auth.conf \
                   /etc/ssh/sshd_config.d/10-password-auth.conf
systemctl daemon-reload
sshd -t && systemctl reload sshd
```

部署只覆盖文件并 `daemon-reload`，不会自动 enable/start/restart 服务或重启系统；
需要生效时按实际情况对单个单元执行 `systemctl enable --now <unit>` 或
`systemctl restart modem.target`。切勿触碰 slot b，保持 `slot-mark.service` 正常标记
A 槽成功（`qbootctl -m a`），避免掉入 fastboot。

> `build.sh` 目前只把 `audio/`、`rmtfs/`、`qbt/` 等既有素材装入 `dist/userdata.img`；
> 本目录是上述设备侧组件的版本化权威副本，刷机后需按本文部署到设备。

## 相机取图（m2381-libcamera）

`m2381-libcamera OUTPUT [--sensor s5kgn5sp|s5kgd2sp03|s5k3p9sx|s5k5e9yx04] [--width W --height H]`

- `--mode auto`（默认）：`<= 1920x1440` 走 **isp** 路径（SoftwareIsp + `ipa_soft_simple`，
  20 帧收敛 AWB/AGC，ABGR8888 JPEG）；超过该尺寸自动切到 **raw** 路径。
- **isp** 路径受 Adreno EGL 软去马赛克上限限制（1920x1440，>1280x960 时 buffer 降到 2）。
- **raw** 路径（`--mode raw`，或宽高超过 1920x1440）：`StreamRole.Raw` 取全分辨率
  Bayer（主摄 4080x3060，`SGBRG10_CSI2P`），CPU 端 AE 迭代 + numpy 双线性去马赛克。
  - 本平台 VFE 的 packed RAW10 缓冲中，每个 5 字节组只有前 4 字节写入（像素低 8 位），
    第 5 字节（MSB）为未写入的垃圾数据；raw 路径按 8-bit Bayer 平面提取（黑电平 16、
    白电平 255），因此该路径为 8-bit 动态范围，不是 10-bit。
  - AE 通过传感器 V4L2 子设备 `exposure` 控制（`analogue_gain` 默认 1024=1x）。控制值只在
    **停流状态**写入（驱动在 `enable_streams` 里 `__v4l2_ctrl_handler_setup()` 应用缓存值）；
    在取流过程中写曝光/增益会在帧中途改寄存器，导致该帧出现整段零像素/横线撕裂。
  - 示例：`m2381-libcamera /tmp/full.jpg --sensor s5kgn5sp --width 4080 --height 3060 --json /tmp/full.json`
    约 3 秒完成（2 轮 AE 收敛），输出 4080x3060 JPEG。
- `--all DIR`：四摄各出一张 JPEG；`--raw FILE`：转储原始平面（isp 为 ABGR8888，raw 为 Bayer8）。
