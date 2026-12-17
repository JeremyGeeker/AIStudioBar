# AIStudioBar

Native macOS menu bar controller and high-frequency telemetry popover for Apple Silicon local AI workflows (**Splash** multimodal LLMs + **ComfyUI** image & video studio).

专为 Apple Silicon 本地 AI 工作流设计的原生 macOS 顶部状态栏控制插件：单文件纯 Swift/AppKit 实现，无第三方依赖，支持本地多模态大模型（[Splash](https://github.com/incoai/splash)）与影音工作台（[ComfyUI](https://github.com/comfy-org/ComfyUI)）的一键启停、双开并行与高频实时速率监控。

---

## 核心特性

* **原生轻量弹出面板（`NSPopover`）**：单文件 `main.swift` 直接编译为 `AIStudioBar.app`，零外部依赖，常驻内存仅几十 MB。
* **勾选即启用，取消即停用**：所有本地模型均以原生勾选框展示；勾选自动启动（或平滑切换），取消勾选立即释放进程与统一内存。
* **高频实时 + 平均速度遥测**：
  * 生成期间 **`0.35s`（~3 Hz）** 高频刷新实时 `tok/s`，空闲 **`0.7s`** 唤醒（与 ComfyUI 轮询完全解耦）。
  * 面板内同屏展示 **`实时速度 · 平均速度 · 缓存命中率`**。
* **顶栏显示项自由组合 + 指示灯状态一目了然**：
  * **状态指示灯**：绿色 = 运行待机 · 青蓝色 = 正在生成或队列渲染中 · 橙色 = 启动/预热中 · 空心灰 = 已停用。
  * **独立显示勾选**：`顶栏显示` 可自由勾选 **`名称` / `速度` / `显存`** 任意组合（全部取消则仅保留圆点），生成与待机期间均稳定显示实时显存。
  * **速度模式切换**：`速度模式` 支持在 **`实时`**（默认）与 **`均速`** 之间一键切换。
* **支持面板内自定义模型名称**：点击每个多模态或影音模型右侧的 **`✎`** 图标即可修改面板显示名、顶栏简称或功能标签，修改会持久化并同步回 `~/.config/aistudiobar/config.json`。
* **一键场景模式 & 显存回收**：
  * 快捷胶囊：**`双开`** | **`仅多模态`** | **`仅漫剧`** | **`全停`**
  * 支持在不关闭网页的前提下独立调用 Splash `/v1/memory/release` 与 ComfyUI `/free` 释放显存缓存。
* **可移植配置 + 脚本自动发现**：通过 `~/.config/aistudiobar/config.json` 配置路径与模型，也可直接将 `start_*_splash.sh` 放入脚本目录自动识别。

---

## 面板布局预览

```text
┌──────────────────────────────────────────┐
│ AI 工作室                   ● 运行中 · 39G │
├──────────────────────────────────────────┤
│ 多模态模型  :8000             [网页] [清显存] │
│ [✓] Qwen4-35B 无审查           39.0G  ✎  │
│ [ ] Qwen4-35B 原版             Q6_K   ✎  │
│     实时 368(近) · 均速 355.3 t/s · 命中 99% │
├──────────────────────────────────────────┤
│ 漫剧影音  :8188              [网页] [清显存] │
│ [ ] ComfyUI 工作台               已停用    │
│   🖼  Qwen-Image-2.1 无审查  生图·修图 ↗ ✎ │
│   🎬  LTX-2.5 无审查         音画视频 ↗ ✎ │
├──────────────────────────────────────────┤
│  [ 双开 ]  [ 仅多模态 ]  [ 仅漫剧 ]  [ 全停 ] │
│ 顶栏显示              [✓]名称 [✓]速度 [✓]显存 │
│ 速度模式                        [ 实时 | 均速 ] │
├──────────────────────────────────────────┤
│ [✓] 开机自启               日志 ▾  脚本  退出 │
└──────────────────────────────────────────┘
```

---

## 快速开始

### 环境要求

* macOS 14.0+（Apple Silicon，`arm64`）
* Xcode Command Line Tools（自带 `swiftc`）
* 本地推理后端：[Splash](https://github.com/incoai/splash) 与 / 或 [ComfyUI](https://github.com/comfy-org/ComfyUI)

### 1. 编译安装

```bash
git clone https://github.com/JeremyGeeker/AIStudioBar.git
cd AIStudioBar
chmod +x build.sh
./build.sh
open ~/Applications/AIStudioBar.app
```

> 默认编译输出至 `~/Applications/AIStudioBar.app`，并完成本地 ad-hoc 签名。可通过环境变量 `APP_NAME`、`BUNDLE_ID`、`APP_DIR` 自定义。

### 2. 配置本地模型与启动脚本

复制示例配置和脚本到 `~/.config/aistudiobar/`：

```bash
mkdir -p ~/.config/aistudiobar/scripts
cp examples/config.example.json ~/.config/aistudiobar/config.json
cp examples/start_qwen4_splash.example.sh ~/.config/aistudiobar/scripts/start_qwen4_splash.sh
cp examples/start_comfyui_studio.example.sh ~/.config/aistudiobar/scripts/start_comfyui_studio.sh
chmod +x ~/.config/aistudiobar/scripts/*.sh
```

按实际本地模型路径编辑 `~/.config/aistudiobar/config.json` 与启动脚本即可。若不配置 `config.json`，插件也会自动扫描 `AISTUDIOBAR_SCRIPTS_DIR`（默认 `~/.config/aistudiobar/scripts`）下的 `start_*_splash.sh`。

---

## 配置字段说明（`~/.config/aistudiobar/config.json`）

| 字段 | 类型 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `scriptsDir` | `string` | `~/.config/aistudiobar/scripts` | 扫描 `start_*_splash.sh` 的脚本目录 |
| `logDir` | `string` | `~/Library/Logs/AIStudioBar` | 存放 `splash.log` 与 `comfyui.log` 的目录 |
| `splashPort` | `int` | `8000` | Splash 本地 HTTP 端口 |
| `comfyPort` | `int` | `8188` | ComfyUI 本地 HTTP 端口 |
| `comfyScript` | `string` | `<scriptsDir>/start_comfyui_studio.sh` | ComfyUI 启动脚本路径 |
| `models` | `array` | 自动扫描脚本 | 多模态/文本模型列表（`id`, `name`, `badge`, `barPrefix`, `scriptPath`, `matchKeywords`） |
| `mediaModels` | `array` | `Qwen-Image-2.1` + `LTX-2.5` | 漫剧/影音快捷展示项（`name`, `role`, `symbolName`） |

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
