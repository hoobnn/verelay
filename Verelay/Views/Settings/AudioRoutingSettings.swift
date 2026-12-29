import AppKit
import CoreAudio
import SwiftUI

/// High-frequency audio choices shown beside the session controls.
struct AudioRoutingSettings: View {
    @Bindable var model: SubtitleModel

    @State private var devices = AudioRoutingDevices()
    @State private var sourceMonitor = AudioSourceMonitor()
    @State private var deviceWatcher: AudioRouteWatcher?
    @State private var isVisible = false
    @State private var isReloading = false
    @State private var revision: UInt64 = 0

    private var feedbackRisk: Bool {
        model.feedbackRisk(inputs: devices.inputs, outputs: devices.outputs,
                           defaultInput: devices.defaultInput, defaultOutput: devices.defaultOutput)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(t("settings.tab.voice"))
                    .font(.App.title)
                Spacer()
                Button(t("settings.voice.refresh"), systemImage: "arrow.clockwise") {
                    reload()
                }
                .controlSize(.small)
                .disabled(isReloading)
                if isReloading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, Theme.spacing20)
            .padding(.vertical, Theme.spacing12)

            Divider()

            Form {
                if model.isRunning {
                    Section {
                        Label(t("ux.audio.locked"), systemImage: "lock")
                            .font(.App.caption).foregroundStyle(.secondary)
                    }
                }
                if model.scope != .localOnly { sourceSection }
                if model.scope != .remoteOnly { inputSection }
                if model.scope != .localOnly { incomingSection }
                if model.scope != .remoteOnly { outgoingSection }
                if model.mode == .translate { voiceCloneSection }
            }
            .formStyle(.grouped)
        }
        .onAppear {
            isVisible = true
            syncSourceMonitor()
            reload(refreshSources: false)
        }
        .onDisappear {
            isVisible = false
            revision &+= 1
            deviceWatcher?.stop()
            deviceWatcher = nil
            sourceMonitor.stop()
        }
        .onChange(of: model.isRunning) { syncSourceMonitor() }
        .onChange(of: model.scope) { syncSourceMonitor() }
        .onChange(of: [model.inputDeviceUID, model.remoteOutputDeviceUID, model.outputDeviceUID]) {
            reload(refreshSources: false)
        }
    }

    private var sourceSection: some View {
        Section {
            LabeledContent(t("settings.audio.source")) {
                AudioSourcePopUp(
                    monitor: sourceMonitor,
                    selection: $model.sourceBundleID,
                    label: t("settings.audio.source")
                )
                .disabled(model.isRunning)
            }
        } header: {
            Text(t("settings.audio.source.section"))
        } footer: {
            Text(t("settings.audio.source.footer"))
                .font(.App.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var inputSection: some View {
        Section {
            Picker(t("settings.voice.input"), selection: $model.inputDeviceUID) {
                Text(t("settings.voice.input.default")).tag("")
                Divider()
                if !model.inputDeviceUID.isEmpty,
                   !devices.inputs.contains(where: { $0.uid == model.inputDeviceUID }) {
                    Text(t("ux.device.unavailable")).tag(model.inputDeviceUID)
                }
                ForEach(devices.inputs) { device in
                    Text(device.isKnownLoopback
                         ? "\(device.name)  ·  \(t("settings.voice.input.loopback"))"
                         : device.name)
                        .tag(device.uid ?? "")
                }
            }
            .disabled(model.isRunning)

            if feedbackRisk {
                Label(t("settings.voice.input.warning"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.App.caption)
                    .foregroundStyle(Theme.pending)
            }

            if model.scope == .both {
                Toggle(t("audio.cancelEcho"), isOn: $model.cancelsEcho)
                    .disabled(model.isRunning)
            }
        } header: {
            Text(t("settings.audio.input.section"))
        } footer: {
            Text(t(model.scope == .both ? "audio.cancelEcho.help" : "settings.audio.input.footer"))
                .font(.App.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var incomingSection: some View {
        Section {
            Picker(t("settings.audio.output"),
                   selection: $model.remoteOutputDeviceUID) {
                Text(t("settings.audio.output.default",
                       devices.defaultOutput?.name ?? t("settings.voice.currentInput.unknown")))
                    .tag("")
                Divider()
                missingOutput(model.remoteOutputDeviceUID)
                outputChoices
            }
            .disabled(model.isRunning)

            AudioVolumeRow(title: t("settings.audio.originalVolume"),
                           model: model, channel: \.remoteOriginalVolume)
            AudioVolumeRow(title: t("settings.audio.translationVolume"),
                           model: model, channel: \.remoteTranslationVolume,
                           disabled: model.mode == .transcribe)
            Toggle(t("audio.duckOriginal"), isOn: $model.ducksOriginal)
                .disabled(model.isRunning || model.mode == .transcribe)
        } header: {
            Text(t("settings.audio.remote.section"))
        } footer: {
            Text(t("settings.audio.remote.footer"))
                .font(.App.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var outgoingSection: some View {
        Section {
            if model.mode == .transcribe {
                Label(t(model.provider.supportsTextOnlyMode
                        ? "settings.voice.transcribe"
                        : "settings.voice.transcribe.alwaysSpeaks"),
                      systemImage: "info.circle")
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            } else if model.scope == .remoteOnly {
                Label(t("settings.voice.remoteOnly"), systemImage: "info.circle")
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }

            Picker(t("settings.audio.output"), selection: $model.outputDeviceUID) {
                Text(t("settings.voice.device.off")).tag("")
                Divider()
                missingOutput(model.outputDeviceUID)
                outputChoices
            }
            .disabled(model.isRunning)

            AudioVolumeRow(title: t("settings.audio.originalVolume"),
                           model: model, channel: \.localOriginalVolume,
                           disabled: model.outputDeviceUID.isEmpty)
            AudioVolumeRow(title: t("settings.audio.translationVolume"),
                           model: model, channel: \.localTranslationVolume,
                           disabled: model.outputDeviceUID.isEmpty
                             || model.mode == .transcribe)

            Picker(t("audio.holdOriginal.shortcut"), selection: $model.holdShortcut) {
                ForEach(HoldShortcut.allCases) { Text($0.label).tag($0) }
            }
            .disabled(model.outputDeviceUID.isEmpty || model.mode == .transcribe)
        } header: {
            Text(t("settings.audio.local.section"))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(t("audio.holdOriginal.help"))
                Text(t("settings.audio.local.footer"))
                Link(t("settings.voice.blackhole"),
                     destination: URL(string: "https://existential.audio/blackhole/")!)
            }
            .font(.App.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var cloneFooterKey: String {
        switch model.provider {
        case .qwen: "settings.voice.clone.footer"
        case .doubao: "settings.voice.clone.footer.doubao"
        case .gemini: "settings.voice.clone.footer.gemini"
        case .openai: "settings.voice.clone.footer.openai"
        }
    }

    private var voiceCloneSection: some View {
        Section {
            Toggle(t("settings.voice.clone"), isOn: $model.clonesVoice)
                .disabled(model.isRunning || model.mode == .transcribe)
        } footer: {
            Text(t(cloneFooterKey))
                .font(.App.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var outputChoices: some View {
        ForEach(devices.outputs) { device in
            Text(device.isKnownLoopback
                 ? "\(device.name)  ·  \(t("settings.voice.device.loopback"))"
                 : device.name)
                .tag(device.uid ?? "")
        }
    }

    @ViewBuilder
    private func missingOutput(_ uid: String) -> some View {
        if !uid.isEmpty, !devices.outputs.contains(where: { $0.uid == uid }) {
            Text(t("ux.device.unavailable")).tag(uid)
        }
    }

    private var shouldMonitorSources: Bool {
        isVisible && !model.isRunning && model.scope != .localOnly
    }

    private func syncSourceMonitor() {
        if shouldMonitorSources {
            sourceMonitor.start()
        } else {
            sourceMonitor.stop()
        }
    }

    private func reload(refreshSources: Bool = true) {
        guard isVisible else { return }
        revision &+= 1
        let token = revision
        isReloading = true
        if shouldMonitorSources {
            if refreshSources { sourceMonitor.refresh() }
        } else {
            Task {
                let passive = await Task.detached(priority: .utility) { AudioSourceApplication.available() }.value
                guard isVisible, !shouldMonitorSources, token == revision else { return }
                sourceMonitor.setPassiveApplications(passive)
            }
        }

        deviceWatcher?.stop()
        let watcher = AudioRouteWatcher()
        deviceWatcher = watcher
        let input = model.inputDeviceUID, remote = model.remoteOutputDeviceUID, local = model.outputDeviceUID
        watcher.observe {
            // Update the picker on every debounced hardware notification:
            // even a newly connected, unselected device belongs in the list.
            let current = AudioRoutingDevices.read()
            DispatchQueue.main.async {
                guard isVisible, revision == token else { return }
                if devices != current { devices = current }
                if isReloading { isReloading = false }
            }
            return current.resolve(input: input, remote: remote, local: local)
        }
    }
}

/// All choices and system defaults from one enumeration per direction.
/// Entries without persistent UIDs must not share the default/off picker tag.
nonisolated struct AudioRoutingDevices: Sendable, Equatable {
    let inputs: [AudioInputDevice]
    let outputs: [AudioOutputDevice]
    let defaultInput: AudioInputDevice?
    let defaultOutput: AudioOutputDevice?

    init(inputs: [AudioInputDevice] = [], outputs: [AudioOutputDevice] = [],
         defaultInputID: AudioDeviceID = 0, defaultOutputID: AudioDeviceID = 0) {
        self.inputs = inputs.filter { $0.uid?.isEmpty == false }
        self.outputs = outputs.filter { $0.uid?.isEmpty == false }
        defaultInput = inputs.first { $0.id == defaultInputID }
        defaultOutput = outputs.first { $0.id == defaultOutputID }
    }

    static func read() -> Self {
        let system = AudioObjectID(kAudioObjectSystemObject)
        // HAL can keep a disconnected device in the list briefly. Match
        // the session's liveness test before offering it or warning about it.
        let inputs = AudioInputDevice.inputs().filter {
            AudioRouteSnapshot.endpoint($0.id, input: true)?.isLive == true
        }
        let outputs = AudioOutputDevice.outputs().filter {
            AudioRouteSnapshot.endpoint($0.id, input: false)?.isLive == true
        }
        return Self(inputs: inputs, outputs: outputs,
                    defaultInputID: AudioObject.value(system, kAudioHardwarePropertyDefaultInputDevice, default: 0),
                    defaultOutputID: AudioObject.value(system, kAudioHardwarePropertyDefaultOutputDevice, default: 0))
    }

    func resolve(input: String, remote: String, local: String) -> AudioRouteSnapshot.Resolution {
        let microphone = input.isEmpty ? defaultInput : inputs.first { $0.uid == input }
        let speaker = remote.isEmpty ? defaultOutput : outputs.first { $0.uid == remote }
        let outgoing = outputs.first { $0.uid == local }
        return .init(input: microphone, remote: speaker, local: outgoing,
                     snapshot: .from(input: microphone, remote: speaker, local: outgoing))
    }
}

/// Native macOS pop-up control for the audio source picker. Observes
/// `AudioSourceMonitor` directly so 10 Hz level updates reach open `NSMenuItem`s
/// during `.eventTracking` without invalidating the enclosing SwiftUI form.
struct AudioSourcePopUp: NSViewRepresentable {
    let monitor: AudioSourceMonitor
    @Binding var selection: String
    let label: String
    @Environment(\.isEnabled) private var isEnabled

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        private struct ClosedSignature: Equatable {
            struct Row: Equatable {
                let bundleID: String
                let name: String
                let badgeKey: String?
            }
            let selectedBundleID: String
            let rows: [Row]
        }

        /// Transparent placeholder matching `levelImage` width so item titles
        /// stay aligned whether an app is silent or actively sounding.
        static let spacerImage = NSImage(size: NSSize(width: 14, height: 14))

        var selection: Binding<String>
        private weak var button: NSPopUpButton?
        private weak var attachedMonitor: AudioSourceMonitor?
        private var standaloneEntries: [AudioSourceEntry] = []
        private var lastClosedSignature: ClosedSignature?
        private var isMenuOpen = false

        init(selection: Binding<String>) {
            self.selection = selection
        }

        private var currentEntries: [AudioSourceEntry] {
            attachedMonitor?.currentEntries ?? standaloneEntries
        }

        func attach(monitor: AudioSourceMonitor, to button: NSPopUpButton) {
            self.button = button
            if attachedMonitor !== monitor {
                attachedMonitor?.onUpdate = nil
                attachedMonitor = monitor
                monitor.onUpdate = { [weak self, weak button] entries in
                    guard let self, let button else { return }
                    self.apply(entries: entries, to: button)
                }
            }
            apply(entries: monitor.currentEntries, to: button)
        }

        @objc func select(_ sender: NSPopUpButton) {
            // Clear any menu-only icon on the newly chosen item immediately so
            // it never flashes on the resting pop-up button.
            sender.selectedItem?.image = nil
            guard let id = sender.selectedItem?.representedObject as? String else { return }
            selection.wrappedValue = id
        }

        func apply(entries: [AudioSourceEntry], to button: NSPopUpButton) {
            self.button = button
            if attachedMonitor == nil { standaloneEntries = entries }

            if isMenuOpen {
                updateOpenMenuItems(in: button, entries: entries)
                return
            }

            let selectedBundleID = selection.wrappedValue
            let signature = ClosedSignature(
                selectedBundleID: selectedBundleID,
                rows: entries.map {
                    ClosedSignature.Row(
                        bundleID: $0.application.bundleID,
                        name: $0.application.name,
                        badgeKey: Self.badgeKey(for: $0)
                    )
                }
            )
            // Pure peak fluctuations are invisible while collapsed; skip menu rebuilds.
            guard signature != lastClosedSignature || button.menu == nil else { return }
            lastClosedSignature = signature
            rebuildMenu(in: button, entries: entries, selectedBundleID: selectedBundleID)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let button else { return }
            updateOpenMenuItems(in: button, entries: currentEntries)
        }

        func menuWillOpen(_ menu: NSMenu) {
            isMenuOpen = true
        }

        func menuDidClose(_ menu: NSMenu) {
            isMenuOpen = false
            // Defer menu mutation out of `menuDidClose`: AppKit forbids mutating
            // items in this callback and dispatches `select(_:)` immediately after.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isMenuOpen, let button = self.button else { return }
                self.lastClosedSignature = nil
                self.apply(entries: self.currentEntries, to: button)
            }
        }

        private func rebuildMenu(
            in button: NSPopUpButton,
            entries: [AudioSourceEntry],
            selectedBundleID: String
        ) {
            let menu = button.menu ?? NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            menu.removeAllItems()

            if !entries.contains(where: { $0.application.bundleID == selectedBundleID }) {
                let fallback = NSMenuItem(
                    title: selectedBundleID, action: nil, keyEquivalent: ""
                )
                fallback.representedObject = selectedBundleID
                menu.addItem(fallback)
                if !entries.isEmpty { menu.addItem(.separator()) }
            }

            for entry in entries {
                let item = NSMenuItem(title: entry.application.name, action: nil, keyEquivalent: "")
                item.representedObject = entry.application.bundleID
                style(item, for: entry, showLevelColumn: false)
                menu.addItem(item)
            }

            if button.menu == nil { button.menu = menu }
            if let index = menu.items.firstIndex(where: { ($0.representedObject as? String) == selectedBundleID }) {
                button.selectItem(at: index)
            }
        }

        private func updateOpenMenuItems(in button: NSPopUpButton, entries: [AudioSourceEntry]) {
            guard let menu = button.menu else { return }
            let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.application.bundleID, $0) })
            let selectedBundleID = selection.wrappedValue
            var existingIDs: Set<String> = []

            for item in menu.items where !item.isSeparatorItem {
                guard let id = item.representedObject as? String else {
                    item.image = Self.spacerImage
                    continue
                }
                existingIDs.insert(id)
                if let entry = byID[id] {
                    if item.title != entry.application.name {
                        item.title = entry.application.name
                    }
                    item.isEnabled = true
                    style(item, for: entry, showLevelColumn: true)
                } else {
                    item.badge = nil
                    item.image = Self.spacerImage
                    item.isEnabled = (id == selectedBundleID)
                }
            }

            let additions = entries.filter { !existingIDs.contains($0.application.bundleID) }
            guard !additions.isEmpty else { return }
            if menu.items.count == 1,
               (menu.items[0].representedObject as? String) == selectedBundleID,
               byID[selectedBundleID] == nil {
                menu.addItem(.separator())
            }
            for entry in additions {
                let item = NSMenuItem(title: entry.application.name, action: nil, keyEquivalent: "")
                item.representedObject = entry.application.bundleID
                style(item, for: entry, showLevelColumn: true)
                menu.addItem(item)
            }
        }

        private func style(_ item: NSMenuItem, for entry: AudioSourceEntry, showLevelColumn: Bool) {
            item.badge = Self.badgeKey(for: entry).map { NSMenuItemBadge(string: t($0)) }
            guard showLevelColumn else {
                item.image = nil
                return
            }
            if case .audible(let peak) = entry.activity {
                item.image = Self.levelImage(for: peak)
            } else {
                item.image = Self.spacerImage
            }
        }

        private static func badgeKey(for entry: AudioSourceEntry) -> String? {
            switch entry.activity {
            case .audible:
                return entry.application.hasActiveInput
                    ? "settings.audio.source.speakingInCall"
                    : "settings.audio.source.speaking"
            case .streamActive:
                return "settings.audio.source.active"
            case .silentStream, .idle:
                return nil
            }
        }

        private static func levelImage(for peak: Float) -> NSImage {
            let decibels = peak > 0 ? 20 * log10(peak) : -120
            let normalized = max(0, min(1, CGFloat((decibels + 55) / 55)))
            let size = NSSize(width: 14, height: 14)
            return NSImage(size: size, flipped: false) { rect in
                let barCount = 3
                let barWidth: CGFloat = 2.5
                let gap: CGFloat = 2
                let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * gap
                let startX = (rect.width - totalWidth) / 2
                let weights: [CGFloat] = [0.65, 1.0, 0.78]
                let minHeight: CGFloat = 3
                let maxHeight: CGFloat = rect.height - 2

                NSColor.systemGreen.setFill()
                for index in 0..<barCount {
                    let level = max(0.18, min(1, normalized * weights[index]))
                    let height = minHeight + (maxHeight - minHeight) * level
                    let x = startX + CGFloat(index) * (barWidth + gap)
                    let y = (rect.height - height) / 2
                    let barRect = NSRect(x: x, y: y, width: barWidth, height: height)
                    NSBezierPath(roundedRect: barRect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
                }
                return true
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        control.alignment = .right
        control.target = context.coordinator
        control.action = #selector(Coordinator.select(_:))
        control.menu?.delegate = context.coordinator
        control.menu?.autoenablesItems = false
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.attach(monitor: monitor, to: control)
        control.isEnabled = isEnabled
        control.setAccessibilityLabel(label)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton,
                     context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        let width = proposal.width.map { min(intrinsic.width, $0) } ?? intrinsic.width
        return CGSize(width: width, height: intrinsic.height)
    }
}

private struct AudioVolumeRow: View {
    let title: String
    @Bindable var model: SubtitleModel
    let channel: ReferenceWritableKeyPath<SubtitleModel, Double>
    var disabled = false

    var body: some View {
        let value = model[keyPath: channel]
        HStack(spacing: 12) {
            Text(title)
                .frame(width: 120, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    model.toggleMute(channel)
                } label: {
                    Image(systemName: value == 0 ? "speaker.slash.fill" : "speaker.wave.2")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help(t(value == 0 ? "ux.unmute" : "ux.mute"))
                .accessibilityLabel(title + " · " + t(value == 0 ? "ux.unmute" : "ux.mute"))
                AlignedSlider(value: $model[dynamicMember: channel], range: 0...2, step: 0.05, label: title)
                    .accessibilityLabel(title)
                    .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
                    .frame(minWidth: 130, maxWidth: .infinity)
                Text(value, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 32)
        .disabled(disabled)
        .accessibilityElement(children: .contain)
    }
}
