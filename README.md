<div align="center">

# 🌸 EasyNode 🐾

**一台 NAT 小鸡，一条魔法咒语，一只永远不会走丢的代理节点 ✨**

专为没有公网 IP、没有开放端口、内存只有 64MB/128MB 的迷你小鸡准备的 VLESS + WS + Cloudflare Quick Tunnel 一键部署小助手 🎀

![Version](https://img.shields.io/badge/version-v1.3.3-ff85a2?style=flat-square)
![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu%20%7C%20Alpine-7ec8e3?style=flat-square)
![Arch](https://img.shields.io/badge/Arch-amd64%20%7C%20arm64-b39ddb?style=flat-square)
![Protocol](https://img.shields.io/badge/Core-Xray%20%2B%20cloudflared-ffd166?style=flat-square)

</div>

---

## ✨ 魔法启动

在目标小鸡上以 `root` 身份吟唱下面这句指令就好啦（Alpine 记得先 `apk add bash` 哦 🍡）：

### 🚀 一键部署 / 原地升级

```bash
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash
```

跑完之后会乖乖把两份链接放在这里：
- 🍬 **直连节点**：`/etc/easynode/node.txt`
- 🍓 **优选节点**：`/etc/easynode/node-opt.txt`（默认绑定 `cf.090227.xyz`，后面可以随时换～）

> 💡 **小贴士**：重新跑一遍部署脚本**不会**换掉你的 UUID、端口和 WS 路径，只会刷新组件和隧道域名，客户端不用大改！

### 🧹 一键卸载（不留痕迹）

```bash
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash -s -- uninstall
```

会把服务、守护定时器、二进制文件、配置目录和自动建好的 `/swapfile` 一起打扫得干干净净 ✨

---

## 🍓 优选 IP / 优选域名怎么玩

临时隧道每次重启都会换一个新域名，直接套 Cloudflare 优选 IP 的时候，客户端里的 `SNI` 和 `Host` 也要跟着一起变才行～

EasyNode 已经内置了 `easynode-opt-node`，并且配好了 **每 5 分钟自动刷新** 的小闹钟（隧道换域名时还会立刻联动更新 ✨）：

```bash
# 换成你喜欢的优选域名或优选 IP（IPv4 / IPv6 都可以，会自动记住哒）
/usr/local/bin/easynode-opt-node cf.090227.xyz

# 看看最新的优选节点链接
cat /etc/easynode/node-opt.txt
```

---

## 🎀 可爱又可靠的技能点

| 技能 | 能力介绍 |
|:--|:--|
| 🫧 **NAT 天然穿透** | 小鸡主动出站连上 Cloudflare 临时隧道，免公网 IP、免开端口、免域名证书 |
| 🐾 **多系统适配** | 兼容 Debian / Ubuntu（systemd）和 Alpine（OpenRC），支持 `amd64` / `arm64` |
| 💖 **掉线自愈守护** | `easynode-health` 每分钟端到端体检一次，发现“看着活着其实断了”就自动拉起 |
| 🔔 **域名同步小助手** | `easynode-watchdog` 每 3 分钟巡逻，隧道一换域名就同步更新 `node.txt` 和 `node-opt.txt` |
| 🔒 **配置不动产** | UUID、端口和 WS 路径稳稳保存在 `/etc/easynode/info`，自愈重启绝不重建 |
| 🪶 **迷你内存专精** | 流式解压 + Direct IO 写盘防爆内存，自动开 Swap 并按内存分挡限流 |

---

## 🍡 内存挡位自适应

系统实际可见的 `MemTotal` 通常会比商家标称少 2%–10%（被内核和固件悄悄吃掉啦）。脚本会按**下浮 15% 再减 12MB** 的温柔阈值自动落挡，避免小鸡被 OOM 杀掉或卡死在内存回收里：

| 商家标称内存 | Xray (`High / Max`) | Cloudflared (`High / Max`) |
|:--|:--|:--|
| 🌱 **64 MB** | `32M / 40M` | `36M / 44M` |
| 🌿 **128 MB** | `48M / 56M` | `52M / 64M` |
| 🍀 **256 MB** | `72M / 88M` | `80M / 96M` |
| 🌸 **512 MB** | `96M / 128M` | `80M / 112M` |
| 🌟 **1 GB+** | `256M / 384M` | `128M / 256M` |

---

## 🛠️ 巡检与小抄

<details>
<summary>🔍 常用状态查看指令（点我展开）</summary>

```bash
# 看看自愈体检报告（status: ok 就是元气满满）
cat /etc/easynode/health.json

# 手动做一次全套体检
/usr/local/bin/easynode-health

# 查看服务状态（systemd）
systemctl status easynode-xray easynode-cloudflared
systemctl list-timers 'easynode-*'

# 查看服务状态（Alpine OpenRC）
rc-service easynode-xray status
rc-service easynode-cloudflared status
```

</details>

<details>
<summary>💭 常见小疑问（点我展开）</summary>

1. **节点突然连不上了怎么办？**  
   先看看 `cat /etc/easynode/health.json`。如果服务都在跑却连不上，多半是临时隧道换过域名啦，去 `/etc/easynode/node.txt` 或 `/etc/easynode/node-opt.txt` 复制最新链接重新导入一次就好～
2. **临时隧道域名能永远不变吗？**  
   没办法呢，Quick Tunnel 每次重建会话都会随机发一个新域名；如果想要永久固定的域名，只能换成绑定自己域名的 Cloudflare Named Tunnel 哦。
3. **速度怎么样呀？**  
   流量会经过 Cloudflare 中转，更适合作为备用或轻量小节点使用～配合本地延迟低的 CF 优选 IP/域名能明显顺滑很多，上限主要看小鸡到 Cloudflare 边缘节点的线路素质。

</details>

---

## 📜 免责声明

本项目仅供学习与网络技术交流使用，请遵守当地法律法规及服务商条款，使用后果由使用者自行承担哦 🌷
