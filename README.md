<div align="center">

# 🌸 EasyNode

**一台 NAT 小鸡，一条命令，一个自动续命的节点 ✨**

专为无公网 IP、无开放端口、低至 64MB/128MB 内存的 NAT VPS 设计的 VLESS + WS + Cloudflare Quick Tunnel 一键部署工具。

![Version](https://img.shields.io/badge/version-v1.3.3-ff85a2?style=flat-square)
![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu%20%7C%20Alpine-7ec8e3?style=flat-square)
![Arch](https://img.shields.io/badge/Arch-amd64%20%7C%20arm64-b39ddb?style=flat-square)
![Core](https://img.shields.io/badge/Core-Xray%20%2B%20cloudflared-ffd166?style=flat-square)

</div>

---

## 🚀 快速使用

以 `root` 执行（Alpine 需先 `apk add bash`）：

```bash
# 部署 / 更新（保留原有 UUID、端口与路径，仅刷新隧道与组件）
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash

# 切换优选域名 / IP（默认 cf.090227.xyz，已配每 5 分钟自动同步隧道域名）
/usr/local/bin/easynode-opt-node cf.090227.xyz

# 卸载清理（移除服务、二进制、配置与自动创建的 swap）
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash -s -- uninstall
```

部署后生成两份节点链接：
- **直连节点**：`/etc/easynode/node.txt`
- **优选节点**：`/etc/easynode/node-opt.txt`

---

## ✨ 核心特性

- 🫧 **NAT 穿透**：出站建立 Cloudflare 临时隧道，免公网 IP、免开端口、免域名证书
- 🐾 **多系统支持**：Debian / Ubuntu（systemd）与 Alpine（OpenRC），`amd64` / `arm64`
- 💖 **自愈与同步**：`easynode-health` 每分钟端到端体检并自愈；`easynode-watchdog` 每 3 分钟同步隧道新域名
- 🔒 **只恢复不重建**：UUID / 端口 / WS 路径持久化在 `/etc/easynode/info`，自愈不改配置
- 🪶 **小内存友好**：流式解压 + Direct IO 写盘防爆内存，自动建 Swap 并按内存分挡限流

---

## 🍡 内存挡位

按实际可用内存（下浮 15% 再减 12MB 容差）自动落挡，防止小鸡 OOM 或长期触发内存回收导致假死：

| 标称内存 | Xray (`High / Max`) | Cloudflared (`High / Max`) |
|:--|:--|:--|
| 64 MB | `32M / 40M` | `36M / 44M` |
| 128 MB | `48M / 56M` | `52M / 64M` |
| 256 MB | `72M / 88M` | `80M / 96M` |
| 512 MB | `96M / 128M` | `80M / 112M` |
| 1 GB+ | `256M / 384M` | `128M / 256M` |

---

## 💭 常见问题

- **连不上怎么办？** 先看 `cat /etc/easynode/health.json`（`status: ok` 表示链路畅通）；若服务正常但连不上，通常是临时隧道换了域名，从 `node.txt` 或 `node-opt.txt` 重新导入即可。
- **域名能固定吗？** 不能，Quick Tunnel 每次重建会话都会分配新域名；固定域名需改用自有域名的 Cloudflare Named Tunnel。
- **速度如何？** 流量走 Cloudflare 中转，适合轻量备用；配合本地低延迟 CF 优选 IP/域名可明显改善，上限取决于小鸡到 CF 边缘节点的线路。

---

## 📜 免责声明

本项目仅供学习与技术交流使用，请遵守当地法律法规及服务商条款，使用后果由使用者自行承担。
