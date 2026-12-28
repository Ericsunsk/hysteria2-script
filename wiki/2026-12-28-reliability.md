# hy2 运维可靠性与恢复

2026-12-28，用户在[首轮审计修复](2026-12-28-install.md)后选定本轮覆盖 P0 至 P3。首轮工作区快照为本地 `Ericsunsk/hysteria2-script@0478866`。下列记录对应 2026-12-28 的本地代码 `Ericsunsk/hysteria2-script@a07d00c`，可用 `git show a07d00c:install.sh` 复核。

## 升级与迁移

- `hy2 update` 升级 Hysteria 内核，`hy2 upgrade` 更新管理脚本，`hy2 version` 分别显示两者的版本。`hy2 rollback` 使用最近一次成功切换前保留的内核检查点。
- Systemd 按架构核对官方 Release 的 SHA-256、二进制版本和运行中的进程。Docker 核对镜像 ID、版本和运行状态，保存旧镜像用于离线回退。手动回退作用于当前容器。日后按原 Compose 清单强制重建时，仍会使用清单中的镜像引用。
- Docker 默认镜像改为 `tobyxdd/hysteria:v2`。脚本生成的旧清单可随内核更新迁移，自定义镜像按清单处理。来源见[上游镜像发布流程](https://github.com/apernet/hysteria/blob/master/.github/workflows/docker.yml)。
- 旧 Cron 命令在调用 `hy2 update` 前就可能执行全机日志清理。更新脚本后应在下次调度前执行 `hy2 cron`，选 1 重建每周日 03:00 的更新任务，或选 2 关闭。迁移按已知命令匹配，保留同文件中的其他任务。

## 配置和主机改动

- 新装、重新配置和 `hy2 tune` 区分实测、估算和默认带宽。测速失败仅在首次安装时允许使用默认值。安装和 `hy2 info` 共用节点输出，覆盖 ACME、IPv6 和特殊字符。部署锁持续到主机设置和节点输出完成，并发写入拿不到锁时返回非零，调用方可稍后重试。
- Linux 网络参数由 `hy2 kernel apply network` 显式启用，IPv4 转发单独用 `hy2 kernel apply forward`，`hy2 kernel restore` 按原值恢复受管项。卸载前检查服务停机和自启清理结果，保留旧版无归属记录的 sysctl 文件与管理员额外文件。
- UFW 依据规则和注释清理，Firewalld 按区域、端口和运行时或永久状态记录。Firewalld 无法区分删除后以完全相同参数重建的规则。
- `hy2 backup` 默认在 `/var/backups/hysteria` 创建权限为 `0600` 的 ZIP，包含配置和受管证书对。ACME 只保存声明配置，外部证书恢复时依赖原路径。`hy2 restore` 在原部署中验证并切换文件，重启检查后恢复原来的启停状态。失败或取消会尝试回滚文件与服务。

## 评审记录

2026-12-28 的两组评审针对 `Ericsunsk/hysteria2-script@b38992e`，以下行号指该次合并的 `install.sh`。这些问题由同日 `Ericsunsk/hysteria2-script@593bf61` 至 `Ericsunsk/hysteria2-script@a07d00c` 的 8 个提交处理。

### Standards

评审按 2026-12-28 用户提供的 `AGENTS.md` 记录了 6 项规范问题。

1. 第 2832、2907 行按名称清理容器和单元，缺少与本部署的关联检查。
2. 第 428、504 行在系统参数写入后提交记录失败时可能丢失原值。
3. 第 381、1801 行在服务账号拥有的配置目录下使用主机调优记录，需核实状态目录归属与权限。
4. 第 949、2043 行在部署与设置防火墙、Cron 之间释放锁，并发同端口重配可能混用两次部署的结果。
5. 第 2598、2718 行在读取 Systemd 启动路径失败后尝试调用 `PATH` 中的其他内核。
6. 第 49、1821 行注册快捷命令失败后仍可创建指向该命令的定时任务。

两项维护性建议涉及检查点清理（第 1097、2945 行）和配置读取（第 1404、2355 行）。升级和卸载对检查点额外文件的处理不同，节点展示和维护命令对端口、引号及 ACME 配置的支持范围也有差异。

### Spec

评审按 2026-12-28 的 P0 至 P3 验收范围记录了 5 项偏差。

1. 第 2839、2907 行未核实同名服务和容器的部署归属。对应工单 03 的受管资源清理要求。
2. 第 2562、2762 行只检查 Docker 的 `Running`，反复重启时可能误判恢复成功。对应工单 04 的重启验证和失败回滚要求。[Docker 状态实现](https://github.com/moby/moby/blob/v28.5.2/container/state.go#L316-L327)
3. 第 2368、2403 行的 ACME 静态检查拒绝合法内联配置，也接受错误的标量域名列表。对应工单 04 的旧配置兼容要求。
4. 第 2580、2762 行在已停止的容器中探测 `check`，启动后缺少补检。对应工单 04 的可用内核校验要求。
5. 第 2459 行将默认备份目录限制扩展到用户明确指定的普通 ZIP 文件。对应工单 04 的默认备份路径要求。

Standards 记录 8 项，影响最大的是误删其他部署和丢失参数原值。Spec 记录 5 项，影响最大的是误删其他部署和误判 Docker 恢复成功。

## 验证边界

2026-12-28，`Ericsunsk/hysteria2-script@a07d00c` 的 [CLI 回归](../tests/regression.sh)在 macOS Bash 3.2、Debian 12、Ubuntu 24.04 和 Rocky Linux 9 各通过 96 项。两份脚本通过 Bash 语法检查和完整 ShellCheck 0.12.0，[CI 工作流](../.github/workflows/ci.yml)通过 actionlint。本地验证采用临时目录和命令桩，Linux 容器禁用网络。托管 CI 和真实 VPS 的 Systemd、防火墙及公网连通性仍待验证。

2026-12-28，官方镜像 `tobyxdd/hysteria:v2` 的 `version` 返回 `v2.14.1`，`check --help` 返回未知命令。隔离容器用脚本生成的单端口自签配置和 OpenSSL 证书完成启动验证。该版本下 `hy2 doctor` 核对本机状态、常规配置和证书，完整内核配置检查取决于 `check` 子命令是否可用。

2026-12-28，在 Docker Desktop Engine 29.10.2 和 Compose v5.8.1 中，按本地镜像 ID 重建的隔离容器分别维持运行和停机状态。另按 `Ericsunsk/hysteria2-script@36ee98f` 的模板检查了临时项目和挂载。暂停和重启中的容器都曾返回 `Running=true`，`Status` 能区分两种状态。Compose V1 的兼容性由命令桩覆盖。

## 冗余审计与兼容性

2026-12-28，`Ericsunsk/hysteria2-script@ddd060e` 收录了上文的运维改动，其脚本、回归、README 和 CI 与本地 `Ericsunsk/hysteria2-script@a07d00c` 一致。用户随后要求审计并直接处理项目冗余。

2026-12-28，`Ericsunsk/hysteria2-script@dcbeae9` 让菜单与 CLI 共用命令分派。旧版 `hy2 upgrade` 校验候选脚本时检查顶格的 `case` 和最后一个非空行的 `esac`，因此保留了这两个入口标记。Docker 菜单每次刷新由 3 次容器查询减至 1 次，切换镜像后仍重新核验状态。安装用一次 Bash 读取替代 4 次 `cut`，备份恢复复用首次解析的证书路径。

2026-12-28，`Ericsunsk/hysteria2-script@dcbeae9` 的 macOS Bash 3.2 隔离回归由 96 项增至 99 项，全部通过。新增用例覆盖 Docker 运行与停机时的查询次数，以及未知命令进入数字菜单的行为。另用临时命令桩对照 `Ericsunsk/hysteria2-script@ddd060e`，121 个入口场景的输出、动作、参数与退出码一致，6 个自更新格式校验场景通过。

[返回索引](index.md)
