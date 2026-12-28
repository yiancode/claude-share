# 干净环境与账号轮换

简体中文 | 本文。English: [clean-environment.md](clean-environment.md)。

在一台 VM 上停用旧的 Claude Code 账号时，只删 `~/.claude/.credentials.json`
不够。取证时常见三类残留信号：

1. **操作系统身份。** `/etc/machine-id`（以及作为真实文件存在的
   `/var/lib/dbus/machine-id`）保持不变，后续会话记录里仍可能出现。
2. **账号状态。** 旧 `accountUuid` 留在 `~/.claude.json`、插件文件
   （例如 `~/.claude/cc-plugin-buddy/buddies.json`），以及
   `history.jsonl`、`projects/`、`plugins/`、hooks 里。
3. **网络身份。** 浏览器 OAuth 走住宅 IP，而 VM 上 Claude Code 流量走
   机房 IP（`hosting: true`），会立刻形成双出口不一致。

`claude-share vm ...` 提供两条工作流。

## 推荐：新建干净 VM

用干净镜像创建一台新的云主机，然后初始化：

```bash
sudo claude-share vm bootstrap --user claude --yes
```

可选增强：

```bash
# 从现有用户复制 SSH authorized_keys 与 git 姓名/邮箱，
# 从某个目录迁移 git 仓库，并启动本机回环代理。
umask 077
printf '%s\n' 'socks5://USER:PASS@resi.example:1080' > /root/proxy.url
chmod 600 /root/proxy.url

sudo claude-share vm bootstrap \
  --user claude \
  --from-user ubuntu \
  --migrate-from /mnt/old-home \
  --upstream-file /root/proxy.url \
  --yes
```

全新镜像本身已有唯一 machine-id。只有在复用了仍带着旧 id 的磁盘镜像时，
才需要加 `--reset-machine-id`。

然后以新用户 SSH 登录，执行 `claude /login`。浏览器 OAuth 应走与 VM
**相同**的住宅出口 IP。

## 原地干净重置

如果必须复用现有 VM：

```bash
sudo claude-share vm reset \
  --from-user ubuntu \
  --new-user claude2 \
  --yes
```

该命令会：

1. 把旧用户的 `~/.claude` 与 `~/.claude.json` 备份到
   `/var/backups/claude-share/reset-<timestamp>/`，再从在线家目录清除。
2. 备份并重置 `/etc/machine-id`（dbus machine-id 若不是软链也会一起更新）。
3. 创建锁定密码的新 Linux 用户，复制 `authorized_keys`、仅复制 git
   姓名/邮箱，并准备空的 `~/.claude`。
4. **只迁移 git 仓库。** 复制时排除 `.claude/`、`.claude.json`、
   `history.jsonl`、`cc-plugin-buddy/`、`buddies.json`、`.claude-share/`。
5. 可选启动回环代理（`--upstream-file`）。
6. 执行 `claude-share vm verify`。

常用选项：`--dry-run`、`--keep-machine-id`、`--code-root`、`--repo`、
`--skip-clear-old`、`--skip-verify`。

重置 machine-id 后建议重启，让 dbus/journal 使用新值。

## 本机回环住宅代理

上游凭证必须放在 `0600` 文件里，不要写进命令行：

```bash
umask 077
printf '%s\n' 'http://USER:PASS@resi.example:8080' > /root/proxy.url
chmod 600 /root/proxy.url

sudo claude-share vm proxy setup --user claude2 --upstream-file /root/proxy.url --yes
sudo claude-share vm proxy status --user claude2
sudo claude-share vm proxy check --user claude2
```

默认监听 `127.0.0.1:17890`，并且只把回环地址写入用户 shell 配置：

```bash
export HTTP_PROXY=http://127.0.0.1:17890
export HTTPS_PROXY=http://127.0.0.1:17890
export ALL_PROXY=http://127.0.0.1:17890
export NO_PROXY=localhost,127.0.0.1,::1
```

密码不会进入 shell 环境、bash history 或命令输出。
`vm proxy status` 只会打印打码后的上游 URL。

## 校验

```bash
sudo claude-share vm verify --user claude2
```

检查项：

- 当前 `/etc/machine-id` 存在，且在已知旧值时与旧值不同
- 新用户家目录下不再出现旧 machine-id 和已记录的账号 UUID
- 新家目录没有残留凭证文件
- 若已安装 `claude`，`claude auth status` 显示未登录
- 迁移后的仓库仍包含 `.git`
- 若代理在运行，可通过回环监听访问出口 IP

## 安全说明

- 破坏性步骤需要 `--yes` 或交互确认。
- `--dry-run` 只打印计划，不改系统。
- 备份目录由 root 持有，权限 `0700`。
- 新用户密码被锁定，登录依赖复制过来的 SSH 公钥。
- 这套工具隔离的是**你自己的** VM 身份和 Claude 状态，不会把 token、
  插件缓存或旧会话记录拷进新家目录。
