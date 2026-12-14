# nginx-tool

在 Debian / Ubuntu 上源码编译安装 nginx 并做生产环境基线配置的一键脚本。单个文件，带交互菜单，可重复执行。

```bash
bash <(curl -fsSL https://gh-proxy.org/https://github.com/3651809/nginx-tool/blob/main/install_nginx.sh)
```

不追求覆盖所有发行版，只解决一个问题：把一台干净的 Debian / Ubuntu 变成可以直接放站点的 nginx 服务器，且安装的每一步都能检查、修复、卸载。

---

## 特性

| 能力 | 说明 |
|---|---|
| 跟随官方最新版 | 每次 `install` 查询 nginx.org，稳定版发布补丁即升级，无需修改脚本；也可锁定具体版本 |
| 源码编译 | 不依赖发行版仓库中版本偏旧、模块被裁剪的 nginx |
| 发行版识别 | Debian 12/13、Ubuntu 20.04+ 直接运行；CentOS、Arch 等在动手前说明差异并退出，不产生半成品 |
| 幂等 | 重复执行不会重复编译；配置按版本号升级；站点配置永不覆盖 |
| 多镜像下载 | 华为云 / 搜狐 / 官方三源，自动测速择优，主源失败自动切换，下载后校验 tar 包 |
| 升级前预览变更 | 从官方 CHANGES 抓取目标版本的条目并打印，再决定是否升级 |
| 可回滚 | 每次升级将旧二进制保留在 `backup/`，菜单内一键切回 |
| 生产基线 | 日志按天切割保留 14 天、内核参数、句柄上限、关闭 `server_tokens`、`/healthz` 健康检查 |
| 体检 | 只读检查，输出 `✓ / ! / ✗`，定位到具体检查项与修复方式 |
| 证书签发 | Cloudflare / 阿里云 / 腾讯云 / 华为云 DNS 验证，或 HTTP 验证，含自动续签 |
| 一键卸载 | 完整删除，删除前先打包留档 |
| 误删防护 | `rm -rf` 前校验 `nginx.conf` 内的标记，非本脚本创建的目录拒绝删除 |

---

## 环境要求

| 项目 | 要求 |
|---|---|
| 系统 | Debian 12 (bookworm) / 13 (trixie)、Ubuntu 20.04 及以上 |
| 权限 | root |
| 内存 | 512MB 以上（低于 2GB 且编译内置 OpenSSL 时自动降并行度） |
| 网络 | 拉脚本要能访问 `gh-proxy.org` 或 jsDelivr；下载源码要能访问 `nginx.org` 或 `mirrors.huaweicloud.com`、`mirrors.sohu.com` 中任意一个 |

第一次运行会自动：换国内 apt 源（原文件备份，已配过镜像源的不动）→ 装编译依赖 → 下载源码 → 编译 → 装服务。

### 支持的系统

只覆盖 Debian 系，因为它们的包名、目录约定、apt 源格式一致，一份代码就能跑：

| 系统 | 状态 |
|---|---|
| Debian 13 (trixie) | 主要验证环境 |
| Debian 12 (bookworm) | 支持；版本更低只提示不阻止 |
| Ubuntu 20.04 / 22.04 / 24.04 | 支持。apt 源可能是新格式 `ubuntu.sources`，也可能是旧的 `sources.list`，脚本自动识别 |
| Ubuntu 衍生版（Mint、Pop!_OS 等） | 按 Ubuntu 处理（`ID_LIKE` 里带 ubuntu） |
| CentOS / Rocky / Alma / 麒麟 / openEuler | 拒绝运行，说明原因后退出 |
| Arch / Alpine / openSUSE | 拒绝运行，同上 |

其他发行版不是「暂时未测」，而是套用现有流程会装出半成品：

- RHEL 系：编译依赖名为 `pcre2-devel` / `zlib-devel` / `openssl-devel`，而非 `libpcre2-dev` / `zlib1g-dev` / `libssl-dev`；且默认启用 SELinux，装在 `/home` 或 `/root` 下会被拒绝访问，需要额外编写 SELinux 策略（使用 `NGINX_BASE=/data/nginx` 这类路径可以规避）
- Arch / openSUSE：包管理器为 pacman / zypper，包名与 Debian 完全不同
- Alpine：使用 musl libc，编译参数与 glibc 系统不通用

脚本在动手之前就打印当前系统、支持范围、差异原因，然后退出，不会装到一半再炸：

```
  ✗ 不支持的操作系统：CentOS Stream 9

    支持范围   Debian 12/13、Ubuntu 20.04 及以上
    当前系统   RHEL 系（CentOS / Rocky / Alma / 麒麟 / openEuler）
    差异说明   编译依赖的包名是 pcre2-devel / zlib-devel / openssl-devel，不是 libpcre2-dev；
               RHEL 系默认开 SELinux，装到 /home 或 /root 下会被拒绝访问，需要额外写策略
               （用 NGINX_BASE=/data/nginx 这类路径可以少踩很多）
```

确实想在别的系统上试：

```bash
FORCE_OS=1 bash install_nginx.sh install
```

这只是跳过检查，依赖包名、SELinux 策略、启动脚本仍需自行处理。

`status`、`doctor`、`uninstall` 不受这道检查限制。用 `FORCE_OS=1` 安装的机器仍需能查询状态、能卸载干净。

---

## 运行方式

### 1. 在线一键运行（推荐）

```bash
bash <(curl -fsSL https://gh-proxy.org/https://github.com/3651809/nginx-tool/blob/main/install_nginx.sh)
```

只检查语法、不执行：

```bash
bash -n <(curl -fsSL https://gh-proxy.org/https://github.com/3651809/nginx-tool/blob/main/install_nginx.sh)
```

> 不要用 `curl ... | bash`。管道会把脚本本身喂给 stdin，交互菜单里的输入就读不到了。

上面地址不通时换下面任意一条：

```bash
# jsDelivr，要用 fastly. 前缀，cdn. 前缀国内不通；@main 最长缓存 12 小时
bash <(curl -fsSL https://fastly.jsdelivr.net/gh/3651809/nginx-tool@main/install_nginx.sh)

# 源码包，不经过任何 CDN
cd /tmp && rm -rf nginx-tool-main && curl -fsSL https://codeload.github.com/3651809/nginx-tool/tar.gz/main | tar xz && bash nginx-tool-main/install_nginx.sh
```

### 2. 下载后运行

```bash
git clone https://github.com/3651809/nginx-tool.git
cd nginx-tool
bash install_nginx.sh
```

> Windows 上编辑过这个文件会变成 CRLF，脚本会检测到并自动转成 LF 后重新执行。

### 3. 命令行直连（自动化 / 无终端）

```bash
bash install_nginx.sh install     # 安装或升级
bash install_nginx.sh repair      # 修复
bash install_nginx.sh doctor      # 体检
bash install_nginx.sh status      # 运行状态
bash install_nginx.sh uninstall   # 卸载
bash install_nginx.sh help        # 帮助
```

---

## 交互菜单

![nginx-tool 交互菜单：SSH 登录后执行 bash install_nginx.sh](docs/menu.svg)

SSH 登录后执行 `bash install_nginx.sh` 即进入上述界面：顶部显示版本、运行状态、当前通道和镜像源，中部为全部操作项，当前选中项为黑字青底。

方向键移动，回车确认，`q` 返回；也可直接按数字（菜单超过 9 项时连按两位选择第 10 项之后的操作）。

菜单中的所有操作均可通过命令行直接调用，适用于脚本、crontab、CI 场景。

<details>
<summary>文字版（图片无法加载时查看）</summary>

```
  ▎ nginx 1.30.7  ·  管理控制台
  ──────────────────────────────────────────────────────────
    ●  运行中  pid 4242  ·  /home/nginx  ·  通道 stable · 源 自动测速

  ╭───────────────────────────────────────────────────────╮
  │  安装 / 更新 · 查最新版 · 编译 · 生产基线 · 开机自启  │
  │  版本通道 · stable / mainline / 锁定具体版本          │
  │  镜像源 · 自动测速 / 指定 / 自定义                    │
  │  修复 · 重建配置、权限、服务                          │
  │  体检 · 只读检查，不改动任何东西                      │
  │  运行状态 · 版本、进程、端口监听                      │
  │  证书管理 · 申请 · 续签 · 到期查看                    │
  │  查看日志 · access / error                            │
  │  重载 / 重启 · 改完配置用重载                         │
  │  回滚 · 切回之前备份的二进制                          │
  │  备份配置 · 打包 conf 目录                            │
  │  外网访问排查 · 端口、防火墙、公网 IP                 │
  │  卸载 · 停服务，清掉本脚本装的全部内容                │
  │  退出                                                 │
  ╰──────────────────────────── ↑↓ 移动   ↵ 确认   q 退出 ╯
```

</details>

---

## 安装位置

默认 `/home/nginx`，首次安装时询问一次，直接回车采用默认值：

```
  ▎ 安装路径
    nginx 会装在这个目录下（二进制、配置、日志、证书都在里面）
    以后更新/卸载会自动找回这个位置，不用记住

  直接回车使用默认值

    安装路径 [/home/nginx]: /data/nginx
  ✓  安装路径 /data/nginx
```

装了非默认路径也不需要记忆。路径写入 `/etc/nginx-tool.conf`，systemd 单元的
`ExecStart` 中也有绝对路径，下次 `install` / `repair` / `doctor` / `uninstall`
会自动找回。脚本放在任意目录下执行均可。

默认路径下的布局：

| 内容 | 路径 |
|---|---|
| 编译与运行文件 | `<安装路径>/install` |
| 主配置 | `<安装路径>/conf/nginx.conf` |
| 站点配置 | `<安装路径>/conf/conf.d/*.conf` |
| 日志 | `<安装路径>/logs/{access,error}.log` |
| 证书 | `<安装路径>/cert/<域名>/` |
| 配置备份 | `<安装路径>/backup/<时间戳>/`（保留最近 10 份） |
| 旧二进制 | `<安装路径>/backup/nginx-<版本>.bin`（升级时自动留） |
| 工具设置 | `<安装路径>/tool.conf`（版本通道 / 镜像源） |
| 证书工具 | `<安装路径>/acme` |
| systemd 单元 | `/etc/systemd/system/nginx.service` |
| 日志切割 | `/etc/logrotate.d/nginx-custom` |
| 内核参数 | `/etc/sysctl.d/99-nginx.conf` |
| 句柄上限 | `/etc/security/limits.d/nginx.conf` |
| 路径记录 | `/etc/nginx-tool.conf` |

站点配置位于 `conf.d/*.conf`，升级脚本不会覆盖。如需修改 `nginx.conf` 本身，使用 `FORCE_CONF=1` 显式覆盖，覆盖前自动备份。

### 路径规则

1. **必须是绝对路径，至少二级**（`/data/nginx` 通过，`/home`、`/data` 拒绝）。
   卸载会对安装目录执行 `rm -rf`，一级目录风险过高。
   中文输入法处于全角标点模式时，`／` `～` `．` 会自动转换为半角。
2. **不能含空格、引号、`|` `&` `$` `` ` `` `;` 反斜杠**。
   配置生成使用 `sed` 将路径写入模板，`&` 在 `sed` 中表示整个匹配内容，
   会把路径静默替换为其他内容，比直接报错更难排查。
3. **只能有一个安装**。用 `NGINX_BASE` 指定的路径与已安装路径不一致时，
   脚本直接报错退出，不会产生第二套安装（两套会争用 80 端口，后装的一套无法启动）：

```
  ✗ 安装路径不一致，已停止

    已安装（systemd）  /home/nginx
    指定（NGINX_BASE）  /opt/nginx

  想装到新路径：先 bash install_nginx.sh uninstall 卸掉现有的一套
```

---

## 环境变量

| 变量 | 作用 |
|---|---|
| `NGINX_BASE=/data/nginx` | 安装路径。首次安装时交互询问，回车使用 `/home/nginx`；安装后自动记录。自动化场景用此变量显式指定 |
| `NGINX_CHANNEL=stable` | `install` 的目标版本通道：`stable`（默认，跟随官方稳定版）/ `mainline`（主线版）/ 具体版本号如 `1.30.7` |
| `NGINX_MIRROR=auto` | 源码镜像源：`auto`（默认，测速择优）/ 具体镜像地址 |
| `BUNDLED_OPENSSL=1` | 源码编译 OpenSSL 1.1.1w，不使用系统 OpenSSL 3.x |
| `FORCE_REBUILD=1` | `install` 时强制重新编译（版本相同也重编） |
| `FORCE_CONF=1` | `install` / `repair` 时覆盖已有 `nginx.conf` |
| `FORCE_YES=1` | `uninstall` 时跳过确认，直接删除 |
| `FORCE_OS=1` | 跳过发行版检查，在未支持的发行版上强行运行（需自行承担后果） |

环境变量优先级高于菜单中保存的 `tool.conf`。

```bash
FORCE_REBUILD=1 bash install_nginx.sh install
FORCE_YES=1 bash install_nginx.sh uninstall
```

---

## 版本通道

菜单 → 版本通道，选择一次即记录，写入 `<安装路径>/tool.conf`（默认 `/home/nginx/tool.conf`）：

| 选项 | 行为 |
|---|---|
| `stable` | 每次 `install` 查询官方稳定版，有补丁即升级（生产推荐） |
| `mainline` | 每次 `install` 查询官方主线版，优先获得新特性 |
| 锁定版本 | 固定编译指定版本号，不再自动跟随 |
| 查看最新 | 只查询不安装，显示两个通道的当前版本与已安装版本 |

命令行临时覆盖：

```bash
NGINX_CHANNEL=mainline bash install_nginx.sh install
NGINX_CHANNEL=1.30.7 bash install_nginx.sh install
```

`mainline` 主线版变更比 `stable` 频繁，生产环境建议留在 `stable`。

---

## 镜像源

菜单 → 镜像源：

| 选项 | 行为 |
|---|---|
| 自动测速 | 每次 `install` 对各源发送 HEAD 请求测量延迟，最快的优先使用，其余依次作为后备（推荐） |
| 华为云 / 搜狐 / 官方 | 指定主源，其余仍作为后备 |
| 自定义 | 填写自建镜像地址（内网镜像、私有仓库），其余仍作为后备 |
| 测速 | 立即测试一轮，查看各源当前延迟 |

内置三个源（2026-11 实测均可下载）：

```
https://mirrors.huaweicloud.com/nginx
https://mirrors.sohu.com/nginx
https://nginx.org/download
```

腾讯云、阿里云、清华、中科大未提供 nginx 目录，未纳入。下载前使用 `curl -I` 预检，不可达的源直接跳过，避免在失效源上等待超时；下载完成后校验 tar 包，防止镜像返回 HTML 错误页。

---

## 升级

菜单 → 安装 / 更新，或直接：

```bash
bash install_nginx.sh install
```

流程：查询官方版本 → 与已安装版本比对 → 选择下载源 → 打印该版本 CHANGES → 下载、编译、替换二进制 → 重启服务 → 清理源码目录。

- 版本相同则跳过编译，仅重建配置，数秒完成
- 版本不同时先打印官方 `CHANGES-<x.y>` 中该版本的条目，确认变更内容后再继续
- 编译期间服务不中断（旧二进制改名腾出位置，进程继续运行旧 inode），仅在最后 `restart` 时切换
- 替换二进制后必须 `restart` 而非 `reload`：`reload` 只让 master 重读配置，工作进程仍运行旧二进制，版本不会变化
- 新二进制版本校验失败会自动回滚；`restart` 失败时打印回滚命令，旧二进制备份在 `<安装路径>/backup/nginx-<旧版本>.bin`

### 回滚

菜单 → 回滚，列出 `backup/` 下的全部旧二进制，选中确认后执行：

1. 将当前二进制另存一份（回滚后仍可再切回）
2. 替换为所选二进制
3. `restart` 并校验版本

只替换二进制，配置不变。若配置文件本身不兼容旧版本，需另外从 `backup/<时间戳>/` 恢复。

指定版本或切换主线版：

```bash
NGINX_CHANNEL=mainline bash install_nginx.sh install   # 升到最新主线版
NGINX_CHANNEL=1.30.7 bash install_nginx.sh install     # 锁定具体版本
```

体检（`doctor`）里的「版本」一节会联网比对官方稳定版，落后会提示升级。网络不通时跳过比对，不影响其它检查。

---

## 证书

菜单 → 证书管理 → 申请证书，共五步：

1. 填写域名（`example.com` 或 `api.example.com`，与浏览器地址栏中的域名一致）
2. 选择范围：仅当前域名 / 包含全部子域名
3. 选择验证方式：HTTP（推荐）或 DNS
4. HTTP 方式准备验证目录；DNS 方式选择服务商并填写 API key
5. 签发并安装到 `<安装路径>/cert/<域名>/`

**泛域名按根域名签发**：填写 `api.example.com` 并选择「包含全部子域名」时，签发的是 `example.com` + `*.example.com`，而非 `*.api.example.com`。后者只覆盖三级域名。

nginx 配置中的引用方式（路径固定，续签后自动生效，无需修改）：

```nginx
ssl_certificate     /home/nginx/cert/example.com/fullchain.pem;
ssl_certificate_key /home/nginx/cert/example.com/privkey.pem;
```

以上为默认路径写法。安装在其他位置时替换为 `<安装路径>/cert/...`，
证书目录由脚本生成配置时自动写入，无需手动修改。

续签：acme.sh 每天 03:00 检查，到期前自动续期，完成后自动执行 `systemctl reload nginx`。

---

## 常用操作

```bash
# 改完配置先测再重载（路径按实际安装位置，默认 /home/nginx）
/home/nginx/install/sbin/nginx -t && systemctl reload nginx

# 看日志
tail -f /home/nginx/logs/error.log

# 体检
bash install_nginx.sh doctor

# 服务起不来：先看诊断输出
systemctl status nginx
journalctl -u nginx -n 50
```

`reload` 依赖 `<安装路径>/run/nginx.pid`。pid 文件缺失时 `reload` 必然失败，执行「修复」重建即可。

---

## 故障排查

| 现象 | 处理 |
|---|---|
| 外网无法访问、本机可访问 | 云厂商安全组未放行 80/443，执行「外网访问排查」逐层定位 |
| `nginx: [emerg] bind() to 0.0.0.0:80 failed` | 80 端口被其他进程占用，用 `ss -lntp \| grep :80` 确认占用者 |
| `reload` 失败 | pid 文件缺失或路径不一致，执行「修复」 |
| 配置语法错误 | `nginx -t` 会给出具体行号，修改后重新 reload |
| 编译卡住 / 内存不足 | 增加 swap，或设置 `BUNDLED_OPENSSL=0` 使用系统 OpenSSL |
| 提示「不支持的操作系统」 | 脚本仅覆盖 Debian / Ubuntu，差异说明中列出了原因。确需尝试时使用 `FORCE_OS=1` |
| 证书签发失败 | 日志末尾包含原因；HTTP 验证需确认域名已解析且 80 端口可达，否则改用 DNS |

---

## 卸载

菜单 → 卸载，或执行 `bash install_nginx.sh uninstall`。

清除内容：整个安装目录（默认 `/home/nginx`，安装在其他位置则清除对应目录）、`/etc/nginx-tool.conf` 中的路径记录、systemd 单元、日志切割 / 内核参数 / 句柄上限配置、acme.sh 定时任务、`nginx` 系统用户。

不修改：apt 安装的软件包、其他程序、系统防火墙规则。

删除前将 `conf` / `cert` / `backup` 打包到 `/root/nginx-uninstall-<时间戳>.tar.gz`（权限 600，含私钥）。恢复时解压回原安装目录并重新安装。

删除目录前核对路径：空值、`/`、一级目录（`/home`、`/data` 等）、以及目录内没有 nginx 二进制的情况，均会拦截并要求二次确认。

---

## 实现说明

- 仅使用 bash 与常见系统命令，不依赖 Python / Node
- 所有改动均在上面那张路径表内，不修改 `/usr/local`，不安装第三方 apt 源
- 编译参数见脚本 `build_nginx()`，要加模块直接改那个数组
