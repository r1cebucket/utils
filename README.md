# locate 脚本

检测 YouTube（Google）与 Instagram + Meta 法律页的地区归属，对比本地 DNS 与 DoH 直连两条通道。

## 源码结构

`src/locate/` 下按模块拆分，由 `build.sh` 按固定顺序原样拼接生成 `scripts/google-locate.sh` 和 `scripts/meta-locate.sh`：

- `common.sh`：环境变量、JSON 转义、输出辅助
- `network.sh`：curl/wget 传输、协议族探测、DNS/DoH 解析、请求限速、临时 hosts 覆盖
- `probes/common.sh`：结果隔离、DNS 判定、退出信息与结论聚合
- `probes/youtube.sh`、`probes/instagram.sh`、`probes/meta_legal.sh`：平台探针
- `runner.sh`：协议族与通道调度
- `google.sh`、`meta.sh`：入口（CLI 参数、usage、各平台展示逻辑）

生成的脚本为独立单文件，可直接拷贝或管道执行，头部带自动生成警告；请勿直接编辑产物。

## 依赖

- **Bash 4.0 及以上**：脚本使用关联数组、`mapfile`、`${var,,}`、`printf -v` 等 Bash 4 特性；macOS 自带的 Bash 3.2 不支持。
- **运行**：`curl` 或 `wget` 之一（自动选择，优先 curl）；`dig` / `nslookup` / `getent` 之一用于本地解析；可选 `ip`（iproute2）辅助公网协议族探测；另需 `awk`、`sed`、`grep`、`date`、`mktemp`、`sleep`。
- **构建 / 核对**：`bash`、`mktemp`、`cmp`、`stat`（GNU coreutils 的 `stat -c %a`）；语法自检使用 `bash -n`。
- **测试**：除上述运行依赖外，完整测试需同时安装 `curl` 与 GNU `wget`（覆盖 wget/hosts 分支以及 busybox wget 差异），以及 `dig` / `nslookup` / `getent`、`ip`；调试时可用 `YT_FORCE_WGET=1` 强制 wget 分支、`LOCATE_FAMILY_OVERRIDE="4 6"` 固定双栈检测结果。

## 构建与测试

```bash
bash build.sh          # 生成两份 0644 产物，并做语法自检
bash build.sh --check  # 仅核对产物内容和权限，不写回
bash tests/locate-test.sh
```

`build.sh` 只接受无参数或 `--check`，其它参数会报错并以状态 2 退出；生成时若产物目录 `scripts/` 不存在会自动创建。

## 运行方式

产物权限固定为 `0644`（无执行位），必须用 `bash` 启动，不能直接 `./scripts/*.sh` 执行：

```bash
bash scripts/google-locate.sh -h
bash scripts/meta-locate.sh -h
bash scripts/google-locate.sh -j
# 管道执行同样适用
curl -fsSL <脚本地址> | bash -s -- -j
```

产物不依赖 `src/locate/`，但运行时需要上述运行依赖。

## curl 原生 DoH 与手动回退

直连通道默认开启（`-N` 关闭，`-D <url>` 指定自定义 DoH 端点），curl 模式下分两步：

1. **curl 原生 DoH**：优先使用 `curl --doh-url <DoH 端点>`，按端点列表依次尝试（`-D` 指定的端点排在最前；仅未指定 `-D` 时才自动重试备选端点）。注意 `--doh-url` 的 DoH 查询与后续 HTTP 请求是两条独立连接，DoH JSON 为空也不会禁用这条路径；只有 `--doh-url` 本身失败才进入回退。结果中的 `doh` 字段记录实际使用的端点。
2. **手动 DoH + `--resolve` 回退**：通过 DoH 的 JSON API（IPv4：`https://1.1.1.1/dns-query`、`https://dns.google/resolve`；IPv6：`https://[2606:4700:4700::1111]/dns-query`、`https://[2001:4860:4860::8888]/dns-query`，另保留 v4 端点供 NAT64 兜底）手工取答，按当前 IP_VER 选出首个同协议族 IP，再用 `curl --resolve host:443:<ip>`（IPv6 字面量加方括号）固定解析结果发起请求；此时 `doh` 显示为 `manual-doh → <ip>`。该路径绝不退回本地 DNS。

wget 没有 `--doh-url`，其直连通道需使用手工 DoH 结果并临时改写 `HOSTS_FILE` 固定解析；该副作用默认禁止，须显式 `-H` 才启用，见下节。

## wget 与 hosts 副作用

wget 模式下，DoH 直连通道默认**跳过**，在任何 DoH 查询或 hosts 修改之前即停止，避免改动 `HOSTS_FILE`（默认 `/etc/hosts`）；本地解析通道不受影响。只有显式传入 `-H`（大写、不带参数值）才 opt-in 临时覆盖流程：先经 DoH 取得官方 IP，临时改写 `HOSTS_FILE` 固定解析，每次请求后立即从备份恢复并删除备份，退出时也会兜底恢复；若不可写则跳过该通道。curl 模式使用 `--doh-url` / `--resolve`，完全不改动 hosts，`-H` 对其无任何影响。
