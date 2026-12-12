# sidecar-awake

**iPad 亮屏就自动连上 Mac 的随航，灭屏就不连：不会把一台黑着的 iPad 重新点亮。**

用旧 iPad 当 Mac（尤其是不接显示器的 Mac mini）的屏幕时，常见两个烦恼：

- 每次都要去控制中心手动点「随航」。
- 用了自动重连的工具后，iPad 关了屏，过一会儿又被 Mac 连上、自己亮了。

sidecar-awake 是一个很小的后台程序，只有一个源文件，按 iPad 屏幕的亮灭来决定连不连：

| iPad 的状态 | sidecar-awake 做什么 |
|---|---|
| 亮屏（含锁屏界面亮着），随航没连 | 自动连上：插着线就走有线，否则走无线，全屏、不带侧边栏 |
| 灭屏 | 不连。已经连着的随航保持不动 |
| 随航断了，iPad 还亮着（拔线、掉线、你手动断开） | 这台 Mac 没有别的屏幕时：3 秒后重连，不然 Mac 一块屏幕都没有了。连续掉线会逐步放慢，6 次后停手 |
| 同上，但 Mac 还接着别的屏幕 | 当作你手动断开，不打扰。想重连就把 iPad 锁屏再按亮，或者插拔一下线 |
| 插上或拔掉数据线（iPad 亮着） | 换一条路重连：拔线走无线，插线走有线 |
| 另一台 iPad 已经连着 | 不动 |
| 这台 Mac 没有别的屏幕 | 先建一块看不见的虚拟屏垫底，再把它镜像到 iPad（原因见下） |

## 安装

打开「终端」，粘贴这一行后回车：

```bash
curl -fsSL https://raw.githubusercontent.com/leosun111/sidecar-awake/main/install.sh | bash
```

安装脚本会下载源码，用你 Mac 自带的编译器现场编译，再注册成登录后自动运行。整个过程不需要管理员密码。第一次用时如果提示要装「命令行开发者工具」，点安装，装好后再运行一次即可。

装好后可以试一下：按 iPad 电源键灭屏，再按亮，几秒内应该会自动连上。

## 先确认你的设备能用

```bash
~/.sidecar-awake/sidecar-awake --watch
```

这个命令只观察、不连接。运行后按几下 iPad 电源键，看输出里的「亮屏 / 灭屏」是否跟着变。如果跟着变，说明这个工具能读到你 iPad 的屏幕状态。按 Ctrl+C 退出。

## 其它命令

```bash
~/.sidecar-awake/sidecar-awake --status     # 现在的状态
~/.sidecar-awake/sidecar-awake --list       # 附近的 iPad
~/.sidecar-awake/sidecar-awake --use 2      # 有多台 iPad 时，只跟随第 2 台（--use auto 恢复默认）
tail -f ~/Library/Logs/sidecar-awake.log    # 看日志
```

## 卸载

```bash
curl -fsSL https://raw.githubusercontent.com/leosun111/sidecar-awake/main/install.sh | bash -s -- uninstall
```

## 前提

- 随航本身能用：Mac 和 iPad 登录同一个 Apple 账户，打开 Wi-Fi、蓝牙和「接力」，并且在控制中心手动连接成功过一次。第一次建议用数据线连接，并在 iPad 上点「信任此电脑」。
- 不要同时开着别的「自动连接随航」工具，否则会互相抢。
- Mac 要先登录进桌面。开了 FileVault 的 Mac 冷启动时需要先解锁磁盘，这一步需要另一块屏幕或者自动登录。

## 原理

- **怎么知道 iPad 亮没亮屏**：macOS 自带的 SidecarCore 框架会列出附近的 iPad，每台都带一个 `status` 状态字。实测其中第 39 位在 iPad 亮屏时为 1，灭屏后约 1 秒内变为 0，解锁与否不影响。例如灭屏时是 `0x880302`，亮屏时是 `0x8000880302`。
- **为什么关了屏还会亮**：随航连着时 iPad 灭屏，并不会被点亮。真正点亮 iPad 的是「重新连接」这个动作：随航因为某种原因断了以后，自动重连工具不管 iPad 黑没黑，一连上，iPad 就亮了。所以 sidecar-awake 只在亮屏时连接。
- **为什么要虚拟屏**：Mac mini 不接显示器时，macOS 会拒绝让随航成为唯一的屏幕。系统日志会写 `The Sidecar virtual display is the last online display`，随后立刻断开。sidecar-awake 会先建一块 1366×1024 的虚拟屏垫底，连上后把它镜像到 iPad，于是 iPad 成为主屏、菜单栏在 iPad 上。随航断开后，虚拟屏随之移除。接了别的显示器，或者用的是 MacBook，就不会建虚拟屏。

## 测试情况

在 Mac mini（M4，macOS 27.2.1）+ iPad Pro 12.9 英寸（第二代，iPadOS 17.5.1）上实测：

- 亮屏时自动连接并保持：有线。
- 没有别的屏幕时自动建虚拟屏并镜像到 iPad：通过。
- 意外断开后自动重连：没有别的屏幕时，用有线连接测了 3 轮，断开后 4–5 秒连回。
- 灭屏时不连：在灭屏状态下启动，不会去连接。同一套亮灭屏判断也在作者自用的机器上测过：强制断开随航后，黑屏的 iPad 11 分钟没有被重连，也没有被点亮。
- 只走无线的连接：代码已支持，但没有在纯无线环境下单独测过。
- 其它 iPad 型号和系统版本：没有测过。请先用 `--watch` 确认能读到亮灭屏状态。

## 注意

- 用的是 macOS 的**私有接口**（SidecarCore、CGVirtualDisplay），苹果没有公开承诺这些接口，系统大版本更新后可能失效。读不到亮灭屏状态时，sidecar-awake 会停止自动连接，不会乱点亮 iPad。
- 给 iPad 插电时，iPad 会自己亮一下屏。这也算亮屏，所以会连上。
- 和 Apple 没有任何关系。MIT 协议，自行承担使用风险。

## 更新记录

- **1.1.0**：修复了一个问题：在没有别的屏幕的 Mac 上，如果拔线或随航意外断开时 iPad 一直亮着，1.0.0 不会重连，Mac 会一直没有画面。现在会在 3 秒后重连；插拔数据线也会触发按新线路重连。1.0.0 用户重新运行安装命令即可升级。
- **1.0.0**：首个版本。
