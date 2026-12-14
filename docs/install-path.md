# 安装路径可配置（2026-12-11）

## 要解决的问题

原来 `BASE=/home/nginx` 写死在脚本第 40 行。用户希望首次安装能自选路径，
不要把安装位置固定在 `/home`。

直接把它改成可配置会引出一个新问题：**每次运行要操作哪一份安装？**
用户不会记得上次装在哪，而找错位置的后果很重 ——
漏装一套会和现有的一套抢 80 端口（后装的永远起不来），卸错一套则不可逆。

## 路径判定顺序

`resolve_base()` 按下列顺序判定，先到先用：

| 顺序 | 来源 | 说明 |
|---|---|---|
| 1 | 环境变量 `NGINX_BASE` | 自动化场景显式指定 |
| 2 | `/etc/nginx-tool.conf` | 安装时写入的固定位置，与 `BASE` 无关 |
| 3 | systemd 单元的 `ExecStart=` | 指向实际运行的二进制，最能反映实情 |
| 4 | 都没有 | 视为未安装，交给首次安装流程去问 |

`/etc/nginx-tool.conf` 是刻意放在 `BASE` 之外的：`tool.conf` 在 `$BASE` 下面，
如果路径也记在那里，就变成「要知道路径才能读路径」的循环。两者分工：

- `/etc/nginx-tool.conf` —— 只记 `BASE`，路径无关的固定位置
- `$BASE/tool.conf` —— 记版本通道 / 镜像源（原有机制，未改动）

systemd 反查是最可靠的一环：`ExecStart=$BASE/install/sbin/nginx`，
向上退三级得到 `$BASE`。手动改过路径、迁移过机器都能认出来。

## 不一致时直接报错

`base_conflict()` 负责这件事。已有的两处来源互相矛盾时**不猜测**，打印两边的值和
解决办法后 `exit 1`：

```
  ✗ 安装路径不一致，已停止

    已安装（systemd）  /home/nginx
    指定（NGINX_BASE）  /opt/nginx

    本机只能有一个 nginx 安装。两套同时存在会抢 80 端口，
    后装的永远起不来，而且报错很久以后才暴露。

    想装到新路径：先 bash install_nginx.sh uninstall 卸掉现有的一套
    想继续用现有的：去掉 NGINX_BASE，或把它改成 /home/nginx
```

覆盖的三种冲突：`NGINX_BASE` ↔ systemd、`NGINX_BASE` ↔ 记录、记录 ↔ systemd。

## 首次安装的交互

只在 `BASE_INSTALLED=0`（没有二进制）时触发 `ask_install_path()`。

- 提示默认值，直接回车就用它
- 非交互环境（`! -t 0`，管道 / CI）跳过提问，用 `NGINX_BASE` 或默认值
- 目录已存在且非空时要求输入 `yes` 确认，避免覆盖别人的目录
- 校验失败不退出，而是重新询问 —— 输错了不该让整个安装流程从头来

校验项（`base_chars_ok` / `base_is_too_shallow` / `base_writable`）：

| 规则 | 原因 |
|---|---|
| 必须绝对路径 | 相对路径在 systemd 单元里没有意义 |
| 至少二级（`/data/nginx` 可以，`/home` 不行） | 卸载会 `rm -rf` 安装目录 |
| 不含空格、引号、`|` `&` `$` `` ` `` `;` 反斜杠 | 配置生成用 `sed` 写路径，`&` 表示「整个匹配内容」，会静默替换 |
| 父目录可写 | 提前发现权限问题，别装到一半才失败 |

## 改动清单

| 位置 | 改动 |
|---|---|
| 头部 | `BASE` 及各子目录从常量改为空值占位，由 `resolve_base()` → `set_dirs()` 填充 |
| `trim()` 之后 | 新增 10 个函数：路径解析、校验、交互、记录读写 |
| `main()` | `resolve_base` 插到 `load_tool_conf` 之前（后者依赖 `BASE`） |
| `do_install()` | 开头调 `resolve_base`；未安装时询问路径；孤儿目录要求确认 |
| `setup_dirs()` | 建完目录立刻 `write_path_conf`，两个动作绑定 |
| `do_uninstall()` | 加严路径保护；删除后清 `/etc/nginx-tool.conf` |
| `usage()` | 补 `NGINX_BASE` 说明 |
| RHEL 差异提示 | 「装到 `/home/nginx` 会被 SELinux 拒绝」改成「装在 `/home` 或 `/root` 下」，并提示可用 `NGINX_BASE=/data/nginx` 绕开 |

未改动：编译、配置模板、证书、日志、systemd 生成、菜单 —— 全部只引用 `$BASE`，自动跟随。

## 卸载时的四道保护

`rm -rf "$BASE"` 的风险因路径可配置而上升，删除前依次检查：

1. `BASE` 为空 → 拒绝
2. `BASE` 是 `/` 或一级目录 → 拒绝
3. 目录里没有 nginx 二进制 → 要求输入 `delete` 二次确认
4. `conf/nginx.conf` 里没有 `managed-by` 标记 → 要求输入 `delete`

第 3 条是新增的。第 4 条是原有的。

## 验证记录

本机没有 Debian/Ubuntu，**未做真实安装验证**。已完成的静态与逻辑验证：

- `bash -n` 通过
- `set_dirs()` 在默认 `BASE` 下派生的 13 个路径与原定义逐条一致
- 单元测试：字符校验（10 个用例）、层级判断（11 个用例）、systemd 反查（5 种写法）
- 场景模拟：全新机器 / 记录+unit 都在 / 只有 unit / 只有记录 / 三种冲突 / 非法路径 / 连续调用不残留状态
- 交互模拟：回车默认、自定义路径、非法输入重问、已存在目录确认、末尾斜杠、一级目录拒绝
- 端到端：模拟首次安装 → 变量清空后靠记录找回 → 删记录靠 unit 找回 → 删 unit 靠记录兜底

模拟过程中发现并修复了两个真实缺陷：

1. **`base_is_too_shallow` 判断方向写反** —— `/home/nginx` 被判为「太浅」拒绝，
   `/home` 反而放行。这个函数是 `rm -rf` 前的防线，写反等于没有保护。
   靠单元测试发现。
2. **`resolve_base` 未重置状态** —— 连续调用时上一次的 `BASE_ORPHAN` /
   `BASE_INSTALLED` 会残留。靠场景 8 发现。

## 已知限制

| 场景 | 行为 |
|---|---|
| 手动删除 `/etc/nginx-tool.conf` | 仍有 systemd 反查，不受影响 |
| 手动改 unit 的 `ExecStart` 指向别处 | 按 unit 走（这是实情，符合预期） |
| 同时删掉 unit 和记录，目录还在 | 会当作全新安装。`do_install` 检测到孤儿目录（`BASE_ORPHAN=1`）会要求确认 |
| 整个目录拷到另一台机器 | 新机器无 unit 无记录，视为全新安装。属于用户主动行为，不拦 |

## 需要真机验证的

- 在 Debian 12 / Ubuntu 22.04 上跑一遍完整的 `install` → 改路径重装 → `uninstall`
- 确认 `systemctl` 能识别新路径的单元（`ExecStart` 是绝对路径，理论上没问题）
- 非默认路径下 `systemctl reload nginx` 能正常找到 pid 文件
