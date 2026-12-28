# 🚀 Hysteria 2 官方深度调优与一键自动化管理脚本 (`hy2`)

[![GitHub Repository](https://img.shields.io/badge/GitHub-Ericsunsk%2Fhysteria2--script-blue?logo=github)](https://github.com/Ericsunsk/hysteria2-script)
[![Hysteria Version](https://img.shields.io/badge/Hysteria-v2.x-brightgreen)](https://v2.hysteria.network)
[![Platform Support](https://img.shields.io/badge/CI-Debian%2012%20%2F%20Ubuntu%2024.04%20%2F%20Rocky%209-orange)](.github/workflows/ci.yml)
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

基于 [Hysteria 2 官方标准文档](https://v2.hysteria.network) 与 [GitHub 官方仓库 (apernet/hysteria)](https://github.com/apernet/hysteria) 深度打造的高性能、自动化 VPS 部署与调优脚本。

---

## ⚡ 极简一键安装

在 Linux VPS 上以 root 身份运行以下命令。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Ericsunsk/hysteria2-script/main/install.sh)
```

首次运行会注册快捷命令 `hy2`。在控制台选择 `1` 安装服务，之后也可直接运行 `hy2 install`。

---

## ✨ 核心特性

- **🐳 Systemd 与 Docker Compose**。可选择本地服务或使用官方镜像 `tobyxdd/hysteria:v2` 进行 Compose 部署。容器使用主机网络。见 [上游镜像发布流程](https://github.com/apernet/hysteria/blob/master/.github/workflows/docker.yml)。
- **🦎 Salamander QUIC 报文混淆**。可选启用 `obfs.type: salamander`，客户端需要配置相同的混淆密码。
- **📜 内置 ACME 与自签名证书**。有域名时可使用内核申请并续签证书，客户端启用证书校验。无域名时可选择自签名证书。
- **🔀 端口跳跃与端口占用检测**。可选单个 UDP 端口或自定义端口范围。脚本使用可用的 `ss` 或 `lsof` 检查端口占用。
- **🌐 IPv4 / IPv6 自适应监听**。检测到全局 IPv6 地址时使用 `:port`，否则监听 `0.0.0.0:port`。
- **🔥 配置与运行检查**。在内核提供且当前环境可执行 `hysteria check` 时使用该命令。安装、调优和恢复也检查本机服务运行状态，重启可能中断连接。
- **📈 带宽测速与动态 QUIC 窗口**。分别展示实测与估算结果，根据下行带宽和可用的内存检测结果计算接收窗口。
- **🚀 Linux 系统调优**。通过 `hy2 kernel` 按需设置 TCP BBR、FQ、缓冲区和 IPv4 转发。
- **🛡️ 默认局域网 ACL**。生成的配置拒绝访问 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16` 和 `127.0.0.0/8`。
- **🎲 随机默认端口和认证密码**。安装时可自定义。
- **🔄 内核升级与回退**。升级后验证版本和运行状态，保留上一个内核检查点。
- **⏰ Cron 自动运维**。首次安装默认每周日凌晨 3 点运行 `hy2 update`，系统日志由主机原有策略管理。

---

## 📋 快捷指令参考

| 快捷命令 | 功能说明 (Standard Command) |
| :--- | :--- |
| `hy2` | 呼出控制台面板 (Management Console) |
| `hy2 install` | 安装 / 重新配置服务 (Install / Reconfigure Service) |
| `hy2 tune` | 测速与网络优化 (Speedtest & Network Tuning) |
| `hy2 kernel` | 交互式 Linux 内核调优（主菜单 16） |
| `hy2 kernel apply network` | 启用 BBR、FQ 与 UDP 缓冲区调优 |
| `hy2 kernel apply forward` | 启用 IPv4 转发 |
| `hy2 kernel restore [network\|forward]` | 恢复指定或全部受管内核参数 |
| `hy2 cron` | 配置 Cron 定时运维 (Cron Auto Maintenance) |
| `hy2 update` | 检查与升级内核 (Update Hysteria Core) |
| `hy2 rollback` | 回退到上次升级保存的内核检查点 |
| `hy2 upgrade` | 升级管理脚本自身 (Update hy2 Script) |
| `hy2 version` | 分别显示管理脚本与内核版本 |
| `hy2 doctor` | 检查维护依赖、配置、TLS 和服务状态，诊断摘要保护凭据 |
| `hy2 backup [备份文件]` | 创建配置备份，默认保存在 `/var/backups/hysteria` |
| `hy2 restore <备份文件>` | 在当前部署中恢复并验证配置与受管证书 |
| `hy2 status` / `hy2 log` / `hy2 logs` | 实时查看服务日志，按 Ctrl+C 退出 |
| `hy2 restart` | 重启服务 (Restart Service) |
| `hy2 stop` | 停止服务 (Stop Service) |
| `hy2 info` | 查看节点配置与分享链接 (View Node Info) |
| `hy2 uninstall` | 卸载服务 (Uninstall Service) |

### 升级、回退与旧版迁移

- **升级管理脚本**用 `hy2 upgrade`。旧版 Cron 会先清理全机的 journal 再运行更新，升级脚本后立即执行新版 `hy2 cron`，选择开启新任务或关闭旧任务。关闭后重新配置服务会保留关闭状态。`hy2 update` 遇到旧任务也会迁移它，已排程的旧任务可能在此之前开始执行。
- **升级 Hysteria 内核**用 `hy2 update`。Systemd 从官方 GitHub Releases 下载匹配架构的二进制，并核对 SHA-256 和版本。Compose 拉取当前配置的镜像，脚本生成的旧版 `apernet/hysteria:latest` 引用会迁移为 `tobyxdd/hysteria:v2`，自定义镜像仍按原引用拉取。
- **回到上一版本**用 `hy2 rollback`。成功切换内核后，旧二进制或 Docker 镜像保存在 `/etc/hysteria/.hy2/releases`。Compose 回退按保存的镜像 ID 重建容器，清单中的镜像标签仍指向升级配置。后续执行 `hy2 update` 或用 Compose 重新创建服务时，可能再次运行该标签对应的镜像。内核升级与回退会保持原来的启动或停止状态，正在运行的服务可能短暂中断。

### 备份、恢复与诊断

- `hy2 backup` 默认在 `/var/backups/hysteria` 创建仅所有者可读写的 ZIP。可以指定普通文件路径，例如 `hy2 backup /etc/hysteria/manual.zip`。脚本会保护已有文件、符号链接和受管路径。备份含 `config.yaml`。配置引用脚本受管的 `server.crt` 和 `server.key` 时，两者也会入包。使用 ACME 时，备份包含域名等配置，由内核管理证书缓存和签发。外部 TLS 证书和私钥仍由管理员单独保管。备份范围限于上述文件，包含明文凭据。
- `hy2 restore <备份文件>` 需要已部署的 Systemd 服务或 Docker 容器。外部 TLS 文件需在配置引用的路径可用。恢复过程中会验证文件和服务，成功后保持之前的运行或停止状态。失败时会尝试还原原文件与服务状态。
- `hy2 doctor` 检查本机状态。官方 Docker 镜像中已验证的 Hysteria v2.14.1 无 `check` 子命令，此时诊断和恢复使用常规配置、TLS 静态检查和各自的本机服务状态检查。远程 QUIC 连通性需用客户端单独验证。`hy2 version` 在内核版本无法确认时仍会打印脚本版本，并返回非零。

### 测速、系统调优与卸载

- `speedtest-cli` 是可选依赖。测速会在需要时改用 Cloudflare 测量下行，以上下行来源提示为准。选择测速后，重新配置和 `hy2 tune` 遇到测速失败时会保留原配置并返回非零。首次安装测速失败时会提示使用默认上行 `200 mbps` 和下行 `500 mbps`，主动跳过测速也会使用这组默认值。
- 系统范围的网络参数由 `hy2 kernel apply network` 按需启用，IPv4 转发用 `hy2 kernel apply forward` 单独启用。使用 `hy2 kernel restore` 或卸载时只撤销可确认归属的改动，并保留管理员后续修改的值。检测到旧版 `/etc/sysctl.d/99-hysteria.conf` 时，需要先由管理员检查该文件。
- 卸载先确认服务停止，再移除受管配置和记录，保留其他防火墙规则、ACME 缓存、额外文件和备份。Firewalld 端口规则没有独立的所有权标记。手动删除脚本创建的规则后，若按相同区域、作用域、协议和端口重建，卸载仍可能按原记录移除该规则。

### 平台与验证

支持具备相应包管理器、服务管理器和内核能力的 Linux VPS。CI 在 Debian 12、Ubuntu 24.04 和 Rocky Linux 9 容器中运行，使用只读挂载和无网络环境。CentOS、AlmaLinux 和 Arch 有安装分支，验证矩阵覆盖前述三个发行版。测试用临时文件及命令桩模拟包管理器、Systemd、Docker、防火墙和网络，可在本地执行以下检查。见 [CI 工作流](.github/workflows/ci.yml)。

```bash
bash -n install.sh && bash -n tests/regression.sh
shellcheck install.sh tests/regression.sh
bash tests/regression.sh
```

---

## 📄 客户端配置参考

### 1. 分享链接格式 (`hysteria2://`)

安装完成后可复制节点链接，之后也可用 `hy2 info` 查看。节点支持单个 UDP 端口或单个连续端口范围，ACME 配置使用列表里的第一个域名。链接包含认证密码，启用 Salamander 时也包含混淆密码。端口跳跃时，地址使用范围起始端口，`mport` 指定完整范围。以下为自签名证书的示例。

```text
hysteria2://<password>@<server_ip>:20000?insecure=1&peer=bing.com&sni=bing.com&alpn=h3&mport=20000-30000#Hysteria2_Node
```

### 2. Clash Meta (Mihomo) 配置片段

```yaml
proxies:
  - name: Hysteria2-Node
    type: hysteria2
    server: your.vps.ip
    port: 20000
    ports: "20000-30000"  # 单端口配置可省略此项
    password: your_secure_password
    sni: bing.com
    skip-cert-verify: true  # 使用 ACME 证书时设为 false
```

---

## 📜 开源许可

本项目使用 [MIT License](LICENSE) 开源。

## 🛠️ 参考链接

- **Hysteria 2 GitHub 官方仓库**：[apernet/hysteria](https://github.com/apernet/hysteria)
- **Hysteria 2 官方文档**：[v2.hysteria.network](https://v2.hysteria.network)
- **本项目仓库**：[Ericsunsk/hysteria2-script](https://github.com/Ericsunsk/hysteria2-script)
