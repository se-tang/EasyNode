<div align="center">

# 🌸 EasyNode

**一台 NAT 小鸡，一条命令，一个自动续命的节点 ✨**

专为无公网 IP、无开放端口、低至 64MB 内存的 NAT VPS 设计的 VLESS + WS + Cloudflare Quick Tunnel 一键管理面板。

![Version](https://img.shields.io/badge/version-v1.4.0-ff85a2?style=flat-square)
![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu%20%7C%20Alpine-7ec8e3?style=flat-square)
![Arch](https://img.shields.io/badge/Arch-amd64%20%7C%20arm64-b39ddb?style=flat-square)
![Core](https://img.shields.io/badge/Core-Xray%20%2B%20cloudflared-ffd166?style=flat-square)

</div>

---

## 🚀 快速开始

以 `root` 执行（Alpine 需先 `apk add bash`）：

```bash
# 首次运行：安装并直接打开交互式终端面板（自动注册快捷指令 ea）
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash

# 日常管理：随时输入 ea 唤出面板
ea
```

进入面板后按数字即可完成全部操作：
- **1. 部署 / 更新节点**：安装 Xray + Cloudflare 临时隧道 + 自愈守护，完成后高亮输出直连与优选链接（重跑保留原有 UUID、端口与路径）
- **2. 查看 / 复制链接**：分别查看直连节点、优选节点（支持剪贴板复制与二维码导入）
- **3. 切换优选地址**：自定义 Cloudflare 优选域名或 IPv4 / IPv6，自动同步到 `/etc/easynode/node-opt.txt`
- **4. 重启 Xray / 隧道**：重启服务并自动刷新最新隧道域名到两个节点文件
- **5. 自愈记录与日志**：查看健康体检摘要、3 个守护定时器状态及最近 5 条服务日志
- **6. 卸载清理**：完整移除服务、守护、二进制、配置与自动创建的 Swap

---

## ✨ 核心特性

- 🫧 **NAT 天然穿透**：出站建立 Cloudflare 临时隧道，免公网 IP、免开端口、免域名与证书
- 🖥️ **纯 Bash 轻量面板**：不常驻后台、零额外内存占用，兼容 Debian / Ubuntu（systemd）与 Alpine（OpenRC），`amd64` / `arm64`
- 💖 **三重守护自愈**：`health` 每分钟端到端体检并自动恢复假死；`watchdog` 每 3 分钟同步隧道新域名；`opt-node` 每 5 分钟刷新优选节点链接
- 🪶 **64MB 小内存专精**：优先复用系统自带 `unzip` / `busybox` / `python3` / `bsdtar` 流式解压，避免小内存触发包管理器 OOM，自动建 Swap 并分挡限流
- 🔒 **只恢复不重建**：UUID / 本地端口 / WS 路径持久化在 `/etc/easynode/info`，更新或自愈不改动客户端基础配置

---

## 🍡 内存挡位自适应

按实测可用内存（下浮 15% 再减 12MB 容差）自动落挡，为 `xray` 与 `cloudflared` 设置 `GOMEMLIMIT`、`MemoryHigh` 与 `MemoryMax`：

| 标称内存 | Xray (`High / Max`) | Cloudflared (`High / Max`) |
|:--|:--|:--|
| 64 MB | `32M / 40M` | `36M / 44M` |
| 128 MB | `48M / 56M` | `52M / 64M` |
| 256 MB | `72M / 88M` | `80M / 96M` |
| 512 MB | `96M / 128M` | `80M / 112M` |
| 1 GB+ | `256M / 384M` | `128M / 256M` |

---

## 💭 常见问题

- **连不上怎么办？** 输入 `ea` 查看顶部状态或选 `5` 看日志；若服务正常但连不上，通常是临时隧道切换了域名，选 `2` 重新复制最新直连或优选链接导入即可。
- **临时隧道域名能固定吗？** 不能，Quick Tunnel 每次重建会话都会分配新域名；需要固定域名请使用自有域名的 Cloudflare Named Tunnel。
- **速度表现如何？** 流量走 Cloudflare 中转，定位为轻量备用节点；在面板选 `3` 换成当地低延迟 CF 优选 IP/域名可明显改善体验，上限取决于小鸡到 CF 边缘节点的线路质量。

---

## 📜 免责声明

本项目仅供学习与技术交流使用，请遵守当地法律法规及服务商条款，使用后果由使用者自行承担。
