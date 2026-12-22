# vps-kit

面向 Debian 12 / Ubuntu 24.04 的 systemd 系统。请从可信且只有管理员可写的完整 checkout 运行。

## 用法

```sh
bash main.sh                 # 交互菜单，选中即执行（需要 root 的操作会自己检查）
bash main.sh --recommended   # 按推荐顺序执行
bash main.sh --snapshot      # 只读快照，不探测公网
bash main.sh --dry-run       # 只看计划，不执行任何东西
bash base/preflight.sh       # 环境预检，告诉你哪些功能在这台机器上可用
```

**默认就是执行**，`--dry-run` 才预演。无交互终端时任何写路径都会拒绝（返回 3），不会静默执行半截。

### 退出码约定

全仓统一，不按模块各自发挥：

| 码 | 含义 |
|---|---|
| 0 | 真的做完了（或本来就只读的信息型模块，如 `base/preflight.sh --dry-run`） |
| 1 | 已经开始执行，但中途失败（已按能力回滚） |
| 2 | 前提不满足或参数非法：缺 root、依赖缺失、发行版不支持、未知参数、非官方来源 |
| 3 | 没有执行：无交互终端、用户取消、EOF；**不是成功** |

`--dry-run` 会做只读的前提检查，把真实执行会被拒绝的理由直接列出来（例如
“已有配置或设备”“其他监听端口未在放行计划内”）。它本身仍返回 0——预演不等于执行，
但结论会写清楚，不让“预演通过”被误当成“真跑一定成功”。

### 组网模块怎么用

三个需要你从服务商面板复制内容，脚本解析后自己执行，**不会 `eval` 你粘贴的东西**：

| 模块 | 你要准备的 | 脚本做什么 |
|---|---|---|
| `conn/warp.sh` | Cloudflare Zero Trust 的 `cloudflared service install <token>` 那一行 | 从官方 apt 源装 cloudflared，只提取 token，用它自己执行 `cloudflared service install` |
| `conn/komari.sh` | 面板「添加服务器」里那**一整条**命令（含 `-e`/`-t` 以及 `--interval`、`--disable-web-ssh`、`--install-version` 等） | 只接受 `raw.githubusercontent.com/komari-monitor/komari-agent/.../install.sh`，自己下载该脚本并以**你的全部参数**执行，所以间隔/禁用项/版本都按你的配置生效；非官方来源、缺 token、含 `;`/`&&` 一律拒绝 |
| `conn/frp.sh` | 你的 `frpc.toml` 内容 | 从 GitHub Release 装 frpc，校验是合法 toml 且有 `serverAddr`，写入 `/etc/frp/frpc.toml` |
| `conn/ts.sh` | 不需要（官方源直接装）；登录时点它打印的链接 | 从官方源装 tailscale，`--status/--up/--down` 管理 |

四个模块都有 `--status`；`warp`/`frp`/`komari` 还有 `--uninstall`（`frp` 另有 `--config` 用于换配置）。

### 其它

推荐流程只对允许调度且输入 y 的模块执行，EOF/q 停止。SSH 认证项在菜单和推荐流程中都只显示说明，需要一个独立的手动入口。所有写路径在真正执行前都会再问一次。

`base/mirror.sh`、`base/pkgs.sh` 等基础模块没有脚本下载、执行缓存或递归清理；拒绝 `--base-url`，旧 `--cache-dir` 只做参数兼容、不读写该路径。

**一个例外要说清楚**：`conn/komari.sh` 会下载并运行 Komari 官方的 `install.sh`。这是这个模块的设计前提——面板给出的命令本身就是“用这套参数跑官方安装脚本”，只有这样才能让 `--interval`、`--install-version` 等配置真正生效。约束是：脚本 URL 必须精确匹配 `raw.githubusercontent.com/komari-monitor/komari-agent/…/install.sh`（含 ref 段校验，拒绝 `..` 归一化绕过），下载后复核 `%{url_effective}` 仍等于声明地址，参数逐词过白名单。其余三个组网模块不执行远程脚本，`conn/warp.sh` 只从粘贴内容里取 token。包安装本身需要现成的、管理员信任的发行版软件源，可能联网并启动服务；无确认不安装。快照不是全面安全审计，读取失败显示未知。

### 原菜单功能对照

|路径|当前支持和边界|
|---|---|
|base/system.sh、timezone.sh、ntp.sh|三个独立选择，均默认保持；主机名读回后更新 hosts；时区和 NTP 开关通过 timedatectl 验证。不把启用 NTP 当作已同步。|
|base/mirror.sh|Debian 12/13（bookworm/trixie）与 Ubuntu 24.04（noble）。仅支持原厂 debian.sources / ubuntu.sources 简单 DEB822 格式、显式发行版 keyring。固定切换至 ftp.debian.org 或 us.archive.ubuntu.com 的 HTTPS 主镜像，暂存验证 InRelease 后才替换，保持安全仓库。传统 sources.list、自定义源及密钥不支持。非交互终端（stdin 不是终端）明确打印“非交互：未执行换源”并以退出码 3 结束，不再静默返回 0，避免被误读为已换源。|
|base/pkgs.sh、lang.sh|git/vim/curl；安装发行版 locales，生成中英文 UTF-8，可选默认语言。不再隐式启动 nginx。|
|stor/swap.sh|generator-only，整数 MiB，启动 dev-zram0.swap 并核对 /proc/swaps；拒绝已有配置/设备和容器。独立 --swapfile-mib 只新增 /swapfile，保留空间并原子替换 fstab。不要与其他存储配置并发执行。|
|stor/mount.sh|按 UUID 选择独立数据盘的已有 ext4/xfs 分区；仅创建 /mnt/vpskit-UUID 并限制性只读挂载，不格式化、不改 fstab、不承诺开机自动挂载。仅支持可唯一识别的普通块设备拓扑。|
|stor/tuning.sh|仅调整并验证运行时 swappiness，不覆盖持久设置。|
|net/dns.sh|systemd-resolved 链路级严格 DoT（IP#证书名），不提供 DoH。读回配置不是证书或联网测试。|
|net/tcp.sh|直接控制台、非默认路由接口的 MTU 1280–1500；或客户端 TFO 0/1。拒绝不确定拓扑，无持久化。|
|base/preflight.sh|**环境预检**：只读汇总系统/虚拟化/网络/磁盘，并给出 BBR、BBRv3、ZRAM 的可用性结论。容器（LXC/Docker）会被识别，BBRv3 在容器内的菜单项置灰。|
|net/bbr.sh|**BBR（内核自带）**：只切本次运行，读回并失败回滚；不加载模块、不持久化、不换内核，也不把算法名当成 BBRv3 版本证明。内核不支持 bbr 时明确拒绝并提示改用 `net/bbr3.sh`。|
|net/bbr3.sh|**BBRv3（XanMod LTS）**：从 `deb.xanmod.org` 安装 `linux-xanmod-lts-<x64vN>` 元包并持久化 `fq`+`bbr`。固定源、固定 keyring 并校验指纹 `D38D…E623`，按 CPU 特性选最低可用 x86-64 级别，不卸载旧内核，不自动重启（只问一次，默认稍后）。`--rollback` 只删元包与本工具的 sysctl 文件，不删具体内核包。|
|两个 BBR 入口的关系|原生支持就走 `net/bbr.sh`（不动内核）；不支持时它会拒绝并指向 `net/bbr3.sh`。BBRv3 变更内核，风险高，已列入实机未验证。|
|id/user.sh、key.sh|创建新普通账号，可单独决定是否加入已有的 sudo 组，不顺带改 sshd；以本人权限写入固定 authorized_keys。|
|id/sudo.sh|只为选定账号安装一条固定的 `/usr/bin/id -u` 诊断 sudo 规则，不授予任意免密 shell，也不复用 user.sh 的建号逻辑。|
|hard/auth.sh|菜单与推荐流程只展示计划；全局禁用密码及键盘交互仅有独立的手动实验入口，生产未放行。|
|hard/port.sh、ufw.sh|默认只预演；直接 `--apply` 一律拒绝（退出 2，且在调用任何外部命令前拒绝），写路径只有手动实验入口 `--experimental-apply`，**生产未放行**。port 需独立本地救援控制台、`MIGRATE <旧> <新>` 授权、私有 `/run` 试验监听，以及第二连接在新端口留下的 journal 证据，才无覆盖发布 drop-in 并 reload，失败回滚并核验旧端口。ufw 需 root、救援控制台、可核验的 sshd 监听与现有连接证据、精确确认令牌，失败按已记录动作逆序回滚。两者都只支持标准 `ssh.service`（非 socket 激活），实机重载、真实登录、规则顺序和重启持久性均未验证——**未实现的是实机验收，不是代码路径**。|
|hard/f2b.sh|独立控制台确认后安装发行包、校验配置、服务及 sshd jail。不覆盖既有 jail；jail 未启用即报告不完整。|
|hard/crowdsec.sh|救援控制台选择 iptables 后，要求发行版同时提供引擎与 iptables bouncer；无可信候选即拒绝。验证本地 API 和两个服务，不添加第三方源或测试封禁。|
|run/node.sh|从已配置发行版来源安装 nodejs、运行版本检查；不是 NVM。|
|run/py.sh|以普通用户新建 .vpskit-venv，不含 pip；root 菜单选择目标用户后降权进入其 home 创建。|
|run/docker.sh|需同时有 docker.io 和 docker-compose-v2 发行版候选，验证本地 daemon 和 compose 子命令。不接受 v1 替代，可二次确认新建 bridge 网络，不接管已有网络或自动指定网段。Debian 12 如无 v2 候选将拒绝安装。|
|conn/ts.sh|**Tailscale**：从 `pkgs.tailscale.com` 官方源安装，固定 keyring 指纹 `2596…5868`。`--status/--up/--down` 管理。不改 sshd、不改防火墙。|
|conn/warp.sh|**Cloudflare Tunnel**：从 `pkg.cloudflare.com` 官方源安装 cloudflared（指纹 `CC94…5E73`），粘贴面板命令后只提取 token 自己执行。`--status/--uninstall`。|
|conn/komari.sh|**Komari Agent**：从 GitHub Release 装对应架构的 agent（按公布大小 + ELF 头校验），粘贴 `--endpoint/--token` 后生成 systemd 单元。`--status/--uninstall`。|
|conn/frp.sh|**frp 客户端**：从 GitHub Release 装 frpc（同样校验），粘贴 `frpc.toml`（必须含 `serverAddr`，拒绝 exec/command 等键）。`--status/--config/--uninstall`。|
|conn 安装器（lib/conn.sh）|两种模式共用：apt 官方源（源/keyring/指纹固定）与固定产物（摘要校验）。都不 eval、不执行远程脚本。|
|clean/cache.sh|预览并确认 APT clean；不 autoremove、不递归删临时目录。|
|clean/logs.sh|`--vacuum --time 7d` / `--vacuum --size 100M` 回收旧 journal；**`--truncate` 只截断 `State: ARCHIVED` 的归档文件**，活动日志（ONLINE）绝不触碰。无 TTY 不执行（退出 3）。|
|clean/snap.sh|默认 dry-run 只读列出 snap 清单及 `var/snap/`、`root/snap/`、`~/snap/` 数据路径。`--apply` 只生成计划；**`--remove` 才真正卸载**：逐项确认 + 末次确认后执行 `snap remove`（不带 `--purge`），随后用 `snap list` 读回确认已消失。不删除任何用户数据目录；无 TTY 直接拒绝（退出 2）。|
|summary.sh|只读系统、磁盘、内存、网络、监听与 SSH 摘要；末尾给出**登录命令**（用 sshd 实际端口 + 本机地址 + 有公钥的用户），装了 `qrencode` 还会打印二维码。不探测公网 IP 或远程服务。|

**推荐流程不等于菜单全覆盖。** `bash main.sh --recommended` 只包含上表中标记为可调度的子集；`hard/crowdsec.sh`、`clean/snap.sh`、`summary.sh` 以及手动实验入口不在推荐流程里，需要另走菜单或直接调用。推荐流程带 `KVM_ONLY` 的项在容器中跳过，SSH 认证项只显示说明、从不调度。

安装前需分别同意刷新索引和执行事务。只接受支持的单一原厂 DEB822 布局，其他源不参与解算。独立的 APT 配置、包索引和归档缓存同时用于预览和安装；所有需要获取的包（含依赖）只从该索引解算，不删除包、不安装推荐依赖。每个源/套件都必须有指定系统归档 keyring 验证的 InRelease；不将 trusted 或 Origin 字符串本身当成密钥证明。前提是系统 keyring、APT/dpkg、既有已安装依赖和管理员可信；不审计已安装文件或发行版维护脚本。若签名索引没有 `Valid-Until`，只能检查签名、套件及 `Date` 不在未来，不能证明索引足够新，也不能排除重放旧签名索引。临时目录只开放遍历，下载账户 `_apt` 只可写 `partial/`；预检不可达即中止。发行版实机中的下载沙箱及服务状态未验证。安装并非原子事务，不保证自动卸载回滚。

### SSH 密码与键盘交互认证

**发布状态：仅限离线验收，生产未放行。** 第二轮独立复验当时为 34 项测试（本批为 53 项，见下文“本批测试”），包括菜单不调度和模拟的无终端恢复。真实 OpenSSH 仅解析临时配置；没有启动监听、验证登录，或证明目标系统的 systemd 能在救援终端断开后恢复。

**systemd 事实（已核实，不再是“兼容性未知”）：** 本机 systemd 257 的 `systemctl show` 对空的 exec 数组成员（`ExecCondition`/`ExecStartPre`/`ExecStartPost`/`ExecStop`）**整行不输出**。早前的监护实现要求这些键存在，导致 `--experimental-apply` 在任何写入前就必然失败。现在只要求 `ExecStart`、`ExecStopPost`、`DropInPaths` 等确实存在的键；上列空 exec 数组按“必须缺席”处理，一旦出现即拒绝。回归用真实 `systemctl show` 录制输出（`Id=dbus.service` + `DropInPaths=`）而非手写全键集合。Debian 12 的 systemd 252 与 Ubuntu 24.04 的 systemd 255 尚未实测，预期行为相同但未取样本。

`bash hard/auth.sh` 或 `--dry-run` 只打印计划（退出 0）。普通菜单和推荐流程即使带 `--apply`，也只展示说明，不发出确认提示或调度这个模块。单独运行 `bash hard/auth.sh --apply` 会拒绝（退出 2）。仅有显式的 `bash hard/auth.sh --experimental-apply` 手动实验选项，须在**独立的本地 root 登录控制台**上操作，且下列前提全部可核验。无交互终端或安全取消为退出 3；前提不足、验证失败或恢复未确认返回非零，不报成功。

改动对**所有账号**生效，工具只验证选定的一个管理账号。保持控制台和原连接可用，不要并发修改 SSH/PAM、重载服务或在事务中升级系统。不会改 SSH 端口、UFW、账号、公钥文件、PAM 或主配置。

1. 选定本地账号。看到提示后，从真实管理端用普通 Ed25519 密钥**新建** SSH 交互连接，不用已有 ControlMaster、不做转发。进入 root shell（普通账号可用已有的 `sudo -i`），在该 shell 运行 `echo $$`，把 PID 输入**救援控制台**；保留这个 shell。根身份、进程树、Linux 审计登录 UID、TCP 端点和同一启动/服务实例的受信 sshd journal 记录均须吻合。没有 `SSH_CONNECTION`、存在密钥文件或回答 y 都不是证明。核对来源及指纹后，输入 `DISABLE 账号名` 才授权。
2. 先用同机的无终端系统单元演练超时及独立 `ExecStopPost`，核对调用身份、命令、I/O、期限和本次回执。演练不写 SSH 配置、不发 HUP；只做配置解析、监听身份和信号权限检查，不能代替实际重载验证。没有回执就不发布试用配置。试用单元同样由系统管理器单独运行，输入接 `/dev/null`，输出进 journal，运行上限三分钟；不转发救援终端。人工输入只留在原控制台，经私有事务目录传递。
3. 对**实际用户、来源和监听端点**执行 `sshd -t` 和 `sshd -T -C`，只允许两个认证开关改变。试用 drop-in 只引用本次 `/run` tmpfs 中的配置，先验证该路径消失时仍按原配置解析。只对受控监听主进程通过 pidfd 发 HUP，不 restart、不向会话或进程组发信号；等待该进程的重载日志及新监听套接字。
4. **等控制台提示重载已核验后**，从同一来源、同一账号和密钥另开 SSH 并进入管理 shell；在 90 秒内提交新的 shell PID。先核对重载后的新 sshd 子进程、公钥登录记录和仍在线的原连接，才无覆盖地链接 `/etc/ssh/sshd_config.d/61-vpskit-auth.conf`。之后再读回有效配置、复核新会话并写入本轮回执。

**拒绝范围：** 仅限非容器的 Debian 12 / Ubuntu 24.04、cgroup v2、标准系统级 `ssh.service`；拒绝 socket 激活（含使用该默认方式的 Ubuntu 主机）、服务覆盖、自定义启动参数、其他 sshd 进程树、无法核验日志/套接字/管理权限等情况。不替用户切换服务方式。控制台须由 logind 证明为本地 VT/串口上的 root `login`，不接受 pts、tmux 或仅口头确认有云控制台。SSH 管理 shell 限本机同根、同命名空间的 bash/dash。仅接受首条有效指令为标准全局 Include、无既有 drop-in 的简单原厂配置和受限的本地 Unix PAM 栈；Match、其他 Include、显式 AuthenticationMethods、OTP/未知 PAM 链、自定义配置等均拒绝。已有受管文件也不接管。信任本机内核、系统二进制、systemd/logind、journal 和管理员，不审计它们的完整性。

**失败时：** 取消、超时、终端断开或发布进程被杀，都不能凭“reload 返回成功”提交。恢复入口不依赖控制进程、终端或人工回复；同一启动内由管理器独立运行，只撤销可辨认的本事务配置，验证原有效配置和同一 sshd 重新监听。未核验时保留诊断，不报成功。保留救援控制台，查看 `/run/vpskit-ssh-auth/`（可能有 `recovery-error`）和 `journalctl -b -u <打印的事务单元名>`；演练对应同名前缀的 `-probe.service`。不要盲删文件或重启服务。

若首次链接明确被拒，且同一调用的记录、暂存文件、原有效配置和监听读回均吻合，则不发 HUP，回执为 `unchanged`（未提交）。仅看不到受管文件不能跳过恢复；证据缺失、状态漂移或清理不完整时，保留保守恢复或诊断，不报成功。

**未发布残留：** 若事务在创建 `/run/vpskit-ssh-auth` 后、任何单元启动或 drop-in 链接前失败，目录会残留并使后续实验被拒绝。此时可在控制台执行 `bash hard/auth.sh --discard-unpublished`：仅当目录内只有 `request`、三个脚本副本和可选的 `recovery-error`，且控制进程已不存在时才清理；一旦出现 `baseline`/`armed`/`prompt`/`commit`/`result` 等发布痕迹，或控制进程仍在运行，一律拒绝并保留诊断。已确认提交的 `61-vpskit-auth.conf` 不会因此被删除。该命令**只在核验通过并实际删除后才报成功**；目录不存在、`request` 不可解析或清理失败时以非零退出并保留现场，不打印成功提示。

此前追加修复的 42 项 SSH 专项测试通过独立离线复验。现已修复临时策略删除失败时提前退出的问题：未提交的事务仍尝试撤下已核验归属的 `/etc` drop-in，只在原有效配置和监听身份可核验时按需发 HUP。外来文件不删除；临时策略或目录清理失败时保留诊断，不写完成回执，也不因此撤销已确认提交的持久文件。

**跨重启边界：** 在 `/etc` 中链接持久文件就是跨重启的发布点；`/run/vpskit-ssh-auth/commit` 只表示本次运行完成最终核验，不是持久化或断电恢复保证。链接前中断，可能留下引用已丢失临时策略的试用 drop-in；链接后、回执前断电，持久文件可能已生效。最后一次存活检查与写回执不是原子操作；如果控制端在两者之间断开，已验证的新配置仍可能保留。缺回执不能判断配置未发布，须用控制台核对两个文件和实际生效配置。

**本批测试：** 在禁止外联的 UID 65534 私有临时副本中，`python3 -IB tests/ssh_auth.py -v` 的 53 项 SSH 专项测试和 `bash tests/offline.sh` 完整离线回归均通过。覆盖属性查询参数、systemd 257 空 exec 录制回归、未发布残留清理命令不误报成功（CLI 级三分支：目录缺失、`request` 不可解析、合法未发布才真删；控制进程仍活时拒绝并保留文件）、空残留清理与活动事务拒绝、菜单不调度、断开 PTY、发布进程死亡、超时和链接后无回执时的同启动恢复，以及首次链接被拒、证据缺失、配置或监听漂移、外来文件冲突和临时策略 `unlink`、目录 `rmdir` 分别失败。独立恢复进程经过真实入口逻辑，但 systemd 身份与服务属性是夹具；已被真实录制推翻的那条键集合断言已改为可选键，其余 252/255 行为仍未取实机样本，不能把夹具当成实机证据。本机 OpenSSH 测试只解析临时配置及一次性 host key，不启动监听。目标系统的 tty/logind、journal 和进程归属、瞬态单元、HUP、真实登录及认证拒绝、故障恢复和重启持久性仍待验证。

### 离线验收

运行入口三种都可：① root 直跑 `bash tests/offline.sh`，会自动 `setpriv` 降权到 UID 65534 重跑；② 以 uid=65534 的普通用户直接运行（例如 `/usr/sbin/runuser -u nobody -- bash tests/offline.sh` 或 `su -s /bin/bash nobody -c 'cd <repo> && bash tests/offline.sh'`）；③ 显式降权 `setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs -- bash tests/offline.sh`。拿不到 `setpriv` 直接报错退出 2，不会打印绿色 skip。覆盖入口预演、菜单/推荐流程不调度写路径、部分拒绝路径、主机名、时间、DoT 回滚、TFO、MTU 拒绝、模拟挂载、包事务、venv 和 swap，并依次接入四套新增夹具：`tests/port.sh`、`tests/conn.sh`、`tests/ufw.sh`、`tests/snap.sh`（各自在 root 下也会自行降权）。单独复跑可执行 `bash tests/port.sh`、`bash tests/conn.sh`、`bash tests/ufw.sh`、`bash tests/snap.sh`，或显式降权：`setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs -- bash tests/snap.sh`。使用临时目录、mock 和临时签名 file: 归档（需要 gpg、gpgv 或 sqv、APT）；真实 apt-get update 只用于该本地 fixture，不安装软件或调用宿主 systemctl、mount、swapon、modprobe。尚未验证实际包可用性、systemd 服务、网络连通性、SSH 登录或重启持久性。

**硬上限——挂起必须表现为失败。** 每个套件调用都套 `timeout 300`，`tests/snap.sh` 的 pty 调用内层再套 `timeout 30`；缺 `timeout(1)` 或 `script(1)` 时直接以退出码 2 报错，不静默降级。挂起因此表现为 124/125，而不是无限等待。`snap`/`ufw`/`conn`/`offline` 的 rc 断言统一走 `expect_rc`（精确等值）：失败时打印“用例 / 期望 rc / 实际 rc”。

**断言自检有可证状态。** `expect_rc_self_test` 必须早于该套件第一条 `expect_rc` 调用；成功后置 `EXPECT_RC_PROBED=1`，`expect_rc` 每次调用累加 `EXPECT_RC_CALLS`（自检自身的调用不计入）。每个套件在打印自己的 `PASS` 行前先调 `require_rc_probe` 双闸门：自检没跑过、或一条真实断言都没跑过，都不许报通过。因此删掉自检调用、或把断言换成“孤岛”（只剩自检没有断言），都会立即失败而不是静默变绿。`tests/offline.sh` 另用 `tests/*.sh` 通配做结构门禁：凡出现 `expect_rc` 的套件必须有自检、有双闸门、且自检按行号早于第一条断言；新增但未跟踪的套件同样在扫描范围内。

**降权自证：目标为常量，读 `/proc/self/status`。** `tests/_drop.sh` 是唯一的降权实现：五个 shell 套件 source 它，`tests/ssh_auth.py` 以 `bash tests/_drop.sh --exec …` 调用。降权目标固定为字面量 65534:65534，**不读环境变量**；`DROP_UID`/`DROP_GID` 若被显式设成别的值，直接退出 2 并点名变量，不静默覆盖。校验读 `/proc/self/status`：`Uid:` 与 `Gid:` 的四列（real/effective/saved/fs）必须全为 65534（无条件）；`Groups:` 不得包含 root 组（gid 0），逐词精确比较而不是子串匹配（否则 gid 100/10 会被误判）。主组会出现在 `Groups:` 行，属正常（真实登录/`runuser`/`su` 经 PAM initgroups 必然如此），因此不能用“必须为空”做通用判据；只有当进程由 `drop_exec` 派生（带 `--as-65534` 标记、我们确实传了 `--clear-groups`）时，才额外要求 `Groups:` 为空。不用 `id`（可被夹具/别名伪造）、不用 `$EGID`（bash 没有该变量）、也不用 `${GROUPS[*]}` 判空（`--clear-groups` 后 bash 会把 egid 塞进去，正确路径反而会被判失败）。缺 `setpriv` 时退出 2，不打印绿色 skip；`--as-65534` 只是“已降权”标记，root 拿它调用会退出 1。

**源码级绝对路径审计（有明确上限）。** `tests/port.sh` 与 `tests/ufw.sh` 审计被调模块源码里 `/(usr/)?(local/)?(s)?bin/<name>` 形式的可执行字面量，除允许清单外必须为零。允许清单以**测试实参**为准：`tests/port.sh` 的 `extra_absolutes hard/port.sh /usr/bin/env /usr/bin/python3`，`tests/ufw.sh` 的 `extra_absolutes hard/ufw.sh /usr/bin/env`。上限：正则只匹配字面路径，`/usr/bin/$tool`、`$(command -v x)` 这类运行时拼接**不**覆盖，所以它挡的是“写死的外部命令”，不是“一切外部调用”。两条断言都带非空转自证：注入一条 `/usr/bin/touch` 后必须失败。

**失败记账不靠变量。** `tests/port.sh` 的 `bad()` 把失败条目追加到文件（`$t/fails.log`）而不是置变量，总结行只按该文件的条目数判定；变量在子 shell 里会静默丢失（把一段断言改成 `… | while read -r line; do eq …; done` 就会丢），文件追加不受影响。记录器本身也有自检：主 shell 与子 shell 各注入一条 `bad` 都必须落盘，探针随后回滚。因此“输出里出现 `FAIL` 文本”不作为通过/失败依据——判定只读记录文件。

**离线验收基线。** 最后一次完整离线验收通过的基线是快照 MANIFEST `5d5f8166…f930`（56 文件；两态 `offline` rc=0、skips=0）。**其后功能与优化批次已修改产品代码**，因此该基线的“产品代码未变”已不再成立；当前代码需重新验收后才可引用新的基线。

当前关键文件哈希（仅供追踪，不构成验收结论）：本轮的批量修复（退出码统一、`--dry-run` 语义、
UFW 规则解析、`conn/*` 组网安装路径）已改动以下文件，哈希随之变化，因此不再逐项列出旧值。
**这批改动之后尚未重新冻结基线**，引用哈希前请重新生成清单并复核。

**测试与文档加固（第三至第五轮）。**
- 降权目标改为常量，按 `/proc/self/status` 校验 `Uid:`/`Gid:` 四值全为 65534，`Groups:` 不得含 root 组 gid 0（由 `drop_exec` 派生的标记态额外要求为空）；`--as-65534` 仅作已降权标记；
- `expect_rc` 精确等值 + 自检 + `EXPECT_RC_PROBED`/`EXPECT_RC_CALLS` 双闸门 + 结构门禁（`tests/*.sh` 通配，含自检顺序检查）；
- `tests/port.sh` 改用文件式失败记账（`$FAIL_LOG` + `wc -l` 决定总结行），子 shell 内的失败不再消失；
- SSH 新增 CLI 级 live-controller 用例，专项 52→53 项。

这些加固只改 `tests/` 与本文档，不改变离线验收结论，也不构成生产放行。验收结论由独立只读线在冻结快照上判定。

以下两项已经独立复验，结论限于离线环境：

- **APT 权限：** 换源和安装两个入口在 `umask 000`、`022` 下都先在私有目录准备文件，确认配置及父目录不可被其他用户写入后才开放遍历。测试读取了实际文件模式；向 `_apt` 移交 `partial/` 和降权访问检查使用 mock，不是实际下载验证。
- **ZRAM 回滚：** 仅看到 swap 不活动还不够。模拟激活失败时，如果停止命令失败、setup 状态未知或仍活动、设备路径残留，脚本保留配置、返回非零并提示人工核对。确认恢复后才清理本次配置，且不会把这次激活报告为成功。未验证真实内核回收设备的时序或断电恢复。
