# DotaGankSense (macOS Apple Silicon)

面向 **macOS（Apple Silicon M1–M5）** 的 Dota 2 实时局势分析与 Gank / 收线风险预警工具。采用 **Swift + C++20** 原生架构（零第三方依赖），通过 **GSI + ScreenCaptureKit 小地图识别 + 本地 Codex CLI** 协同工作，**不涉及任何内存读写或进程注入**。

---

## 目录

1. [系统架构与模块说明](#1-系统架构与模块说明)
2. [在新电脑（如 M5 Mac）上从零安装](#2-在新电脑如-m5-mac上从零安装)
3. [对接本地订阅的 Codex CLI](#3-对接本地订阅的-codex-cli)
4. [离线测试与联调（无需先装 Dota 2）](#4-离线测试与联调无需先装-dota-2)
5. [接入真实 Dota 2 对局与校准步骤](#5-接入真实-dota-2-对局与校准步骤)
6. [日常调试与常见问题排查](#6-日常调试与常见问题排查)
7. [当前未校准项与局限说明](#7-当前未校准项与局限说明)

---

## 1. 系统架构与模块说明

```text
Dota 2 客户端 (无边框窗口)
   ├── [本地 HTTP POST] ──▶ GSIServer.swift (时间轴、暂停、昼夜、自身血蓝/BKB/TP/逃生装)
   └── [小地图 ROI 画面] ──▶ MinimapCapture.swift (ScreenCaptureKit, 2~5 FPS)
                                    │
                                    ▼
                        GankCoreCpp (C++20 核心)
                        ├── minimap_tracker.cpp (Masked NCC 头像匹配、消失计时、区域划分)
                        └── risk_engine.cpp     (毫秒级 Gank/收线风险评分 + AI 触发迟滞)
                                    │
                   ┌────────────────┴────────────────┐
                   ▼                                 ▼
         OverlayHUD.swift                  CodexAdvisor.swift (事件驱动)
     (透明穿透悬浮窗 + 中文语音)          (codex exec --ephemeral --output-schema)
```

### 目录结构
- `Package.swift`：Swift Package Manager 配置（macOS 14+，C++20）。
- `Sources/GankCoreCpp/`：
  - `include/gank_core.h`：暴露给 Swift 的纯 C ABI 头文件。
  - `src/minimap_tracker.cpp`：小地图 RGBA 掩码归一化互相关（Masked NCC）模板匹配、速度平滑、暂停冻结计时和地图区域分类。
  - `src/risk_engine.cpp`：综合消失时长、最后露头点距离、进迷雾前移动方向、带线深度、昼夜状态、自身血量与保命装计算 `gank_risk_score` 与 `farm_risk_score`。
  - `src/c_api.cpp`：C ABI 实现与输入边界校验。
- `Sources/DotaGankSense/`：
  - `Config.swift`：集中配置与 `codex` 可执行文件自动发现逻辑。
  - `GankBridge.swift`：C++ 引擎的 Swift RAII 封装。
  - `GSIServer.swift`：原生 `Network.framework` 本地 HTTP 服务与 Dota 2 `.cfg` 生成器。
  - `MinimapCapture.swift`：原生 `ScreenCaptureKit` 屏幕区域采集与 PNG 模板加载。
  - `CodexAdvisor.swift`：非交互式调用本地 `codex exec` 并校验 JSON Schema 输出。
  - `OverlayHUD.swift`：支持独立可拖动旁栏窗口（默认 `hudWindowMode: "standalone"`，放在 Dota 2 窗口旁边或副屏不挡视野）或透明悬浮面板（`"overlay"`），另配直接贴合 `minimapROI` 的小地图透明残影叠层与中文语音播报。
  - `SimulationMode.swift`：离线合成小地图帧仿真与 Codex 联调模式。
  - `DotaGankSenseApp.swift`：CLI 入口与实时调度器。
- `Tests/DotaGankSenseTests/GankCoreTests.swift`：核心引擎 XCTest 单元测试。
- `config.example.json`：配置模板。
- `gamestate_integration_ganksense.example.cfg`：Dota 2 GSI 配置模板。

---

## 2. 在新电脑（如 M5 Mac）上从零安装

### 前置环境
- **系统**：macOS 14.0 及以上（Apple Silicon M1 / M2 / M3 / M4 / M5）。
- **编译与运行（`swift build`、`--simulate`、`--eval`、`--run`）**：仅需独立 **Xcode Command Line Tools**（自带 Swift 6 与 Apple Clang C++20）即可：
  ```bash
  xcode-select --install
  swift --version
  clang++ --version
  ```
- **运行 XCTest 单元测试（`swift test`）**：`XCTest` 框架仅随完整 **Xcode** 提供，独立 Command Line Tools 下运行 `swift test` 会报 `no such module 'XCTest'`（不影响构建产物与 `--simulate`/`--eval`/`--run` 运行）。如需跑 `swift test`，请安装完整 Xcode 并切换开发者目录：
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  xcode-select -p
  swift test
  ```
- **Node.js（用于安装 Codex CLI）**：推荐使用 `nvm` 或 Homebrew 安装 Node.js 20/22+。

### 拉取并编译项目
```bash
git clone https://github.com/UserDbx-statck/D2.git
cd D2
swift build
```

如需构建发布版（运行更快，推荐实战使用）：
```bash
swift build -c release
```
构建产物位于：
- Debug：`.build/debug/DotaGankSense`
- Release：`.build/release/DotaGankSense`

> 如果你在受限沙盒环境下执行 `swift build` 遇到 `sandbox-exec: sandbox_apply: Operation not permitted`，改用 `swift build --disable-sandbox` 和 `swift test --disable-sandbox` 即可。

---

## 3. 对接本地订阅的 Codex CLI

本工具不直接管理 API Key，而是复用你在新电脑上已经登录订阅的 **Codex CLI**。

### 第一步：在 M5 电脑上安装并登录 Codex CLI
```bash
npm install -g @openai/codex
codex --version
codex login
```
按终端提示完成你的 OpenAI / ChatGPT 订阅账号登录，然后验证 CLI 可正常非交互运行：
```bash
codex exec --skip-git-repo-check --ephemeral -s read-only "只回复一个字：好"
```

### 第二步：确认路径发现方式
`DotaGankSense` 默认会自动搜索以下路径中的 `codex` 可执行文件：
1. `config.json` 中显式填写的 `codexExecutable`
2. 当前环境变量 `PATH`
3. `/opt/homebrew/bin/codex`、`/usr/local/bin/codex`、`~/.local/bin/codex`、`~/.npm-global/bin/codex`
4. `~/.nvm/versions/node/*/bin/codex`（按版本号倒序优先最新）

如果你的 `codex` 装在其他自定义目录（例如 Volta / fnm / pnpm），执行 `which codex` 复制完整路径，填入 `config.json` 的 `"codexExecutable"` 字段即可。

### 第三步：调用机制与关键参数
当 C++ 风险引擎判定局势进入高危（`HIGH` / `CRITICAL`）且超过冷却时间（默认 `14s`）时，`CodexAdvisor.swift` 会以子进程异步调用：
```bash
codex exec \
  --skip-git-repo-check \
  --ephemeral \
  -s read-only \
  --color never \
  --output-schema <临时 JSON Schema 文件> \
  -o <临时输出 JSON 文件> \
  -
```
- `--ephemeral`：不往磁盘写历史会话垃圾文件。
- `-s read-only`：限制为只读模式，且 Prompt 明确禁止执行任何 Shell 命令。
- `--output-schema` + `-o`：强制返回严格结构化 JSON，包含：
  - `verdict`：`SAFE` / `CAUTION` / `RETREAT_NOW`
  - `gank_probability`：`0–100`
  - `farm_risk_summary`：中文收线风险简评
  - `primary_threats`：主要威胁英雄列表
  - `callout_zh`：一句简短中文战术播报（用于悬浮窗显示和语音朗读）
- 可选配置：
  - `codexModel`：默认 `null`（沿用 `~/.codex/config.toml` 默认模型）；如果想追求更低延迟，可在 `config.json` 中指定更快的模型名称。
  - `codexAttachMinimapImage`：设为 `true` 时会附带 `-i <小地图裁剪PNG>` 给 Codex 做多模态参考（会略微增加耗时）。
  - `codexTimeoutSeconds`：默认 `18.0` 秒，超时自动终止子进程，不阻塞主风控循环。

---

## 4. 离线测试与联调（无需先装 Dota 2）

在还没安装 Dota 2 前，可以直接验证 C++ 引擎、Swift 桥接和本地 Codex 联调是否全部打通：

### 1. 运行单元测试
```bash
swift test
```

### 2. 运行离线小地图合成仿真（仅测 C++ 追踪 + 风险模型）
```bash
.build/debug/DotaGankSense --simulate
```
正常输出应显示 3 名敌方英雄在 `t=600s` 全被识别（`missing=0/3`），进入迷雾 16–18 秒后 `missing=3/3`，正确记录 `last_seen` 区域并触发 `triggerAI=true`，最后打印 `[Simulate] PASS.`。

### 3. 联调本地订阅的 Codex CLI（强烈建议在新电脑上跑一次）
```bash
.build/debug/DotaGankSense --simulate --test-codex
```
如果配置与登录态正常，终端会打印 Codex 返回的 `verdict`、`gank_probability`、`farm_risk_summary` 和中文播报 `callout_zh`。

### 4. 手动调试 GSI 接收服务
启动程序后，可以用 `curl` 往本地 GSI 端口发一包模拟 JSON 验证解析是否正常：
```bash
curl -X POST http://127.0.0.1:3001/ \
  -H "Content-Type: application/json" \
  -d '{
    "map": {"clock_time": 720, "paused": false, "daytime": false, "nightstalker_night": false},
    "player": {"team_name": "radiant"},
    "hero": {"name": "npc_dota_hero_juggernaut", "alive": true, "level": 12, "health_percent": 55, "mana_percent": 60},
    "items": {"slot0": {"name": "item_tpscroll", "cooldown": 0, "can_cast": true}}
  }'
```

---

## 5. 接入真实 Dota 2 对局与校准步骤

### 第一步：调整 Dota 2 游戏内设置
1. **显示模式**：**原生支持「窗口模式（Windowed）」与「无边框窗口（Borderless Window）」**。
   - 在部分 Apple Silicon Mac（如 M5 原生 Steam 版 Dota 2）上，视频设置仅提供「窗口模式」——**完全支持**，且原生透明悬浮窗（`NSPanel`）在窗口模式下叠加更稳定。
   - 默认 `config.json` 中 `captureTargetWindow: true`（`targetWindowName: "dota"`），启动时 `ScreenCaptureKit` 会自动锁定 Dota 2 窗口本身，`minimapROI` 按**游戏窗口内部比例**计算，小地图透明残影叠层也会自动贴合到 Dota 2 窗口的对应位置（先启动 Dota 2 再启动 `--run` 即可自动锁定；未检测到游戏窗口时自动回退为主显示器）。
   - 如果需要去掉窗口标题栏，也可在 Steam Dota 2 启动项尝试添加 `-noborder`；保留默认窗口标题栏时，校准 `minimapROI` 时注意窗口顶部标题栏约占 28pt（可把 `y` 微调增加约 `0.02–0.03`）。
2. **小地图设置**：开启 **「小地图始终显示英雄头像」**（比彩色箭头更稳定、更抗误报）。

### 第二步：写入 Dota 2 GSI 配置文件
```bash
.build/release/DotaGankSense --write-gsi-cfg \
  "$HOME/Library/Application Support/Steam/steamapps/common/dota 2 beta/game/dota/cfg/gamestate_integration/gamestate_integration_ganksense.cfg"
```
写完后重启 Dota 2 使 GSI 生效。

### 第三步：生成并校准 `config.json`
```bash
cp config.example.json config.json
```
或用命令行生成：
```bash
.build/release/DotaGankSense --write-config config.json
```
重点检查三项：
1. **`minimapROI`（必须按实机屏幕校准）**：
   - `x, y, width, height` 均为归一化比例 `[0.0, 1.0]`，原点在屏幕左上角。
   - 默认值 `(x: 0.0, y: 0.74, width: 0.145, height: 0.26)` 是 16:9 屏幕左下角小地图的未校准初值；不同分辨率（如 MacBook 内置 16:10 刘海屏、外接 4K/带鱼屏）或小地图放右下角时必须按实际截图像素比例修改。
2. **英雄头像模板 PNG（`Assets/heroes/*.png`）**：
   - 从真实对局小地图截取对应敌方英雄的头像图标（建议 16x16 ~ 32x32 PNG，透明背景最佳），放入 `Assets/heroes/`。
   - 在 `config.json` 的 `enemies` 列表中填入本局敌方 5 名英雄名称、威胁权重 `threatWeight`（`0.5`–`2.0`）和对应 PNG 文件名。
3. **本方阵营与自身位置**：
   - `teamIsRadiant` 默认 `true`（收到 GSI `player.team_name` 后会自动覆盖）。
   - 如果需要小地图视觉定位自己，可把己方英雄头像也放进 `Assets/heroes/` 并填到 `localHeroTemplateFile`。

### 第四步：授予 macOS 屏幕录制权限并启动
1. 打开 **系统设置 → 隐私与安全性 → 屏幕录制**，勾选你用来启动程序的终端（如 Terminal / iTerm2 / Warp）。
2. 启动实时监控：
   ```bash
   .build/release/DotaGankSense --run --config config.json
   ```

### `config.json` 逐字段配置说明

| 字段 | 默认值 | 说明与调参建议 |
| --- | --- | --- |
| `gsiPort` | `3001` | 本地 GSI HTTP 监听端口，需与 Dota 2 `.cfg` 中的端口一致 |
| `teamIsRadiant` | `true` | 默认己方阵营（收到 GSI `player.team_name` 后会自动覆盖） |
| `captureTargetWindow` | `true` | 自动用 `ScreenCaptureKit` 锁定 Dota 2 窗口（窗口模式必开）；找不到窗口时回退主显示器 |
| `targetWindowName` | `"dota"` | 匹配游戏窗口名 / Bundle ID 的关键字（不区分大小写） |
| `minimapROI` | `{x:0, y:0.74, w:0.145, h:0.26}` | 小地图在窗口（或屏幕）内的归一化区域 `[0, 1]`，原点左上角；带标题栏的窗口模式建议按实机微调 `y` |
| `captureFPS` | `3.0` | 小地图采样帧率（上限 `15.0`）。想提高抓敌方「一闪而过」的概率，M5 上推荐直接调到 **`8.0–10.0`** |
| `matchThreshold` | `0.72` | 头像 Masked NCC + RGB 综合匹配阈值（`0.30–0.99`）；漏检多可降至 `0.65`，误检多可升至 `0.76` |
| `heroTemplateDir` | `"Assets/heroes"` | 英雄小地图头像 PNG 所在目录（建议直接裁自同分辨率小地图，透明底最佳） |
| `localHeroTemplateFile` | `null` | 可选：己方英雄头像 PNG，用于在无 GSI 坐标时通过小地图视觉定位自己 |
| `enemies` | 5 人数组 | 敌方英雄列表，每项含 `name`、`threatWeight`（`0.5–2.0`）、`templateFile` |
| `overlayEnabled` | `true` | 是否显示状态 HUD 面板 |
| `hudWindowMode` | `"standalone"` | `"standalone"`：独立可拖动旁栏窗口（推荐，拖到 Dota 2 窗口旁或副屏不挡视野）；`"overlay"`：游戏内右上角透明穿透叠层 |
| `hudAlwaysOnTop` | `false` | 仅 `"standalone"` 模式生效：`true` 置顶，`false` 普通并排窗口 |
| `hudMiniRadarEnabled` | `true` | 是否在 HUD 面板中嵌入 156×156 独立战术雷达 |
| `minimapOverlayEnabled` | `true` | 是否在游戏小地图正上方叠加透明点击穿透的残影/方向箭头/到达虚线圈叠层 |
| `voiceAlertsEnabled` | `true` | 高危时是否触发 macOS 原生中文语音播报 |
| `codexEnabled` | `true` | 是否启用本地订阅的 Codex CLI 做高危战术研判 |
| `codexExecutable` | `null` | `codex` 可执行文件路径；`null` 表示自动搜索 `PATH`、Homebrew 和 `nvm` |
| `codexModel` | `null` | 指定 Codex 模型名；`null` 表示沿用 `~/.codex/config.toml` 默认模型 |
| `codexAttachMinimapImage` | `false` | 设为 `true` 时通过 `-i` 附带当前小地图裁剪 PNG 给 Codex 多模态分析（会略微增加耗时） |
| `codexCooldownSeconds` | `14.0` | 两次 Codex 调用之间的最小冷却秒数，防止高频刷屏 |
| `codexTimeoutSeconds` | `18.0` | 单次 Codex 调用超时时间，超时自动终止子进程不阻塞主循环 |
| `recordTelemetry` | `true` | 是否自动录制 1 Hz JSONL 日志用于 `--eval` 录像回测 |
| `telemetryLogDir` | `"Logs"` | 评估日志输出目录 |
| `topBarDeadDetectionEnabled` | `true` | 是否启用顶部敌方 5 人头像栏灰度阵亡/复活检测（阵亡敌方自动剔除出 Gank 风险分） |
| `enemyTopBarROI` | `null` | 可选：顶栏敌方 5 头像区域；`null` 时按己方阵营自动选用默认 16:9 顶栏区域（未校准初值） |
| `deadPortraitSaturationThreshold` | `0.11` | 顶栏头像判定阵亡的平均饱和度阈值（低于该值连续 2 帧判定阵亡） |
| `rhythmRemindersEnabled` | `true` | 是否启用中路节奏提醒（每 2m 符点、5/15/25m 入夜、7m 智慧符、20m 魔方、肉山复活窗与不可靠金钱预警） |
| `unreliableGoldWarnThreshold` | `1000` | 当不可靠金钱 ≥ 该值且 Gank 风险 ≥ 60 时触发防送钱语音提醒 |

### 第五步：用录像做回测评估与误报/漏报校准（`--eval`）
只要 `config.json` 中 `recordTelemetry` 为 `true`（默认开启），每次运行 `--run`（实战或播放 Dota 2 录像第一视角）都会自动在 `Logs/session_<时间>.jsonl` 记录每秒的状态、风险分和 Codex 研判。

播完一局录像后，直接跑回测命令：
```bash
.build/release/DotaGankSense --eval Logs/session_20261127_150000.jsonl --threshold 52 --window 25
```
- **自动提取真值事件**：自动从日志中识别「英雄阵亡」和「非泉水区域 6 秒内血量骤降 >= 45%（被抓残血逃生）」作为真实危险事件；也可以额外传 `--labels ganks.json`（内容如 `[618, 945, 1320]`）指定你人工复盘标记的精确 Gank 秒数。
- **输出指标**：命中（TP）、漏报（FN 及具体时间戳）、误报（FP 及具体时间戳）、Precision / Recall / F1、平均提前预警秒数，以及 `40/50/60/70/80` 五档**多阈值扫描表**，方便你直接挑出最适合自己打法的预警阈值并微调 `risk_engine.cpp` 权重。

### 第六步：用 `Tools/dem-extractor/` 批量下载并解析高分局 `.dem` 录像（离线调参/训练）
无需安装 Dota 2，直接通过 OpenDota 拉取近期高分局 `.dem`（自动识别 `zstd` / `bzip2` / `gzip` 压缩头）并提取 1 Hz `TelemetryRecord` JSONL 与带 20 秒前瞻标签的 `dataset.csv`：
```bash
# 1. 下载高分局录像到 Replays/
python3 Tools/dem-extractor/fetch_replays.py --count 5 --min-rank 75 --out Replays

# 2. 编译并批量解析 .dem -> Datasets/
cd Tools/dem-extractor && go build -o dem-extractor .
./dem-extractor --dir ../../Replays --out ../../Datasets

# 3. 直接用 --eval 回测任意英雄视角
cd ../..
.build/release/DotaGankSense --eval Datasets/match_<id>_<hero>.jsonl --threshold 70 --window 25
```

---

## 6. 日常调试与常见问题排查

| 现象 | 可能原因 | 排查方法 |
| --- | --- | --- |
| `Local codex CLI was not found` | `codex` 不在默认搜索路径或未安装 | 运行 `which codex`，把路径填进 `config.json` 的 `codexExecutable` |
| `codex exec failed` / 超时 | 未登录、网络不通或模型响应慢 | 单独在终端跑 `codex exec --skip-git-repo-check --ephemeral -s read-only "hi"` 看具体报错；可调大 `codexTimeoutSeconds` 或在 `codexModel` 指定更快的模型 |
| `ScreenCaptureKit unavailable` | 未授予终端「屏幕录制」权限 | 系统设置 → 隐私与安全性 → 屏幕录制中勾选终端并**彻底重启终端** |
| 悬浮窗不显示在游戏上方 | 游戏开了独占全屏 | Dota 2 视频设置改为「无边框窗口」 |
| 小地图一直识别不到英雄 | `minimapROI` 偏移、头像尺寸与游戏渲染尺寸不匹配，或未开启「始终显示英雄头像」 | 校准 `minimapROI`，确保模板 PNG 直接裁自同分辨率下的小地图头像，必要时把 `matchThreshold` 从 `0.72` 略微调低到 `0.65` |
| 收不到 GSI 数据 | `.cfg` 路径不对、端口被占用或未重启 Dota 2 | 检查 `gamestate_integration` 目录拼写，确认 `lsof -i :3001` 监听正常，并重启 Dota 2 |

---

## 7. 当前未校准项与局限说明

- **未在真实 Dota 2 对局中实测**：目前仅完成了 Apple Silicon 真机编译、XCTest 单元测试与合成小地图离线仿真，尚未在真实 Dota 2 客户端中验证实机帧率与头像匹配率。
- **未校准参数**：`minimapROI`、`risk_engine.cpp` 中的跑图时间常数与风险权重均为启发式初值，实机跑 1–2 局录像后需按实际体验微调。
- **视野边界**：本工具只处理你本机屏幕上合法可见的小地图画面和官方 GSI 数据，无法获取战争迷雾中的隐藏信息，预警本质上是基于「最后露头点 + 消失时长 + 英雄威胁 + 自身处境」的概率研判。
