import Cocoa
import Foundation

// MARK: - Configuration & Models

private struct AppConfig: Codable {
    var scriptsDir: String?
    var logDir: String?
    var splashPort: Int?
    var comfyPort: Int?
    var comfyScript: String?
    var models: [ConfiguredTextModel]?
    var mediaModels: [LocalMediaModel]?
}

private struct ConfiguredTextModel: Codable {
    var id: String
    var name: String
    var badge: String?
    var barPrefix: String?
    var scriptPath: String
    var matchKeywords: [String]?
}

struct LocalTextModel: Equatable {
    let id: String
    var name: String
    let badge: String
    var barPrefix: String
    let scriptPath: String
    let matchKeywords: [String]
}

struct LocalMediaModel: Codable, Equatable {
    var name: String
    var role: String
    let symbolName: String
}

enum BarSpeedMode: String, CaseIterable {
    case live
    case average

    var segmentIndex: Int {
        switch self {
        case .live: return 0
        case .average: return 1
        }
    }

    init(segmentIndex: Int) {
        self = (segmentIndex == 1) ? .average : .live
    }
}

private struct DecodeSample {
    let tokens: Double
    let wallMs: Double
    let batches: Double
}

struct SplashTelemetry: Equatable {
    var activeModel: LocalTextModel
    let memoryGB: Double
    let isGenerating: Bool
    let decodeOutputTokens: Double
    let decodeWallMs: Double
    let avgDecodeTokPerSec: Double
    let decodeBatches: Double
    let currentBatchTokPerSec: Double
    let cacheHitRate: Double

    let liveTokPerSec: Double?
    let liveTokPerCycle: Double?
    let lastTokPerSec: Double?
    let lastTokPerCycle: Double?
    let lastTTFT: String?
}

enum EngineState: Equatable {
    case stopped
    case starting
    case running(SplashTelemetry)
}

struct ComfyTelemetry: Equatable {
    let memoryGB: Double
    let queueRunning: Int
    let queuePending: Int
}

enum ComfyState: Equatable {
    case stopped
    case starting
    case running(ComfyTelemetry)
}

private struct LastDoneStats {
    let tokPerSec: Double
    let tokPerCycle: Double?
    let ttft: String?
}

// MARK: - Custom Views

final class HoverRowButton: NSButton {
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        isBordered = false
        setButtonType(.momentaryChange)
        title = ""
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = tracking {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let selectedModelDefaultsKey = "selectedModelID"
    private let barSpeedModeDefaultsKey = "barSpeedMode"
    private let showBarNameDefaultsKey = "showBarName"
    private let showBarSpeedDefaultsKey = "showBarSpeed"
    private let showBarMemoryDefaultsKey = "showBarMemory"
    private let customTextNamesDefaultsKey = "customTextModelNames"
    private let customTextPrefixesDefaultsKey = "customTextModelPrefixes"
    private let customMediaDefaultsKey = "customMediaModels"

    private let homeDir = NSHomeDirectory()
    private var bundleID: String {
        Bundle.main.bundleIdentifier ?? "io.github.aistudiobar.app"
    }
    private var configDirPath: String {
        "\(homeDir)/.config/aistudiobar"
    }
    private var configFilePath: String {
        "\(configDirPath)/config.json"
    }
    private var launchAgentPath: String {
        "\(homeDir)/Library/LaunchAgents/\(bundleID).plist"
    }
    private var appBinaryPath: String {
        Bundle.main.executablePath ?? "\(homeDir)/Applications/AIStudioBar.app/Contents/MacOS/AIStudioBar"
    }

    private var scriptsDir: String = ""
    private var comfyScriptPath: String = ""
    private var logDirPath: String = ""
    private var splashLogPath: String = ""
    private var comfyLogPath: String = ""

    private var splashPort: Int = 8000
    private var comfyPort: Int = 8188

    private var statusURL: URL { URL(string: "http://127.0.0.1:\(splashPort)/status")! }
    private var releaseURL: URL { URL(string: "http://127.0.0.1:\(splashPort)/v1/memory/release")! }
    private var webUIURL: URL { URL(string: "http://127.0.0.1:\(splashPort)")! }

    private var comfyQueueURL: URL { URL(string: "http://127.0.0.1:\(comfyPort)/queue")! }
    private var comfyFreeURL: URL { URL(string: "http://127.0.0.1:\(comfyPort)/free")! }
    private var comfyWebURL: URL { URL(string: "http://127.0.0.1:\(comfyPort)")! }

    private let popoverWidth: CGFloat = 304

    private var textModels: [LocalTextModel] = []
    private var mediaModels: [LocalMediaModel] = []

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var popoverVC: NSViewController!
    private var rootStack: NSStackView!
    private var globalClickMonitor: Any?

    private var splashState: EngineState = .stopped
    private var comfyState: ComfyState = .stopped
    private var selectedModelID: String = ""
    private var barSpeedMode: BarSpeedMode = .live
    private var showBarName: Bool = true
    private var showBarSpeed: Bool = true
    private var showBarMemory: Bool = true

    private var managedSplashProcess: Process?
    private var managedComfyProcess: Process?

    private var splashPollTimer: Timer?
    private var currentSplashInterval: TimeInterval = 2.5
    private var comfyPollTimer: Timer?
    private var currentComfyInterval: TimeInterval = 3.5
    private var isPollingSplash = false
    private var isPollingComfy = false
    private var isSplashTransitioning = false
    private var isComfyTransitioning = false
    private var openComfyWebWhenReady = false

    private var decodeSamples: [DecodeSample] = []
    private var lastLiveTokPerSec: Double?
    private var lastLiveTokPerCycle: Double?
    private var cachedLogDecodeTokens: Double = -1
    private var cachedLastDoneStats: LastDoneStats?

    // Header
    private var headerDotView: NSImageView!
    private var headerStatusLabel: NSTextField!

    // Multimodal / Splash section
    private var textWebButton: NSButton!
    private var textFreeButton: NSButton!
    private var textModelCheckboxes: [String: NSButton] = [:]
    private var textModelStatusLabels: [String: NSTextField] = [:]
    private var textTelemetryLabel: NSTextField!

    // ComfyUI section
    private var comfyWebButton: NSButton!
    private var comfyFreeButton: NSButton!
    private var comfyCheckbox: NSButton!
    private var comfyStatusLabel: NSTextField!
    private var mediaNameLabels: [NSTextField] = []
    private var mediaRoleLabels: [NSTextField] = []

    // Quick mode pills & display toggles
    private var parallelPill: NSButton!
    private var qwenOnlyPill: NSButton!
    private var comfyOnlyPill: NSButton!
    private var stopAllPill: NSButton!
    private var showBarNameCheckbox: NSButton!
    private var showBarSpeedCheckbox: NSButton!
    private var showBarMemoryCheckbox: NSButton!
    private var speedModeControl: NSSegmentedControl!

    // Footer
    private var autoStartCheckbox: NSButton!
    private var logButton: NSButton!
    private var quitButton: NSButton!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if running.count > 1 {
            NSApp.terminate(nil)
            return
        }

        loadRuntimeConfiguration()

        if let saved = UserDefaults.standard.string(forKey: selectedModelDefaultsKey),
           textModels.contains(where: { $0.id == saved }) {
            selectedModelID = saved
        } else if let first = textModels.first {
            selectedModelID = first.id
        }

        let defaults = UserDefaults.standard
        if let savedSpeedMode = defaults.string(forKey: barSpeedModeDefaultsKey),
           let mode = BarSpeedMode(rawValue: savedSpeedMode) {
            barSpeedMode = mode
        }
        if defaults.object(forKey: showBarNameDefaultsKey) != nil {
            showBarName = defaults.bool(forKey: showBarNameDefaultsKey)
        }
        if defaults.object(forKey: showBarSpeedDefaultsKey) != nil {
            showBarSpeed = defaults.bool(forKey: showBarSpeedDefaultsKey)
        }
        if defaults.object(forKey: showBarMemoryDefaultsKey) != nil {
            showBarMemory = defaults.bool(forKey: showBarMemoryDefaultsKey)
        }

        setupHiddenEditMenu()
        setupStatusItem()
        setupPopover()
        updateUI()

        pollAll()
        scheduleSplashTimer(interval: 2.5)
        scheduleComfyTimer(interval: 3.5)
    }

    func applicationWillTerminate(_ notification: Notification) {
        splashPollTimer?.invalidate()
        splashPollTimer = nil
        comfyPollTimer?.invalidate()
        comfyPollTimer = nil
        removeGlobalClickMonitor()
    }

    // MARK: - Portable Config & Discovery

    private func expandPath(_ raw: String) -> String {
        return (raw as NSString).expandingTildeInPath
    }

    private func loadRuntimeConfiguration() {
        let envScripts = ProcessInfo.processInfo.environment["AISTUDIOBAR_SCRIPTS_DIR"]
        var resolvedScriptsDir = envScripts.map(expandPath) ?? "\(configDirPath)/scripts"
        var resolvedLogDir = "\(homeDir)/Library/Logs/AIStudioBar"
        var resolvedComfyScript: String? = nil
        var configuredModels: [LocalTextModel] = []
        var configuredMedia: [LocalMediaModel]? = nil

        if let data = try? Data(contentsOf: URL(fileURLWithPath: configFilePath)),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            if let dir = cfg.scriptsDir, !dir.isEmpty {
                resolvedScriptsDir = expandPath(dir)
            }
            if let logs = cfg.logDir, !logs.isEmpty {
                resolvedLogDir = expandPath(logs)
            }
            if let sp = cfg.splashPort, sp > 0 && sp <= 65535 {
                splashPort = sp
            }
            if let cp = cfg.comfyPort, cp > 0 && cp <= 65535 {
                comfyPort = cp
            }
            if let cs = cfg.comfyScript, !cs.isEmpty {
                resolvedComfyScript = expandPath(cs)
            }
            if let models = cfg.models, !models.isEmpty {
                for m in models {
                    let expandedScript = expandPath(m.scriptPath)
                    let badge = m.badge ?? "GGUF"
                    let prefix = m.barPrefix ?? (m.name.count <= 8 ? m.name : String(m.name.prefix(6)))
                    let keywords = (m.matchKeywords ?? [m.id]).map { $0.lowercased() }
                    configuredModels.append(LocalTextModel(
                        id: m.id,
                        name: m.name,
                        badge: badge,
                        barPrefix: prefix,
                        scriptPath: expandedScript,
                        matchKeywords: keywords
                    ))
                }
            }
            if let media = cfg.mediaModels, !media.isEmpty {
                configuredMedia = media
            }
        }

        scriptsDir = resolvedScriptsDir
        logDirPath = resolvedLogDir
        splashLogPath = "\(resolvedLogDir)/splash.log"
        comfyLogPath = "\(resolvedLogDir)/comfyui.log"
        comfyScriptPath = resolvedComfyScript ?? "\(resolvedScriptsDir)/start_comfyui_studio.sh"

        if configuredModels.isEmpty {
            textModels = discoverLocalTextModels(in: resolvedScriptsDir)
        } else {
            let knownPaths = Set(configuredModels.map { $0.scriptPath })
            let discovered = discoverLocalTextModels(in: resolvedScriptsDir).filter { !knownPaths.contains($0.scriptPath) }
            textModels = configuredModels + discovered
        }

        // Apply saved name overrides (for auto-discovered or fallback models)
        let savedNames = UserDefaults.standard.dictionary(forKey: customTextNamesDefaultsKey) as? [String: String] ?? [:]
        let savedPrefixes = UserDefaults.standard.dictionary(forKey: customTextPrefixesDefaultsKey) as? [String: String] ?? [:]
        for i in textModels.indices {
            let id = textModels[i].id
            if let customName = savedNames[id], !customName.isEmpty {
                textModels[i].name = customName
            }
            if let customPrefix = savedPrefixes[id], !customPrefix.isEmpty {
                textModels[i].barPrefix = customPrefix
            }
        }

        if let confMedia = configuredMedia {
            mediaModels = confMedia
        } else if let data = UserDefaults.standard.data(forKey: customMediaDefaultsKey),
                  let savedMedia = try? JSONDecoder().decode([LocalMediaModel].self, from: data),
                  !savedMedia.isEmpty {
            mediaModels = savedMedia
        } else {
            mediaModels = [
                LocalMediaModel(name: "Qwen-Image-2.1 无审查", role: "生图·修图 ↗", symbolName: "photo"),
                LocalMediaModel(name: "LTX-2.5 无审查", role: "音画视频 ↗", symbolName: "film")
            ]
        }
    }

    private func discoverLocalTextModels(in directory: String) -> [LocalTextModel] {
        var models: [LocalTextModel] = []
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else {
            return models
        }

        let scripts = entries
            .filter { $0.hasPrefix("start_") && $0.hasSuffix("_splash.sh") }
            .sorted()

        for file in scripts {
            let fullPath = "\(directory)/\(file)"
            models.append(parseCustomSplashScript(at: fullPath, fileName: file))
        }
        return models
    }

    private func parseCustomSplashScript(at path: String, fileName: String) -> LocalTextModel {
        let content = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let id = fileName
            .replacingOccurrences(of: "start_", with: "")
            .replacingOccurrences(of: "_splash.sh", with: "")

        let modelArg = extractFirstString(in: content, pattern: #"--model\s+([^\s\\]+)"#) ?? id
        let repoPart = modelArg.split(separator: ":").first.map(String.init) ?? modelArg
        let quantPart = modelArg.split(separator: ":").dropFirst().first.map(String.init) ?? "GGUF"
        let shortModel = repoPart.split(separator: "/").last.map(String.init) ?? repoPart

        let displayName = shortModel
            .replacingOccurrences(of: "-GGUF", with: "")
            .replacingOccurrences(of: "-UD", with: "")
        let lowerRepo = repoPart.lowercased()
        let barPrefix = displayName.count <= 10 ? displayName : String(displayName.prefix(8))

        return LocalTextModel(
            id: id,
            name: displayName,
            badge: quantPart.replacingOccurrences(of: "UD-", with: "").replacingOccurrences(of: "_XL", with: ""),
            barPrefix: barPrefix,
            scriptPath: path,
            matchKeywords: [lowerRepo, id.lowercased()]
        )
    }

    private var selectedModel: LocalTextModel? {
        return textModels.first(where: { $0.id == selectedModelID }) ?? textModels.first
    }

    private func saveSelectedModelID(_ id: String) {
        selectedModelID = id
        UserDefaults.standard.set(id, forKey: selectedModelDefaultsKey)
    }

    private func detectModel(from instanceModel: String?, fallbackModelPath: String?) -> LocalTextModel {
        let candidates = [instanceModel, fallbackModelPath]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

        for model in textModels {
            if model.matchKeywords.contains(where: { candidates.contains($0) }) {
                return model
            }
        }
        if let sel = selectedModel {
            return sel
        }
        let rawName = instanceModel?.split(separator: "/").last?.split(separator: ":").first.map(String.init) ?? "Splash 模型"
        return LocalTextModel(
            id: "external",
            name: rawName,
            badge: "外部",
            barPrefix: rawName.count <= 8 ? rawName : String(rawName.prefix(6)),
            scriptPath: "",
            matchKeywords: []
        )
    }

    // MARK: - Edit Menu & Status Item Setup

    private func setupHiddenEditMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let vc = NSViewController()
        let effectView = NSVisualEffectView()
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(stack)
        NSLayoutConstraint.activate([
            effectView.widthAnchor.constraint(equalToConstant: popoverWidth),
            stack.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: effectView.bottomAnchor, constant: -10)
        ])

        buildPopoverContent(into: stack)

        vc.view = effectView
        popoverVC = vc
        rootStack = stack
        popover.contentViewController = vc
        resizePopoverToFit()
    }

    private func resizePopoverToFit() {
        guard let vc = popoverVC else { return }
        vc.view.layoutSubtreeIfNeeded()
        let fitting = vc.view.fittingSize
        let size = NSSize(width: popoverWidth, height: max(120, fitting.height))
        popover.contentSize = size
    }

    private func buildPopoverContent(into stack: NSStackView) {
        // 1. Header Row
        let headerRow = makeHorizontalRow()
        let titleLabel = makeLabel("AI 工作室", size: 13, weight: .semibold, color: .labelColor)
        headerDotView = NSImageView()
        headerDotView.translatesAutoresizingMaskIntoConstraints = false
        headerDotView.toolTip = "指示灯：绿=待机 · 蓝=生成/渲染中 · 橙=启动中 · 灰=已停用"
        NSLayoutConstraint.activate([
            headerDotView.widthAnchor.constraint(equalToConstant: 9),
            headerDotView.heightAnchor.constraint(equalToConstant: 9)
        ])
        headerStatusLabel = makeLabel("检查中…", size: 11.5, weight: .medium, color: .secondaryLabelColor, tabular: true)

        let rightStatus = NSStackView(views: [headerDotView, headerStatusLabel])
        rightStatus.orientation = .horizontal
        rightStatus.alignment = .centerY
        rightStatus.spacing = 5

        headerRow.addArrangedSubview(titleLabel)
        headerRow.addArrangedSubview(makeSpacer())
        headerRow.addArrangedSubview(rightStatus)
        addFullWidth(headerRow, to: stack)

        addFullWidth(makeSeparator(), to: stack)

        // 2. Multimodal Models Section
        let textSectionHeader = makeHorizontalRow()
        let textTitle = makeLabel("多模态模型  :\(splashPort)", size: 11, weight: .semibold, color: .secondaryLabelColor)
        textWebButton = makeInlineActionButton("网页", action: #selector(openSplashWebUI))
        textFreeButton = makeInlineActionButton("清显存", action: #selector(releaseSplashMemory))
        let textActions = NSStackView(views: [textWebButton, textFreeButton])
        textActions.orientation = .horizontal
        textActions.spacing = 4
        textSectionHeader.addArrangedSubview(textTitle)
        textSectionHeader.addArrangedSubview(makeSpacer())
        textSectionHeader.addArrangedSubview(textActions)
        addFullWidth(textSectionHeader, to: stack)

        let textRowsStack = NSStackView()
        textRowsStack.orientation = .vertical
        textRowsStack.alignment = .leading
        textRowsStack.spacing = 4
        textRowsStack.translatesAutoresizingMaskIntoConstraints = false

        if textModels.isEmpty {
            let emptyBtn = HoverRowButton()
            emptyBtn.translatesAutoresizingMaskIntoConstraints = false
            emptyBtn.target = self
            emptyBtn.action = #selector(openConfigDirectory)
            emptyBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

            let emptyLabel = makeLabel("未配置本地脚本 · 打开配置目录 ↗", size: 11.5, weight: .regular, color: .secondaryLabelColor)
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            emptyBtn.addSubview(emptyLabel)
            NSLayoutConstraint.activate([
                emptyLabel.centerYAnchor.constraint(equalTo: emptyBtn.centerYAnchor),
                emptyLabel.leadingAnchor.constraint(equalTo: emptyBtn.leadingAnchor, constant: 4)
            ])
            addFullWidth(emptyBtn, to: textRowsStack)
        } else {
            for (idx, model) in textModels.enumerated() {
                let row = makeHorizontalRow()
                row.heightAnchor.constraint(equalToConstant: 22).isActive = true

                let checkbox = NSButton(checkboxWithTitle: model.name, target: self, action: #selector(onTextModelCheckboxToggled(_:)))
                checkbox.tag = idx
                checkbox.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
                checkbox.setContentHuggingPriority(.defaultLow, for: .horizontal)

                let metricLabel = makeLabel(model.badge, size: 11, weight: .regular, color: .tertiaryLabelColor, tabular: true)
                metricLabel.alignment = .right
                metricLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

                let renameBtn = makeEditIconButton(tag: idx, action: #selector(onRenameTextModel(_:)))

                row.addArrangedSubview(checkbox)
                row.addArrangedSubview(makeSpacer())
                row.addArrangedSubview(metricLabel)
                row.addArrangedSubview(renameBtn)

                addFullWidth(row, to: textRowsStack)
                textModelCheckboxes[model.id] = checkbox
                textModelStatusLabels[model.id] = metricLabel
            }
        }

        textTelemetryLabel = makeLabel("", size: 10.5, weight: .regular, color: .secondaryLabelColor, tabular: true)
        textTelemetryLabel.isHidden = true
        let teleWrap = NSStackView(views: [textTelemetryLabel])
        teleWrap.orientation = .horizontal
        teleWrap.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        teleWrap.isHidden = true
        addFullWidth(teleWrap, to: textRowsStack)
        addFullWidth(textRowsStack, to: stack)

        addFullWidth(makeSeparator(), to: stack)

        // 3. ComfyUI Media Section
        let comfyHeader = makeHorizontalRow()
        let comfyTitle = makeLabel("漫剧影音  :\(comfyPort)", size: 11, weight: .semibold, color: .secondaryLabelColor)
        comfyWebButton = makeInlineActionButton("网页", action: #selector(openComfyWebUI))
        comfyFreeButton = makeInlineActionButton("清显存", action: #selector(freeComfyMemory))
        let comfyActions = NSStackView(views: [comfyWebButton, comfyFreeButton])
        comfyActions.orientation = .horizontal
        comfyActions.spacing = 4
        comfyHeader.addArrangedSubview(comfyTitle)
        comfyHeader.addArrangedSubview(makeSpacer())
        comfyHeader.addArrangedSubview(comfyActions)
        addFullWidth(comfyHeader, to: stack)

        let comfyStack = NSStackView()
        comfyStack.orientation = .vertical
        comfyStack.alignment = .leading
        comfyStack.spacing = 3
        comfyStack.translatesAutoresizingMaskIntoConstraints = false

        let comfyRow = makeHorizontalRow()
        comfyRow.heightAnchor.constraint(equalToConstant: 22).isActive = true
        comfyCheckbox = NSButton(checkboxWithTitle: "ComfyUI 工作台", target: self, action: #selector(onComfyCheckboxToggled(_:)))
        comfyCheckbox.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        comfyStatusLabel = makeLabel("已停用", size: 11, weight: .regular, color: .tertiaryLabelColor, tabular: true)
        comfyStatusLabel.alignment = .right
        comfyRow.addArrangedSubview(comfyCheckbox)
        comfyRow.addArrangedSubview(makeSpacer())
        comfyRow.addArrangedSubview(comfyStatusLabel)
        addFullWidth(comfyRow, to: comfyStack)

        mediaNameLabels.removeAll()
        mediaRoleLabels.removeAll()
        for (idx, media) in mediaModels.enumerated() {
            let row = makeHorizontalRow()
            row.spacing = 2
            row.heightAnchor.constraint(equalToConstant: 22).isActive = true

            let btn = HoverRowButton()
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.target = self
            btn.action = #selector(onMediaModelRowClicked(_:))
            btn.toolTip = "点击打开 ComfyUI（未运行将自动启动）"
            btn.heightAnchor.constraint(equalToConstant: 22).isActive = true
            btn.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let iconView = NSImageView()
            if let img = NSImage(systemSymbolName: media.symbolName, accessibilityDescription: media.name) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                iconView.image = img.withSymbolConfiguration(cfg)
            }
            iconView.contentTintColor = .secondaryLabelColor
            iconView.translatesAutoresizingMaskIntoConstraints = false

            let nameLabel = makeLabel(media.name, size: 11.5, weight: .regular, color: .labelColor)
            let roleLabel = makeLabel(media.role, size: 10.5, weight: .regular, color: .secondaryLabelColor)
            mediaNameLabels.append(nameLabel)
            mediaRoleLabels.append(roleLabel)

            let inner = NSStackView(views: [iconView, nameLabel, makeSpacer(), roleLabel])
            inner.orientation = .horizontal
            inner.alignment = .centerY
            inner.spacing = 6
            inner.translatesAutoresizingMaskIntoConstraints = false
            btn.addSubview(inner)
            NSLayoutConstraint.activate([
                inner.topAnchor.constraint(equalTo: btn.topAnchor),
                inner.bottomAnchor.constraint(equalTo: btn.bottomAnchor),
                inner.leadingAnchor.constraint(equalTo: btn.leadingAnchor, constant: 20),
                inner.trailingAnchor.constraint(equalTo: btn.trailingAnchor, constant: -2)
            ])

            let renameBtn = makeEditIconButton(tag: idx, action: #selector(onRenameMediaModel(_:)))

            row.addArrangedSubview(btn)
            row.addArrangedSubview(renameBtn)
            addFullWidth(row, to: comfyStack)
        }
        addFullWidth(comfyStack, to: stack)

        addFullWidth(makeSeparator(), to: stack)

        // 4. Quick Mode Pill Row & Independent Top Bar Controls
        let pillRow = NSStackView()
        pillRow.orientation = .horizontal
        pillRow.distribution = .fillEqually
        pillRow.spacing = 6
        pillRow.translatesAutoresizingMaskIntoConstraints = false
        pillRow.heightAnchor.constraint(equalToConstant: 25).isActive = true

        parallelPill = makeModePill("双开", action: #selector(runParallelMode))
        qwenOnlyPill = makeModePill("仅多模态", action: #selector(runQwenOnlyMode))
        comfyOnlyPill = makeModePill("仅漫剧", action: #selector(runComfyOnlyMode))
        stopAllPill = makeModePill("全停", action: #selector(stopAllServices))

        for pill in [parallelPill!, qwenOnlyPill!, comfyOnlyPill!, stopAllPill!] {
            pillRow.addArrangedSubview(pill)
        }
        addFullWidth(pillRow, to: stack)

        let displayItemsRow = makeHorizontalRow()
        displayItemsRow.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let displayLabel = makeLabel("顶栏显示", size: 11, weight: .regular, color: .secondaryLabelColor)

        showBarNameCheckbox = makeMiniCheckbox("名称", action: #selector(onBarDisplayOptionChanged(_:)))
        showBarSpeedCheckbox = makeMiniCheckbox("速度", action: #selector(onBarDisplayOptionChanged(_:)))
        showBarMemoryCheckbox = makeMiniCheckbox("显存", action: #selector(onBarDisplayOptionChanged(_:)))
        let toggleStack = NSStackView(views: [showBarNameCheckbox, showBarSpeedCheckbox, showBarMemoryCheckbox])
        toggleStack.orientation = .horizontal
        toggleStack.spacing = 8

        displayItemsRow.addArrangedSubview(displayLabel)
        displayItemsRow.addArrangedSubview(makeSpacer())
        displayItemsRow.addArrangedSubview(toggleStack)
        addFullWidth(displayItemsRow, to: stack)

        let speedModeRow = makeHorizontalRow()
        speedModeRow.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let speedModeLabel = makeLabel("速度模式", size: 11, weight: .regular, color: .secondaryLabelColor)
        speedModeControl = NSSegmentedControl(
            labels: ["实时", "均速"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(onBarSpeedModeChanged(_:))
        )
        speedModeControl.controlSize = .small
        speedModeControl.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        speedModeControl.selectedSegment = barSpeedMode.segmentIndex
        speedModeRow.addArrangedSubview(speedModeLabel)
        speedModeRow.addArrangedSubview(makeSpacer())
        speedModeRow.addArrangedSubview(speedModeControl)
        addFullWidth(speedModeRow, to: stack)

        addFullWidth(makeSeparator(), to: stack)

        // 5. Footer Row
        let footerRow = makeHorizontalRow()
        footerRow.heightAnchor.constraint(equalToConstant: 20).isActive = true

        autoStartCheckbox = NSButton(checkboxWithTitle: "开机自启", target: self, action: #selector(toggleAutoStart))
        autoStartCheckbox.font = NSFont.systemFont(ofSize: 11.5)
        autoStartCheckbox.toolTip = "登录时仅启动状态栏图标，不自动加载模型"

        logButton = makeFooterLinkButton("日志 ▾", action: #selector(showLogMenu(_:)))
        let scriptsButton = makeFooterLinkButton("脚本", action: #selector(revealScripts))
        quitButton = makeFooterLinkButton("退出", action: #selector(quitApp))
        quitButton.toolTip = "停止运行中的模型服务并退出"

        let rightFooter = NSStackView(views: [logButton, scriptsButton, quitButton])
        rightFooter.orientation = .horizontal
        rightFooter.spacing = 8

        footerRow.addArrangedSubview(autoStartCheckbox)
        footerRow.addArrangedSubview(makeSpacer())
        footerRow.addArrangedSubview(rightFooter)
        addFullWidth(footerRow, to: stack)
    }

    // MARK: - UI Factory Helpers

    private func makeHorizontalRow() -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, tabular: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = tabular ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private func makeInlineActionButton(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .mini
        btn.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        return btn
    }

    private func makeModePill(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        return btn
    }

    private func makeFooterLinkButton(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.isBordered = false
        btn.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        btn.contentTintColor = .secondaryLabelColor
        return btn
    }

    private func makeMiniCheckbox(_ title: String, action: Selector) -> NSButton {
        let cb = NSButton(checkboxWithTitle: title, target: self, action: action)
        cb.controlSize = .small
        cb.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        return cb
    }

    private func makeEditIconButton(tag: Int, action: Selector) -> NSButton {
        let btn = HoverRowButton()
        btn.tag = tag
        btn.target = self
        btn.action = action
        btn.toolTip = "自定义名称"
        btn.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "pencil", accessibilityDescription: "自定义名称") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            btn.image = img.withSymbolConfiguration(cfg)
        } else {
            btn.title = "✎"
        }
        btn.contentTintColor = .tertiaryLabelColor
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 18),
            btn.heightAnchor.constraint(equalToConstant: 18)
        ])
        return btn
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    private func makeSpacer() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    private func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.leadingAnchor.constraint(equalTo: stack.leadingAnchor).isActive = true
        view.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
    }

    // MARK: - Popover Toggle & Dismissal

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            updateAutoStartCheckmark()
            pollAll()
            resizePopoverToFit()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            installGlobalClickMonitor()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeGlobalClickMonitor()
    }

    private func installGlobalClickMonitor() {
        removeGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, self.popover.isShown else { return }
            self.popover.performClose(nil)
        }
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    private func updateAutoStartCheckmark() {
        let exists = FileManager.default.fileExists(atPath: launchAgentPath)
        autoStartCheckbox?.state = exists ? .on : .off
    }

    private func makeSymbolImage(_ name: String, color: NSColor, pointSize: CGFloat = 12) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: "AI Studio") else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let configured = base.withSymbolConfiguration(config)
        configured?.isTemplate = false
        return configured
    }

    // MARK: - UI State Sync

    private func updateUI() {
        updateAutoStartCheckmark()

        let currentModelName: String = {
            if case .running(let t) = splashState {
                return t.activeModel.name
            }
            return selectedModel?.name ?? "多模态模型"
        }()

        let splashActive: Bool = (splashState != .stopped)
        let comfyActive: Bool = (comfyState != .stopped)
        let hasAnyTextScript = !textModels.isEmpty
        let hasComfyScript = FileManager.default.fileExists(atPath: comfyScriptPath)

        // 1. Top menu bar button
        let legendSuffix = "\n指示灯：绿=待机 · 蓝=生成/渲染中 · 橙=启动中 · 灰=已停用"
        if let button = statusItem.button {
            if !splashActive && !comfyActive {
                button.image = makeSymbolImage("circle", color: .secondaryLabelColor)
                button.title = showBarName ? " AI" : ""
                button.toolTip = "所有本地模型已停用" + legendSuffix
            } else if splashActive {
                switch splashState {
                case .stopped:
                    break
                case .starting:
                    button.image = makeSymbolImage("circle.fill", color: .systemOrange)
                    if showBarName {
                        button.title = comfyActive ? " 双开…" : " \(selectedModel?.barPrefix ?? "AI")…"
                    } else {
                        button.title = " 启动中"
                    }
                    button.toolTip = "\(currentModelName) 启动中" + legendSuffix
                case .running(let t):
                    let recentLive = t.liveTokPerSec ?? lastLiveTokPerSec ?? t.lastTokPerSec
                    let liveSpd = t.isGenerating
                        ? (t.liveTokPerSec ?? lastLiveTokPerSec ?? (t.avgDecodeTokPerSec > 0 ? t.avgDecodeTokPerSec : nil))
                        : (recentLive ?? (t.avgDecodeTokPerSec > 0 ? t.avgDecodeTokPerSec : nil))
                    let avgSpd: Double? = t.avgDecodeTokPerSec > 0 ? t.avgDecodeTokPerSec : liveSpd

                    let isComfyBusy: Bool = {
                        if case .running(let ct) = comfyState, (ct.queueRunning + ct.queuePending) > 0 { return true }
                        return false
                    }()
                    let isAnyStarting = (comfyState == .starting)
                    let dotColor: NSColor = isAnyStarting ? .systemOrange : ((t.isGenerating || isComfyBusy) ? .systemCyan : .systemGreen)
                    button.image = makeSymbolImage("circle.fill", color: dotColor)

                    if let avg = avgSpd, let live = liveSpd {
                        button.toolTip = String(format: "%@ · 实时 %.1f t/s · 均速 %.1f t/s · %.1fG", t.activeModel.name, live, avg, t.memoryGB) + legendSuffix
                    } else {
                        button.toolTip = String(format: "%@ 运行中 · %.1fG", t.activeModel.name, t.memoryGB) + legendSuffix
                    }

                    let namePart: String? = showBarName ? t.activeModel.barPrefix : nil
                    let speedPart: String? = {
                        guard showBarSpeed else { return nil }
                        switch barSpeedMode {
                        case .live:
                            guard let spd = liveSpd, spd > 0 else { return nil }
                            return t.isGenerating ? String(format: "%.1f t/s", spd) : String(format: "%.0f t/s", spd)
                        case .average:
                            guard let avg = avgSpd, avg > 0 else { return nil }
                            return String(format: "均%.0f t/s", avg)
                        }
                    }()
                    let memPart: String? = {
                        guard showBarMemory else { return nil }
                        if case .running(let ct) = comfyState, comfyActive {
                            return t.memoryGB >= 0.5
                                ? String(format: "%.0f+%.0fG", t.memoryGB, ct.memoryGB)
                                : String(format: "待命+%.0fG", ct.memoryGB)
                        } else if comfyActive {
                            return t.memoryGB >= 0.5
                                ? String(format: "%.0fG+…", t.memoryGB)
                                : "待命+…"
                        } else {
                            return t.memoryGB >= 0.5
                                ? String(format: "%.0fG", t.memoryGB)
                                : "待命"
                        }
                    }()

                    let metrics = [speedPart, memPart].compactMap { $0 }.joined(separator: " · ")
                    if let name = namePart, !metrics.isEmpty {
                        button.title = " \(name) \(metrics)"
                    } else if let name = namePart {
                        button.title = " \(name)"
                    } else if !metrics.isEmpty {
                        button.title = " \(metrics)"
                    } else {
                        button.title = ""
                    }
                }
            } else {
                switch comfyState {
                case .stopped:
                    break
                case .starting:
                    button.image = makeSymbolImage("circle.fill", color: .systemOrange)
                    button.title = showBarName ? " 漫剧…" : " 启动中"
                    button.toolTip = "ComfyUI 启动中" + legendSuffix
                case .running(let ct):
                    let jobs = ct.queueRunning + ct.queuePending
                    button.image = makeSymbolImage("circle.fill", color: jobs > 0 ? .systemCyan : .systemGreen)
                    let namePart: String? = showBarName ? (jobs > 0 ? "渲染" : "漫剧") : nil
                    let memPart: String? = showBarMemory ? String(format: "%.0fG", ct.memoryGB) : nil
                    let combined = [namePart, memPart].compactMap { $0 }.joined(separator: " ")
                    button.title = combined.isEmpty ? "" : " \(combined)"
                    button.toolTip = String(format: "ComfyUI 运行中 · %.1fG", ct.memoryGB) + legendSuffix
                }
            }
        }

        // 2. Popover Header
        var totalGB: Double = 0
        if case .running(let st) = splashState { totalGB += st.memoryGB }
        if case .running(let ct) = comfyState { totalGB += ct.memoryGB }

        if !splashActive && !comfyActive {
            headerDotView.image = makeSymbolImage("circle", color: .secondaryLabelColor, pointSize: 9)
            headerStatusLabel.stringValue = "已停用"
            headerStatusLabel.textColor = .secondaryLabelColor
        } else if (splashState == .starting) || (comfyState == .starting) {
            headerDotView.image = makeSymbolImage("circle.fill", color: .systemOrange, pointSize: 9)
            headerStatusLabel.stringValue = totalGB >= 0.5 ? String(format: "启动中 · %.1fG", totalGB) : "启动中…"
            headerStatusLabel.textColor = .systemOrange
        } else {
            let isBusy: Bool = {
                if case .running(let st) = splashState, st.isGenerating { return true }
                if case .running(let ct) = comfyState, (ct.queueRunning + ct.queuePending) > 0 { return true }
                return false
            }()
            headerDotView.image = makeSymbolImage("circle.fill", color: isBusy ? .systemCyan : .systemGreen, pointSize: 9)
            let prefix = (splashActive && comfyActive) ? "双开" : "运行中"
            headerStatusLabel.stringValue = totalGB >= 0.5 ? String(format: "%@ · %.1fG", prefix, totalGB) : "\(prefix) · 待命"
            headerStatusLabel.textColor = isBusy ? .systemCyan : .secondaryLabelColor
        }

        // 3. Multimodal Model Checkboxes
        for model in textModels {
            guard let cb = textModelCheckboxes[model.id],
                  let lbl = textModelStatusLabels[model.id] else { continue }
            cb.isEnabled = !isSplashTransitioning

            switch splashState {
            case .stopped:
                cb.state = .off
                lbl.stringValue = model.badge
                lbl.textColor = .tertiaryLabelColor

            case .starting:
                let isTarget = (model.id == selectedModelID)
                cb.state = isTarget ? .on : .off
                lbl.stringValue = isTarget ? "启动中…" : model.badge
                lbl.textColor = isTarget ? .systemOrange : .tertiaryLabelColor

            case .running(let t):
                let isThis = (model.id == t.activeModel.id)
                cb.state = isThis ? .on : .off
                if isThis {
                    if t.memoryGB < 0.5 {
                        lbl.stringValue = "待命"
                        lbl.textColor = .systemGreen
                    } else if t.isGenerating, let spd = t.liveTokPerSec ?? lastLiveTokPerSec ?? t.lastTokPerSec {
                        lbl.stringValue = String(format: "%.1fG · %.1f t/s", t.memoryGB, spd)
                        lbl.textColor = .systemCyan
                    } else {
                        lbl.stringValue = String(format: "%.1fG", t.memoryGB)
                        lbl.textColor = .secondaryLabelColor
                    }
                } else {
                    lbl.stringValue = model.badge
                    lbl.textColor = .tertiaryLabelColor
                }
            }
        }

        if case .running(let t) = splashState {
            textWebButton.isEnabled = true
            textFreeButton.isEnabled = !isSplashTransitioning && t.memoryGB >= 0.5

            let recentSpd = lastLiveTokPerSec ?? t.lastTokPerSec
            if t.isGenerating, let liveSpd = t.liveTokPerSec ?? lastLiveTokPerSec {
                if t.avgDecodeTokPerSec > 0 {
                    textTelemetryLabel.stringValue = String(format: "实时 %.1f · 均速 %.1f t/s · 命中 %.0f%%", liveSpd, t.avgDecodeTokPerSec, t.cacheHitRate * 100)
                } else {
                    textTelemetryLabel.stringValue = String(format: "实时 %.1f t/s · 命中 %.0f%%", liveSpd, t.cacheHitRate * 100)
                }
                textTelemetryLabel.textColor = .systemCyan
                textTelemetryLabel.isHidden = false
                textTelemetryLabel.superview?.isHidden = false
            } else if t.avgDecodeTokPerSec > 0 {
                if let recent = recentSpd, recent > 0 {
                    textTelemetryLabel.stringValue = String(format: "实时 %.0f(近) · 均速 %.1f t/s · 命中 %.0f%%", recent, t.avgDecodeTokPerSec, t.cacheHitRate * 100)
                } else {
                    textTelemetryLabel.stringValue = String(format: "实时 -- · 均速 %.1f t/s · 命中 %.0f%%", t.avgDecodeTokPerSec, t.cacheHitRate * 100)
                }
                textTelemetryLabel.textColor = .secondaryLabelColor
                textTelemetryLabel.isHidden = false
                textTelemetryLabel.superview?.isHidden = false
            } else {
                textTelemetryLabel.isHidden = true
                textTelemetryLabel.superview?.isHidden = true
            }
        } else {
            textWebButton.isEnabled = false
            textFreeButton.isEnabled = false
            textTelemetryLabel.isHidden = true
            textTelemetryLabel.superview?.isHidden = true
        }

        // 4. ComfyUI Section
        comfyCheckbox.isEnabled = !isComfyTransitioning && (comfyActive || hasComfyScript)
        switch comfyState {
        case .stopped:
            comfyCheckbox.state = .off
            comfyStatusLabel.stringValue = hasComfyScript ? "已停用" : "未配置"
            comfyStatusLabel.textColor = .tertiaryLabelColor
            comfyWebButton.isEnabled = false
            comfyFreeButton.isEnabled = false

        case .starting:
            comfyCheckbox.state = .on
            comfyStatusLabel.stringValue = "启动中…"
            comfyStatusLabel.textColor = .systemOrange
            comfyWebButton.isEnabled = false
            comfyFreeButton.isEnabled = false

        case .running(let ct):
            comfyCheckbox.state = .on
            let jobs = ct.queueRunning + ct.queuePending
            if jobs > 0 {
                comfyStatusLabel.stringValue = String(format: "队列 %d · %.1fG", jobs, ct.memoryGB)
                comfyStatusLabel.textColor = .systemCyan
            } else {
                comfyStatusLabel.stringValue = String(format: "%.1fG", ct.memoryGB)
                comfyStatusLabel.textColor = .secondaryLabelColor
            }
            comfyWebButton.isEnabled = true
            comfyFreeButton.isEnabled = !isComfyTransitioning
        }

        // 5. Quick Mode Pills & Display Mode
        let anyTransitioning = isSplashTransitioning || isComfyTransitioning
        parallelPill.isEnabled = !anyTransitioning && (hasAnyTextScript || splashActive) && (hasComfyScript || comfyActive)
        qwenOnlyPill.isEnabled = !anyTransitioning && (hasAnyTextScript || splashActive)
        comfyOnlyPill.isEnabled = !anyTransitioning && (hasComfyScript || comfyActive)
        stopAllPill.isEnabled = (splashActive || comfyActive) && !anyTransitioning

        stylePill(parallelPill, active: splashActive && comfyActive)
        stylePill(qwenOnlyPill, active: splashActive && !comfyActive)
        stylePill(comfyOnlyPill, active: !splashActive && comfyActive)
        stylePill(stopAllPill, active: false)

        showBarNameCheckbox?.state = showBarName ? .on : .off
        showBarSpeedCheckbox?.state = showBarSpeed ? .on : .off
        showBarMemoryCheckbox?.state = showBarMemory ? .on : .off
        speedModeControl?.selectedSegment = barSpeedMode.segmentIndex
        speedModeControl?.isEnabled = showBarSpeed

        if popover.isShown {
            resizePopoverToFit()
        }

        let splashInterval: TimeInterval = {
            switch splashState {
            case .running(let t): return t.isGenerating ? 0.35 : 0.7
            case .starting: return 0.7
            case .stopped: return 2.5
            }
        }()
        let comfyInterval: TimeInterval = (comfyState == .stopped) ? 3.5 : 2.0
        scheduleSplashTimer(interval: splashInterval)
        scheduleComfyTimer(interval: comfyInterval)
    }

    @objc private func onBarDisplayOptionChanged(_ sender: NSButton) {
        showBarName = (showBarNameCheckbox.state == .on)
        showBarSpeed = (showBarSpeedCheckbox.state == .on)
        showBarMemory = (showBarMemoryCheckbox.state == .on)
        let defaults = UserDefaults.standard
        defaults.set(showBarName, forKey: showBarNameDefaultsKey)
        defaults.set(showBarSpeed, forKey: showBarSpeedDefaultsKey)
        defaults.set(showBarMemory, forKey: showBarMemoryDefaultsKey)
        updateUI()
    }

    @objc private func onBarSpeedModeChanged(_ sender: NSSegmentedControl) {
        let mode = BarSpeedMode(segmentIndex: sender.selectedSegment)
        barSpeedMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: barSpeedModeDefaultsKey)
        updateUI()
    }

    @objc private func onRenameTextModel(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < textModels.count else { return }
        let model = textModels[idx]

        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "自定义模型名称"
        alert.informativeText = "修改该模型在面板与顶部状态栏中的显示名称："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 58))
        let nameTitle = NSTextField(labelWithString: "面板名称：")
        nameTitle.frame = NSRect(x: 0, y: 34, width: 70, height: 20)
        nameTitle.font = NSFont.systemFont(ofSize: 12)
        let nameField = NSTextField(frame: NSRect(x: 72, y: 32, width: 208, height: 24))
        nameField.stringValue = model.name

        let prefixTitle = NSTextField(labelWithString: "顶栏简称：")
        prefixTitle.frame = NSRect(x: 0, y: 4, width: 70, height: 20)
        prefixTitle.font = NSFont.systemFont(ofSize: 12)
        let prefixField = NSTextField(frame: NSRect(x: 72, y: 2, width: 208, height: 24))
        prefixField.stringValue = model.barPrefix
        prefixField.placeholderString = "留空则自动截取面板名称"

        container.addSubview(nameTitle)
        container.addSubview(nameField)
        container.addSubview(prefixTitle)
        container.addSubview(prefixField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = nameField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        let rawPrefix = prefixField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let newPrefix = rawPrefix.isEmpty
            ? (newName.count <= 8 ? newName : String(newName.prefix(6)))
            : rawPrefix

        textModels[idx].name = newName
        textModels[idx].barPrefix = newPrefix
        textModelCheckboxes[model.id]?.title = newName

        if case .running(var t) = splashState, t.activeModel.id == model.id {
            t.activeModel.name = newName
            t.activeModel.barPrefix = newPrefix
            splashState = .running(t)
        }

        persistTextModelRename(id: model.id, name: newName, barPrefix: newPrefix)
        updateUI()
    }

    @objc private func onRenameMediaModel(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < mediaModels.count else { return }
        let media = mediaModels[idx]

        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "自定义影音模型名称"
        alert.informativeText = "修改该条漫剧影音模型在面板中的名称与说明："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 58))
        let nameTitle = NSTextField(labelWithString: "模型名称：")
        nameTitle.frame = NSRect(x: 0, y: 34, width: 70, height: 20)
        nameTitle.font = NSFont.systemFont(ofSize: 12)
        let nameField = NSTextField(frame: NSRect(x: 72, y: 32, width: 208, height: 24))
        nameField.stringValue = media.name

        let roleTitle = NSTextField(labelWithString: "右侧标签：")
        roleTitle.frame = NSRect(x: 0, y: 4, width: 70, height: 20)
        roleTitle.font = NSFont.systemFont(ofSize: 12)
        let roleField = NSTextField(frame: NSRect(x: 72, y: 2, width: 208, height: 24))
        roleField.stringValue = media.role

        container.addSubview(nameTitle)
        container.addSubview(nameField)
        container.addSubview(roleTitle)
        container.addSubview(roleField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = nameField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        let newRole = roleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        mediaModels[idx].name = newName
        mediaModels[idx].role = newRole
        if idx < mediaNameLabels.count {
            mediaNameLabels[idx].stringValue = newName
        }
        if idx < mediaRoleLabels.count {
            mediaRoleLabels[idx].stringValue = newRole
        }

        persistMediaModelRename()
        updateUI()
    }

    private func persistTextModelRename(id: String, name: String, barPrefix: String) {
        var names = UserDefaults.standard.dictionary(forKey: customTextNamesDefaultsKey) as? [String: String] ?? [:]
        var prefixes = UserDefaults.standard.dictionary(forKey: customTextPrefixesDefaultsKey) as? [String: String] ?? [:]
        names[id] = name
        prefixes[id] = barPrefix
        UserDefaults.standard.set(names, forKey: customTextNamesDefaultsKey)
        UserDefaults.standard.set(prefixes, forKey: customTextPrefixesDefaultsKey)

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configFilePath)),
              var cfg = try? JSONDecoder().decode(AppConfig.self, from: data),
              var models = cfg.models,
              let cfgIdx = models.firstIndex(where: { $0.id == id }) else {
            return
        }
        models[cfgIdx].name = name
        models[cfgIdx].barPrefix = barPrefix
        cfg.models = models
        writeAppConfig(cfg)
    }

    private func persistMediaModelRename() {
        if let encoded = try? JSONEncoder().encode(mediaModels) {
            UserDefaults.standard.set(encoded, forKey: customMediaDefaultsKey)
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configFilePath)),
              var cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return
        }
        cfg.mediaModels = mediaModels
        writeAppConfig(cfg)
    }

    private func writeAppConfig(_ cfg: AppConfig) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let encoded = try? encoder.encode(cfg) else { return }
        try? encoded.write(to: URL(fileURLWithPath: configFilePath), options: .atomic)
    }

    private func stylePill(_ button: NSButton, active: Bool) {
        if active {
            button.bezelColor = .controlAccentColor
            button.contentTintColor = .controlAccentColor
        } else {
            button.bezelColor = nil
            button.contentTintColor = nil
        }
    }

    // MARK: - Polling

    private func scheduleSplashTimer(interval: TimeInterval) {
        if let existing = splashPollTimer, existing.isValid, abs(currentSplashInterval - interval) < 0.04 {
            return
        }
        splashPollTimer?.invalidate()
        currentSplashInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.pollSplashStatus()
        }
        RunLoop.main.add(timer, forMode: .common)
        splashPollTimer = timer
    }

    private func scheduleComfyTimer(interval: TimeInterval) {
        if let existing = comfyPollTimer, existing.isValid, abs(currentComfyInterval - interval) < 0.05 {
            return
        }
        comfyPollTimer?.invalidate()
        currentComfyInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.pollComfyStatus()
        }
        RunLoop.main.add(timer, forMode: .common)
        comfyPollTimer = timer
    }

    private func pollAll() {
        pollSplashStatus()
        pollComfyStatus()
    }

    private func pollSplashStatus() {
        if isPollingSplash { return }
        isPollingSplash = true

        var request = URLRequest(url: statusURL)
        request.timeoutInterval = 1.2
        request.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }

            if error == nil,
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ready = json["ready"] as? Bool,
               ready {
                let instance = json["instance"] as? [String: Any]
                let instanceModel = instance?["model"] as? String
                let memPlan = json["memory_plan"] as? [String: Any]
                let planModel = (memPlan?["model"] as? [String: Any])?["model_name"] as? String
                let activeModel = self.detectModel(from: instanceModel, fallbackModelPath: planModel)

                let memActual = json["memory_actual"] as? [String: Any]
                let gb = (memActual?["current_bytes"] as? Double ?? 0.0) / 1073741824.0

                let httpInfo = json["http"] as? [String: Any]
                let reqInfo = httpInfo?["requests"] as? [String: Any]
                let activeHttp = reqInfo?["active"] as? Int ?? 0
                let activeReqs = json["active_requests"] as? [Any] ?? []
                let isGenerating = (activeHttp > 0) || !activeReqs.isEmpty

                let metrics = json["metrics"] as? [String: Any]
                let decodeOutTokens = metrics?["decode_output_tokens"] as? Double ?? 0.0
                let decodeWallMs = metrics?["decode_wall_ms"] as? Double ?? 0.0
                let avgDecodeTokPerSec = metrics?["decode_tokens_per_second"] as? Double ?? 0.0

                let currentBatch = metrics?["current_decode_batch"] as? [String: Any]
                let currentBatchValid = (currentBatch?["valid"] as? Bool) ?? false
                let currentBatchTokPerSec = currentBatchValid ? (currentBatch?["tokens_per_second"] as? Double ?? 0.0) : 0.0

                let scheduler = json["scheduler"] as? [String: Any]
                let decodeBatches = scheduler?["decode_batches"] as? Double ?? 0.0

                let cache = json["cache"] as? [String: Any]
                let cacheHitRate = cache?["token_hit_rate"] as? Double ?? 0.0

                let lastLogStats: LastDoneStats?
                if decodeOutTokens != self.cachedLogDecodeTokens {
                    self.cachedLogDecodeTokens = decodeOutTokens
                    self.cachedLastDoneStats = self.readLastDoneFromLog()
                    lastLogStats = self.cachedLastDoneStats
                } else {
                    lastLogStats = self.cachedLastDoneStats
                }

                DispatchQueue.main.async {
                    self.isPollingSplash = false
                    if activeModel.id != "external",
                       self.selectedModelID != activeModel.id,
                       !self.isSplashTransitioning {
                        self.saveSelectedModelID(activeModel.id)
                    }

                    var liveTokPerSec: Double? = nil
                    var liveTokPerCycle: Double? = nil

                    if let lastSample = self.decodeSamples.last, decodeOutTokens < lastSample.tokens {
                        self.decodeSamples.removeAll()
                        self.lastLiveTokPerSec = nil
                        self.lastLiveTokPerCycle = nil
                    }

                    let latestSample = DecodeSample(tokens: decodeOutTokens, wallMs: decodeWallMs, batches: decodeBatches)
                    if let prev = self.decodeSamples.last {
                        if decodeOutTokens > prev.tokens {
                            self.decodeSamples.append(latestSample)
                            if self.decodeSamples.count > 3 {
                                self.decodeSamples.removeFirst(self.decodeSamples.count - 3)
                            }
                            let first = self.decodeSamples.first!
                            let dTok = latestSample.tokens - first.tokens
                            let dMs = latestSample.wallMs - first.wallMs
                            let dBat = latestSample.batches - first.batches
                            if dTok > 0, dMs > 0 {
                                liveTokPerSec = dTok / (dMs / 1000.0)
                                self.lastLiveTokPerSec = liveTokPerSec
                                if dBat > 0 {
                                    liveTokPerCycle = dTok / dBat
                                    self.lastLiveTokPerCycle = liveTokPerCycle
                                }
                            }
                        } else if isGenerating {
                            liveTokPerSec = self.lastLiveTokPerSec ?? (currentBatchTokPerSec > 0 ? currentBatchTokPerSec : nil)
                            liveTokPerCycle = self.lastLiveTokPerCycle
                        }
                    } else {
                        self.decodeSamples.append(latestSample)
                        if isGenerating, currentBatchTokPerSec > 0 {
                            liveTokPerSec = currentBatchTokPerSec
                            self.lastLiveTokPerSec = currentBatchTokPerSec
                        }
                    }

                    let telemetry = SplashTelemetry(
                        activeModel: activeModel,
                        memoryGB: gb,
                        isGenerating: isGenerating,
                        decodeOutputTokens: decodeOutTokens,
                        decodeWallMs: decodeWallMs,
                        avgDecodeTokPerSec: avgDecodeTokPerSec,
                        decodeBatches: decodeBatches,
                        currentBatchTokPerSec: currentBatchTokPerSec,
                        cacheHitRate: cacheHitRate,
                        liveTokPerSec: liveTokPerSec,
                        liveTokPerCycle: liveTokPerCycle,
                        lastTokPerSec: lastLogStats?.tokPerSec,
                        lastTokPerCycle: lastLogStats?.tokPerCycle,
                        lastTTFT: lastLogStats?.ttft
                    )
                    self.splashState = .running(telemetry)
                    self.updateUI()
                }
                return
            }

            let processAlive = self.isSplashProcessRunning()
            DispatchQueue.main.async {
                self.isPollingSplash = false
                self.decodeSamples.removeAll()
                self.lastLiveTokPerSec = nil
                self.lastLiveTokPerCycle = nil
                self.cachedLogDecodeTokens = -1
                if processAlive {
                    self.splashState = .starting
                } else {
                    self.managedSplashProcess = nil
                    self.splashState = .stopped
                }
                self.updateUI()
            }
        }.resume()
    }

    private func pollComfyStatus() {
        if isPollingComfy { return }
        isPollingComfy = true

        var qReq = URLRequest(url: comfyQueueURL)
        qReq.timeoutInterval = 1.2
        qReq.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: qReq) { [weak self] data, response, error in
            guard let self = self else { return }

            if error == nil,
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let runningArr = json["queue_running"] as? [Any] ?? []
                let pendingArr = json["queue_pending"] as? [Any] ?? []
                let memGB = self.getComfyMemoryGB()

                DispatchQueue.main.async {
                    self.isPollingComfy = false
                    self.comfyState = .running(ComfyTelemetry(
                        memoryGB: memGB,
                        queueRunning: runningArr.count,
                        queuePending: pendingArr.count
                    ))
                    if self.openComfyWebWhenReady {
                        self.openComfyWebWhenReady = false
                        NSWorkspace.shared.open(self.comfyWebURL)
                    }
                    self.updateUI()
                }
                return
            }

            let processAlive = self.isComfyProcessRunning()
            DispatchQueue.main.async {
                self.isPollingComfy = false
                if processAlive {
                    self.comfyState = .starting
                } else {
                    self.managedComfyProcess = nil
                    self.comfyState = .stopped
                    self.openComfyWebWhenReady = false
                }
                self.updateUI()
            }
        }.resume()
    }

    // MARK: - Process & Log Helpers

    private func getComfyMemoryGB() -> Double {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "pids=$(lsof -t -nP -iTCP:\(comfyPort) -sTCP:LISTEN 2>/dev/null || pgrep -f 'ComfyUI.*main\\.py' 2>/dev/null); [ -n \"$pids\" ] && ps -o rss= -p $(echo $pids | tr ' ' ',') | awk '{s+=$1} END {printf \"%.2f\", s/1048576}' || echo 0"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
            return Double(out) ?? 0.0
        } catch {
            return 0.0
        }
    }

    private func readLastDoneFromLog() -> LastDoneStats? {
        guard let handle = FileHandle(forReadingAtPath: splashLogPath) else { return nil }
        defer { try? handle.close() }

        let fileSize = handle.seekToEndOfFile()
        if fileSize == 0 { return nil }

        let readSize: UInt64 = min(fileSize, 8192)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        for lineSub in lines.reversed() {
            let line = String(lineSub)
            guard line.contains("Done · "), line.contains("tok/s") else { continue }
            guard let tokSec = extractFirstDouble(in: line, pattern: #"([0-9]+(?:\.[0-9]+)?)\s+tok/s"#) else {
                continue
            }
            let tokCycle = extractFirstDouble(in: line, pattern: #"([0-9]+(?:\.[0-9]+)?)\s+tok/cycle"#)
            let ttft = extractFirstString(in: line, pattern: #"TTFT\s+([0-9]+(?:\.[0-9]+)?s)"#)
            return LastDoneStats(tokPerSec: tokSec, tokPerCycle: tokCycle, ttft: ttft)
        }
        return nil
    }

    private func extractFirstDouble(in text: String, pattern: String) -> Double? {
        guard let str = extractFirstString(in: text, pattern: pattern) else { return nil }
        return Double(str)
    }

    private func extractFirstString(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2,
              let capRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[capRange])
    }

    private func isSplashProcessRunning() -> Bool {
        if let proc = managedSplashProcess, proc.isRunning { return true }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        check.arguments = ["-f", "/opt/homebrew/.*splash"]
        check.standardOutput = Pipe()
        check.standardError = Pipe()
        do {
            try check.run()
            check.waitUntilExit()
            return check.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func isComfyProcessRunning() -> Bool {
        if let proc = managedComfyProcess, proc.isRunning { return true }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        check.arguments = ["-f", "ComfyUI.*main\\.py"]
        check.standardOutput = Pipe()
        check.standardError = Pipe()
        do {
            try check.run()
            check.waitUntilExit()
            return check.terminationStatus == 0
        } catch {
            return false
        }
    }

    // MARK: - Checkbox & Row Actions

    @objc private func onTextModelCheckboxToggled(_ sender: NSButton) {
        guard !isSplashTransitioning,
              sender.tag >= 0,
              sender.tag < textModels.count else {
            updateUI()
            return
        }
        let target = textModels[sender.tag]

        if sender.state == .off {
            stopSplash()
        } else {
            saveSelectedModelID(target.id)
            switch splashState {
            case .stopped:
                launchSelectedSplash()
            case .starting:
                isSplashTransitioning = true
                updateUI()
                terminateAllSplash { [weak self] in
                    guard let self = self else { return }
                    self.isSplashTransitioning = false
                    self.splashState = .stopped
                    self.launchSelectedSplash()
                }
            case .running(let t):
                if t.activeModel.id == target.id { return }
                isSplashTransitioning = true
                updateUI()
                terminateAllSplash { [weak self] in
                    guard let self = self else { return }
                    self.isSplashTransitioning = false
                    self.splashState = .stopped
                    self.launchSelectedSplash()
                }
            }
        }
    }

    @objc private func onComfyCheckboxToggled(_ sender: NSButton) {
        guard !isComfyTransitioning else {
            updateUI()
            return
        }
        if sender.state == .off {
            stopComfy()
        } else {
            launchComfy(openWebWhenReady: false)
        }
    }

    @objc private func onMediaModelRowClicked(_ sender: NSButton) {
        switch comfyState {
        case .running:
            NSWorkspace.shared.open(comfyWebURL)
            popover.performClose(nil)
        case .starting:
            openComfyWebWhenReady = true
            popover.performClose(nil)
        case .stopped:
            guard !isComfyTransitioning else { return }
            if !FileManager.default.fileExists(atPath: comfyScriptPath) {
                openConfigDirectory()
                return
            }
            launchComfy(openWebWhenReady: true)
        }
    }

    @objc private func openConfigDirectory() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: "\(configDirPath)/scripts", withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: configDirPath))
        popover.performClose(nil)
    }

    // MARK: - Quick Mode Presets

    @objc private func runParallelMode() {
        if splashState == .stopped, selectedModel != nil {
            launchSelectedSplash()
        }
        if comfyState == .stopped, FileManager.default.fileExists(atPath: comfyScriptPath) {
            launchComfy(openWebWhenReady: false)
        }
    }

    @objc private func runQwenOnlyMode() {
        if comfyState != .stopped {
            stopComfy()
        }
        if splashState == .stopped, selectedModel != nil {
            launchSelectedSplash()
        }
    }

    @objc private func runComfyOnlyMode() {
        if splashState != .stopped {
            stopSplash()
        }
        if comfyState == .stopped, FileManager.default.fileExists(atPath: comfyScriptPath) {
            launchComfy(openWebWhenReady: false)
        }
    }

    @objc private func stopAllServices() {
        if splashState != .stopped {
            stopSplash()
        }
        if comfyState != .stopped {
            stopComfy()
        }
    }

    // MARK: - Splash Lifecycle

    private func launchSelectedSplash() {
        guard !isSplashTransitioning, let model = selectedModel else { return }
        guard FileManager.default.fileExists(atPath: model.scriptPath) else {
            showAlert(title: "找不到启动脚本", message: model.scriptPath)
            return
        }
        isSplashTransitioning = true
        splashState = .starting
        decodeSamples.removeAll()
        lastLiveTokPerSec = nil
        lastLiveTokPerCycle = nil
        cachedLogDecodeTokens = -1
        updateUI()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                try FileManager.default.createDirectory(atPath: self.logDirPath, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: self.splashLogPath) {
                    FileManager.default.createFile(atPath: self.splashLogPath, contents: nil)
                }
                let header = "\n=== [\(ISO8601DateFormatter().string(from: Date()))] Starting \(model.name) ===\n"
                if let handle = FileHandle(forWritingAtPath: self.splashLogPath) {
                    try handle.seekToEnd()
                    if let headerData = header.data(using: .utf8) {
                        handle.write(headerData)
                    }

                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                    proc.arguments = [model.scriptPath]
                    var env = ProcessInfo.processInfo.environment
                    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                    env["HOME"] = self.homeDir
                    proc.environment = env
                    proc.standardOutput = handle
                    proc.standardError = handle
                    proc.terminationHandler = { [weak self] _ in
                        try? handle.close()
                        DispatchQueue.main.async {
                            guard let self = self else { return }
                            self.managedSplashProcess = nil
                            self.pollSplashStatus()
                        }
                    }

                    try proc.run()
                    DispatchQueue.main.async {
                        self.managedSplashProcess = proc
                        self.isSplashTransitioning = false
                        self.splashState = .starting
                        self.updateUI()
                        self.pollSplashStatus()
                    }
                    return
                }
            } catch {
                DispatchQueue.main.async {
                    self.isSplashTransitioning = false
                    self.splashState = .stopped
                    self.updateUI()
                    self.showAlert(title: "启动 \(model.name) 失败", message: error.localizedDescription)
                }
                return
            }

            DispatchQueue.main.async {
                self.isSplashTransitioning = false
                self.splashState = .stopped
                self.updateUI()
            }
        }
    }

    private func stopSplash() {
        guard !isSplashTransitioning else { return }
        isSplashTransitioning = true
        updateUI()

        terminateAllSplash { [weak self] in
            guard let self = self else { return }
            self.isSplashTransitioning = false
            self.splashState = .stopped
            self.updateUI()
        }
    }

    private func terminateAllSplash(completion: @escaping () -> Void) {
        let proc = managedSplashProcess
        managedSplashProcess = nil
        let port = splashPort

        DispatchQueue.global(qos: .userInitiated).async {
            if let proc = proc, proc.isRunning {
                proc.terminate()
            }

            let killer = Process()
            killer.executableURL = URL(fileURLWithPath: "/bin/bash")
            killer.arguments = ["-c", """
                pids=$(lsof -t -nP -iTCP:\(port) -sTCP:LISTEN 2>/dev/null; pgrep -f '/opt/homebrew/.*splash' 2>/dev/null)
                pids=$(echo "$pids" | tr ' ' '\\n' | sort -u | grep -E '^[0-9]+$' || true)
                if [ -n "$pids" ]; then
                    kill -TERM $pids 2>/dev/null || true
                    for i in 1 2 3 4 5 6 7 8 9 10; do
                        sleep 0.5
                        alive=""
                        for p in $pids; do
                            if kill -0 "$p" 2>/dev/null; then
                                alive="$alive $p"
                            fi
                        done
                        if [ -z "$alive" ]; then
                            break
                        fi
                    done
                    if [ -n "$alive" ]; then
                        kill -KILL $alive 2>/dev/null || true
                    fi
                fi
                """]
            try? killer.run()
            killer.waitUntilExit()

            DispatchQueue.main.async {
                completion()
            }
        }
    }

    @objc private func releaseSplashMemory() {
        guard !isSplashTransitioning else { return }
        isSplashTransitioning = true
        updateUI()

        var request = URLRequest(url: releaseURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 10.0

        URLSession.shared.dataTask(with: request) { [weak self] _, _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self = self else { return }
                self.isSplashTransitioning = false
                self.pollSplashStatus()
            }
        }.resume()
    }

    @objc private func openSplashWebUI() {
        NSWorkspace.shared.open(webUIURL)
        popover.performClose(nil)
    }

    // MARK: - ComfyUI Lifecycle

    private func launchComfy(openWebWhenReady: Bool) {
        guard !isComfyTransitioning else { return }
        guard FileManager.default.fileExists(atPath: comfyScriptPath) else {
            showAlert(title: "找不到 ComfyUI 启动脚本", message: comfyScriptPath)
            return
        }
        isComfyTransitioning = true
        openComfyWebWhenReady = openWebWhenReady
        comfyState = .starting
        updateUI()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                try FileManager.default.createDirectory(atPath: self.logDirPath, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: self.comfyLogPath) {
                    FileManager.default.createFile(atPath: self.comfyLogPath, contents: nil)
                }
                let header = "\n=== [\(ISO8601DateFormatter().string(from: Date()))] Starting ComfyUI Studio ===\n"
                if let handle = FileHandle(forWritingAtPath: self.comfyLogPath) {
                    try handle.seekToEnd()
                    if let headerData = header.data(using: .utf8) {
                        handle.write(headerData)
                    }

                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                    proc.arguments = [self.comfyScriptPath]
                    var env = ProcessInfo.processInfo.environment
                    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                    env["HOME"] = self.homeDir
                    proc.environment = env
                    proc.standardOutput = handle
                    proc.standardError = handle
                    proc.terminationHandler = { [weak self] _ in
                        try? handle.close()
                        DispatchQueue.main.async {
                            guard let self = self else { return }
                            self.managedComfyProcess = nil
                            self.openComfyWebWhenReady = false
                            self.pollComfyStatus()
                        }
                    }

                    try proc.run()
                    DispatchQueue.main.async {
                        self.managedComfyProcess = proc
                        self.isComfyTransitioning = false
                        self.comfyState = .starting
                        self.updateUI()
                        self.pollComfyStatus()
                    }
                    return
                }
            } catch {
                DispatchQueue.main.async {
                    self.isComfyTransitioning = false
                    self.comfyState = .stopped
                    self.openComfyWebWhenReady = false
                    self.updateUI()
                    self.showAlert(title: "启动 ComfyUI 失败", message: error.localizedDescription)
                }
                return
            }

            DispatchQueue.main.async {
                self.isComfyTransitioning = false
                self.comfyState = .stopped
                self.openComfyWebWhenReady = false
                self.updateUI()
            }
        }
    }

    private func stopComfy() {
        guard !isComfyTransitioning else { return }
        isComfyTransitioning = true
        openComfyWebWhenReady = false
        updateUI()

        terminateAllComfy { [weak self] in
            guard let self = self else { return }
            self.isComfyTransitioning = false
            self.comfyState = .stopped
            self.updateUI()
        }
    }

    private func terminateAllComfy(completion: @escaping () -> Void) {
        let proc = managedComfyProcess
        managedComfyProcess = nil
        let port = comfyPort

        DispatchQueue.global(qos: .userInitiated).async {
            if let proc = proc, proc.isRunning {
                proc.terminate()
            }

            let killer = Process()
            killer.executableURL = URL(fileURLWithPath: "/bin/bash")
            killer.arguments = ["-c", """
                pids=$(lsof -t -nP -iTCP:\(port) -sTCP:LISTEN 2>/dev/null; pgrep -f 'ComfyUI.*main\\.py' 2>/dev/null)
                pids=$(echo "$pids" | tr ' ' '\\n' | sort -u | grep -E '^[0-9]+$' || true)
                if [ -n "$pids" ]; then
                    kill -TERM $pids 2>/dev/null || true
                    for i in 1 2 3 4 5 6 7 8 9 10; do
                        sleep 0.5
                        alive=""
                        for p in $pids; do
                            if kill -0 "$p" 2>/dev/null; then
                                alive="$alive $p"
                            fi
                        done
                        if [ -z "$alive" ]; then
                            break
                        fi
                    done
                    if [ -n "$alive" ]; then
                        kill -KILL $alive 2>/dev/null || true
                    fi
                fi
                """]
            try? killer.run()
            killer.waitUntilExit()

            DispatchQueue.main.async {
                completion()
            }
        }
    }

    @objc private func freeComfyMemory() {
        guard !isComfyTransitioning else { return }
        isComfyTransitioning = true
        updateUI()

        var request = URLRequest(url: comfyFreeURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = #"{"unload_models":true,"free_memory":true}"#.data(using: .utf8)
        request.timeoutInterval = 10.0

        URLSession.shared.dataTask(with: request) { [weak self] _, _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self = self else { return }
                self.isComfyTransitioning = false
                self.pollComfyStatus()
            }
        }.resume()
    }

    @objc private func openComfyWebUI() {
        NSWorkspace.shared.open(comfyWebURL)
        popover.performClose(nil)
    }

    // MARK: - Footer Actions

    @objc private func showLogMenu(_ sender: NSButton) {
        let logMenu = NSMenu()
        let textLog = NSMenuItem(title: "多模态日志 (splash.log)", action: #selector(openSplashLog), keyEquivalent: "")
        textLog.target = self
        let comfyLog = NSMenuItem(title: "漫剧日志 (comfyui.log)", action: #selector(openComfyLog), keyEquivalent: "")
        comfyLog.target = self
        logMenu.addItem(textLog)
        logMenu.addItem(comfyLog)
        logMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func openSplashLog() {
        openLogFile(at: splashLogPath)
    }

    @objc private func openComfyLog() {
        openLogFile(at: comfyLogPath)
    }

    private func openLogFile(at path: String) {
        try? FileManager.default.createDirectory(atPath: logDirPath, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
        popover.performClose(nil)
    }

    @objc private func revealScripts() {
        let fm = FileManager.default
        var urls = textModels.map { URL(fileURLWithPath: $0.scriptPath) }.filter { fm.fileExists(atPath: $0.path) }
        if fm.fileExists(atPath: comfyScriptPath) {
            urls.append(URL(fileURLWithPath: comfyScriptPath))
        }
        if urls.isEmpty {
            openConfigDirectory()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        popover.performClose(nil)
    }

    @objc private func toggleAutoStart() {
        let exists = FileManager.default.fileExists(atPath: launchAgentPath)
        let uid = getuid()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if exists {
                let bootout = Process()
                bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                bootout.arguments = ["bootout", "gui/\(uid)", self.launchAgentPath]
                try? bootout.run()
                bootout.waitUntilExit()
                try? FileManager.default.removeItem(atPath: self.launchAgentPath)
            } else {
                let plistContent = self.launchAgentPlistXML()
                let dir = (self.launchAgentPath as NSString).deletingLastPathComponent
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try? plistContent.write(toFile: self.launchAgentPath, atomically: true, encoding: .utf8)
                let bootstrap = Process()
                bootstrap.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                bootstrap.arguments = ["bootstrap", "gui/\(uid)", self.launchAgentPath]
                try? bootstrap.run()
                bootstrap.waitUntilExit()
            }
            DispatchQueue.main.async {
                self.updateAutoStartCheckmark()
            }
        }
    }

    private func launchAgentPlistXML() -> String {
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(bundleID)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(appBinaryPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <false/>
            <key>ProcessType</key>
            <string>Interactive</string>
        </dict>
        </plist>
        """
    }

    @objc private func quitApp() {
        popover.performClose(nil)
        let needStopSplash = (splashState != .stopped)
        let needStopComfy = (comfyState != .stopped)
        if !needStopSplash && !needStopComfy {
            NSApp.terminate(nil)
            return
        }
        isSplashTransitioning = needStopSplash
        isComfyTransitioning = needStopComfy
        updateUI()

        let group = DispatchGroup()
        if needStopSplash {
            group.enter()
            terminateAllSplash { group.leave() }
        }
        if needStopComfy {
            group.enter()
            terminateAllComfy { group.leave() }
        }
        group.notify(queue: .main) {
            NSApp.terminate(nil)
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
