<div align="center">

# EasyNode

**NAT VPS 上部署节点，手机扫码导入。**

![Version](https://img.shields.io/badge/version-v1.5.0-ff85a2?style=flat-square)
![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu%20%7C%20Alpine-87d7ff?style=flat-square)
![Arch](https://img.shields.io/badge/Arch-amd64%20%7C%20arm64-b39ddb?style=flat-square)
![Core](https://img.shields.io/badge/Core-Xray%20%2B%20cloudflared-ffd166?style=flat-square)

☁️ 无需公网 IP　·　🪶 64 MB 起　·　💗 链路自愈

<img src="docs/images/ea-normal.png" width="680" alt="EasyNode 主面板，显示链路状态、自愈守护和内存占用">

[📱 手机面板](docs/images/ea-mobile.png)　·　[🔗 节点链接](docs/images/ea-links.png)　·　[🔄 面板更新](docs/images/ea-update.png)

</div>

<a id="start"></a>

## 部署第一个节点

用 `root` 登录 VPS，准备好 Bash 和 `curl`。Alpine 用户可先运行 `apk add bash curl`。

```bash
curl -fsSL https://raw.githubusercontent.com/se-tang/EasyNode/main/easynode.sh | bash
```

无需自备域名和证书。按 <kbd>1</kbd> 部署，完成后回到首页，按 <kbd>2</kbd> 打开「节点链接」。

📱 **手机扫码**　按 <kbd>3</kbd> 显示二维码，回车选直连，用客户端扫码。

💻 **电脑复制**　按 <kbd>1</kbd> 复制直连链接，导入客户端。

⚡ **试试优选**　按 <kbd>2</kbd> 复制优选链接，和直连比一比。

<a id="panel"></a>

## 下次输入 `ea`

部署后，首页按回车就能查看链接。按 <kbd>0</kbd> 返回或退出。

🌍 **换个优选地址**　按 <kbd>3</kbd> 输入域名或 IP，再按 <kbd>2</kbd> → <kbd>2</kbd> 复制新链接。

🩺 **连不上了？**　先按 <kbd>2</kbd> 重新导入。还没恢复就按 <kbd>5</kbd> 看日志，按 <kbd>4</kbd> 重启服务。

🔄 **更新面板**　按 <kbd>U</kbd> 立即检查，有新版按 <kbd>2</kbd> 安装，按 <kbd>3</kbd> 切换自动更新。

<a id="faq"></a>

> 💡 **为什么有时要重新扫码？** Cloudflare Quick Tunnel 重建后，临时域名可能会变。EasyNode 会刷新服务器上的链接，手机里保存的旧链接需要重新导入。

<a id="care"></a>

<details>
<summary>💗 「自愈守护 3/3」检查什么？</summary>

退出面板后，三个任务仍会运行。

- **每分钟**检查链路，异常时尝试恢复服务。
- **每 3 分钟**检查隧道域名，变更后同步直连链接。
- **每 5 分钟**按当前域名和优选地址刷新优选链接。

</details>

<details>
<summary>🪶 小内存 VPS 怎么分配资源？</summary>

EasyNode 按总内存分档。总内存不超过 512 MB 且 Swap 不足 256 MB 时，会尝试创建专用交换文件。下表是 systemd 的 `MemoryHigh / MemoryMax` 限制。

| 内存档位 | Xray | cloudflared |
| --- | --- | --- |
| 64 MB | `32M / 40M` | `36M / 44M` |
| 128 MB | `48M / 56M` | `52M / 64M` |
| 256 MB | `72M / 88M` | `80M / 96M` |
| 512 MB | `96M / 128M` | `80M / 112M` |
| 1 GB 及以上 | `256M / 384M` | `128M / 256M` |

</details>

<details>
<summary>🧹 按 6 卸载前，旧版用户请先看这里</summary>

**旧面板卸载可能误停其他实例或删除共享程序。** 如果缺少 `/etc/easynode/.install-id`，请先备份配置并核对服务路径，别直接用旧面板卸载。新版按安装标识清理 EasyNode 专属资源。

</details>

---

<div align="center">

**EasyNode v1.5.0** · [安装脚本](easynode.sh) · [更新说明](docs/panel-release.md)

Xray（VLESS + WebSocket）· cloudflared<br>
Debian / Ubuntu / Alpine · amd64 / arm64

</div>
