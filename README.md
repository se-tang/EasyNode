<div align="center">

# EasyNode

**一台 NAT VPS，输入 `ea`，节点状态一目了然。**

![Version](https://img.shields.io/badge/version-v1.5.0-ff85a2?style=flat-square)
![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu%20%7C%20Alpine-87d7ff?style=flat-square)
![Arch](https://img.shields.io/badge/Arch-amd64%20%7C%20arm64-b39ddb?style=flat-square)
![Core](https://img.shields.io/badge/Core-Xray%20%2B%20cloudflared-ffd166?style=flat-square)

☁️ 无需公网 IP　·　🪶 64 MB 起　·　💗 故障自愈

[快速开始](#start) · [面板操作](#panel) · [自动维护](#care) · [常见问题](#faq)

<br>

<img src="docs/images/ea-normal.png" width="720" alt="EasyNode 主面板示例：查看链路状态、守护任务和内存占用，按数字键管理节点与服务">

<p>
  <a href="docs/images/ea-normal.png">🖥️ 双栏面板</a>　·　
  <a href="docs/images/ea-mobile.png">📱 窄屏面板</a>　·　
  <a href="docs/images/ea-links.png">🔗 节点链接</a>
</p>

</div>

<a id="start"></a>

## 🚀 快速开始

EasyNode 是一个纯 Bash 终端面板，通过 Cloudflare Quick Tunnel 连接 Xray（VLESS + WebSocket）。你不需要开放入站端口，也不用准备域名或证书。

### 1. 打开面板

以 `root` 登录服务器，确认已安装 `curl` 和 Bash（Alpine 可先执行 `apk add bash curl`）：

```bash
curl -fsSL https://raw.githubusercontent.com/se-tang/EasyNode/main/easynode.sh | bash
```

### 2. 部署并导入节点

上面的命令只安装并打开面板。接下来，在面板中完成两步：

- <kbd>1</kbd> **部署节点**　按回车确认，等待部署完成。
- <kbd>2</kbd> **导入客户端**　复制直连 / 优选链接，或用手机扫描二维码。

> [!TIP]
> 以后输入 `ea` 或 `easynode` 即可打开面板。如果旧面板已有安装标识，但发现新版后只提示重跑命令，请先执行一次上方命令。之后就能在面板内更新。

<a id="panel"></a>

## 🎛️ 面板操作

按 <kbd>Enter</kbd> 选择默认项（首次部署为 <kbd>1</kbd>，部署后为 <kbd>2</kbd>）；按 <kbd>0</kbd> 返回或退出。

| 按键 | 操作 | 说明 |
|:---:|:---|:---|
| <kbd>1</kbd> | 部署 / 更新节点 | 更新时沿用已有的 UUID、本地端口和 WebSocket 路径。 |
| <kbd>2</kbd> | 查看 / 复制链接 | 选择直连、优选或二维码；终端不支持剪贴板写入时可直接框选复制。 |
| <kbd>3</kbd> | 切换优选地址 | 输入优选域名、IPv4 或 IPv6 地址，自动更新优选链接。 |
| <kbd>4</kbd> | 重启 Xray / 隧道 | 重启双服务，获取新隧道域名后同步更新两种链接。 |
| <kbd>5</kbd> | 自愈记录与日志 | 查看最近一次体检结果、守护任务状态和最近 5 条服务日志。 |
| <kbd>6</kbd> | 卸载清理 | 先校验安装标识，再清理 EasyNode 专属资源。 |
| <kbd>U</kbd> | [面板更新](docs/images/ea-update.png) | 检查版本、立即更新或切换自动更新。 |

**面板更新** · 每次按 `U` 或 `u` 进入更新页都会立即检查稳定版，页内按 `1` 可再次检查。发现新版后按 **`2` 立即更新**，完成后自动打开新版面板。按 `3` 可开启或关闭自动更新，默认仅提醒。

主面板会在上次成功检查满 6 小时后，于下次打开时后台检查。进入更新页或手动复查成功后，6 小时从这次检查重新计算。更新只替换管理脚本，保留节点配置，不重启运行中的服务。

截图中的版本号仅作演示。默认版核对官方源码的 SHA-256，签名版还会验证发布签名。详见[发布配置](docs/panel-release.md)。

> [!WARNING]
> **旧版用户请勿直接使用旧面板卸载。** 旧版可能停止其他实例、删除共享的 Xray、cloudflared 和系统 Swap。新版不自动接管没有安装标识的旧目录。请先备份并核对各服务的程序路径和配置，不要手工补写安装标识。

<details>
<summary><strong>安装标识与卸载范围</strong></summary>

新安装在 `/etc/easynode/.install-id` 保存独立 ID，更新时沿用。Xray、cloudflared、守护程序和本地卸载器放在 `/usr/local/lib/easynode/`，不复用系统同名程序。不要让其他服务引用这个私有目录。

卸载前校验安装 ID、服务定义、程序和静态配置的摘要。只停止对应的 EasyNode 服务，先停守护再停节点。文件归属不明或停止失败时，先检查提示，不要强制删除。配置目录中的自定义文件会保留；系统软件包、系统日志和旧版遗留的共享文件不自动删除。

</details>

<a id="care"></a>

## 💗 自动维护

面板里的 **「自愈守护 3/3 正常」** 对应以下三个后台任务。退出面板后由 systemd 或 OpenRC 托管，面板本身不常驻、不占内存。

| 间隔 | 任务 | 作用 |
|:---|:---|:---|
| 1 分钟 | `health` | 检查端到端链路，发现异常或假死时自动恢复服务。 |
| 3 分钟 | `watchdog` | 检测临时隧道域名是否变化，及时更新本地记录。 |
| 5 分钟 | `opt-node` | 根据当前隧道域名与优选地址刷新优选节点链接。 |

<details>
<summary>🪶 <strong>小内存主机如何分配内存？查看档位与 Swap 策略</strong></summary>

<br>

脚本根据系统实测内存自动落档（下浮 15% 再减 12 MB 容差）。下表为 systemd 下两个服务的 `MemoryHigh / MemoryMax` 限制，不代表实际占用：

| 内存档位 | Xray | cloudflared |
|:---|:---|:---|
| 64 MB | `32M / 40M` | `36M / 44M` |
| 128 MB | `48M / 56M` | `52M / 64M` |
| 256 MB | `72M / 88M` | `80M / 96M` |
| 512 MB | `96M / 128M` | `80M / 112M` |
| 1 GB 及以上 | `256M / 384M` | `128M / 256M` |

总内存不超过 512 MB 且 Swap 不足 256 MB 时，脚本会尝试创建带安装 ID 的专用交换文件。卸载只处理本次安装记录的文件及对应的 `fstab` 条目，不改动系统的 `/swapfile`。停用失败时保留文件并中止清理。

</details>

<a id="faq"></a>

## 💬 常见问题

<details>
<summary>🔌 <strong>面板显示正常，为什么客户端连不上？</strong></summary>

<br>

临时隧道重建后，客户端可能仍在使用旧域名。按 <kbd>2</kbd> 重新导入最新链接即可；若仍无法连接，按 <kbd>5</kbd> 查看体检结果与日志。

</details>

<details>
<summary>🌐 <strong>隧道域名可以固定吗？</strong></summary>

<br>

Quick Tunnel 使用临时域名。EasyNode 会自动同步服务器上的链接，但不会改动已导入客户端的配置。需要固定域名请使用自有域名 + Cloudflare Named Tunnel。

</details>

<details>
<summary>⚡ <strong>直连和优选怎么选？</strong></summary>

<br>

先试直连；若延迟偏高或速度慢，按 <kbd>3</kbd> 更换当地低延迟优选地址，再按 <kbd>2</kbd> 导入优选链接。实际速度取决于客户端、Cloudflare 边缘节点与 VPS 之间的线路质量。

</details>

---

本项目仅供学习与技术交流。请遵守当地法律法规及服务商条款，使用后果由使用者自行承担。
