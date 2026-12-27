# AIO MCP 公开发布文案

## GitHub Release（v0.1.0）

### 标题

v0.1.0 — 本地 MCP 网关首个公开版本

### 正文

一个本地 MCP 网关：把 11 个 MCP 服务器、137 个工具收进一个 Unix socket。

**核心能力**

- 一个入口：IDE 只连本地 socket，不在客户端里存令牌
- 授权一次：OAuth 2.1 + PKCE 在网关完成，令牌进 macOS 钥匙串
- 每上游排队：直通 / 串行 / 限流，优先级 1–5
- 故障隔离：单个上游挂掉只标红，其它照常
- 原生界面：SwiftUI + macOS 27 液态玻璃，launchd 后台常驻

**安装**

```sh
git clone https://github.com/zot2233/aio-mcp-server.git
cd aio-mcp-server
python3 -m venv .venv && .venv/bin/pip install -e .
mkdir -p ~/.config/aisandbox/aio-mcp
cp upstreams.json process_tools.json ~/.config/aisandbox/aio-mcp/
./deploy.sh
```

GUI：`./build_gui.sh && open build/AIOMCPManager.app`

**宣传片**

- `aio-mcp-promo-30s-4k.mp4`：2160×3840，30 fps，29.97 s，H.264，字幕烧录
- `aio-mcp-promo-30s-lite.mp4`：1080×1920，1.7 MB，适合社交平台预览

**口径说明**

- 默认配置暴露 131 个工具（89 上游 + 39 进程 + 3 原生）
- 本机示例启用 11 个上游时为 137 个工具
- 只支持 macOS 27+；Python 3.11+

## 小红书

### 标题（三选一）

1. 每个 IDE 都要单独授权 MCP？我把它做成了一个网关
2. MCP 太多管不过来？授权一次，所有 IDE 通用
3. 137 个 AI 工具一个入口，MCP 授权只做一次

### 正文

之前每换一个 IDE，就要把 MCP 重新配一遍、重新授权一遍，key 散在各处，一个服务挂了整条链都卡。

后来我把 11 个 MCP 服务器收进一个本地网关：

· IDE 只连一个本地 socket，不用令牌
· 授权只在网关做一次，所有客户端通用；令牌存 macOS 钥匙串，代码只拿引用，换 key 不用重启
· 137 个工具合并成一份清单，重名自动加前缀
· 每个上游单独排队：串行／并发上限／优先级
· 一个上游挂了只标红，其它照常跑

Mac 原生玻璃界面，服务器在 launchd 里跑，关掉面板也不影响。

源码地址在评论区（MIT-NC 非商业许可，另附 No Claude 限制）。

### 话题

`#MCP` `#AI编程` `#Cursor` `#Trae` `#效率工具` `#macOS` `#源码可见`

## 短帖（X / 即刻）

AIO MCP v0.1.0 源码可见（MIT-NC 非商业许可，另附 No Claude 限制）：一个本地 MCP 网关，把 11 个 MCP 服务器、137 个工具收进一个 Unix socket。授权只在网关做一次，令牌进钥匙串；每个上游独立排队，挂了只标红。

macOS 27 + SwiftUI，MIT-NC（仅限非商业用途，另附禁止 Claude 条款；带额外限制，非 SPDX/OSI 标准许可）。30 秒宣传片在 Release 里。

https://github.com/zot2233/aio-mcp-server
