import Cocoa
import QuartzCore

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let reader = AccelerometerReader()
    private let dsp = SignalProcessor()
    private let trackpad = TrackpadSynth()
    private let speakerTap = SpeakerTap()
    private let speakerPlayer = SpeakerExperimentPlayer()
    private var uiTimer: Timer?
    private var keyMonitor: Any?
    private var displayLink: CADisplayLink?
    private var lastHeavyTick: Double = 0
    private var rawWave = [Float](repeating: 0, count: 1000)
    private var cleanWave = [Float](repeating: 0, count: 1000)
    private var frameCount = 0
    private var fpsWindowStart: Double = 0
    private var measuredFps: Double = 0

    @objc private func onDisplayFrame(_ link: CADisplayLink) {
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        if !visible { return }
        let now = ProcessInfo.processInfo.systemUptime
        frameCount += 1
        if fpsWindowStart == 0 { fpsWindowStart = now }
        if now - fpsWindowStart >= 2.0 {
            measuredFps = Double(frameCount) / (now - fpsWindowStart)
            appLog(String(format: "FPS: %.1f", measuredFps))
            frameCount = 0; fpsWindowStart = now
        }
        // Waveforms every display frame (continuous scroll)
        dsp.copyWaveforms(raw: &rawWave, clean: &cleanWave)
        waveformView.samplesMg = rawWave
        waveformView.needsDisplay = true
        cleanWaveformView.samplesMg = cleanWave
        cleanWaveformView.externalMaxMg = (sameScaleCheckbox.state == .on) ? waveformView.smoothMaxMg : nil
        cleanWaveformView.needsDisplay = true
        // Immediate detector meter & badge update on every display frame in Fast mode
        let fastInfo = dsp.latestFastDetector()
        if fastInfo.mode == .fast {
            updateDetectorBadge(score: fastInfo.snap.score, detected: fastInfo.snap.detected, isRecording: fastInfo.isRecording)
        }
        // Spectrogram/FFT/labels at 25 Hz (legacy detector timing also depends on it)
        if now - lastHeavyTick >= 0.04 {
            lastHeavyTick = now
            tickUI()
        }
    }

    // Top status
    private let statusDot = NSTextField(labelWithString: "●")
    private let statusLabel = NSTextField(labelWithString: "Starting accelerometer...")
    private let recCountLabel = NSTextField(labelWithString: "Recordings: 0")

    // Waveforms + spectra
    private let waveformView = WaveformView()
    private let cleanWaveformView = WaveformView()
    private let sameScaleCheckbox = NSButton(checkboxWithTitle: "Lock same scale", target: nil, action: nil)
    private let spectrogramView = SpectrogramView()
    private let bandBarsView = BandBarsView()

    // Cancellation panel
    private let l1Checkbox = NSButton(checkboxWithTitle: "Layer 1: Speaker Reference Cancellation (CoreAudio Tap + 128-tap NLMS)", target: nil, action: nil)
    private let l1Readout = NSTextField(labelWithString: "Off")
    private let l2Checkbox = NSButton(checkboxWithTitle: "Layer 2: Own-Haptics Cancellation (TrackpadSynth ref + 128-tap NLMS)", target: nil, action: nil)
    private let l2Readout = NSTextField(labelWithString: "Off  (built-in test haptic)")
    private let l3Checkbox = NSButton(checkboxWithTitle: "Layer 3: Background Noise Reduction (STFT Wiener — lowers steady floor, not uncorrelated self-noise)", target: nil, action: nil)
    private let l3Readout = NSTextField(labelWithString: "Uncalibrated")
    private let calButton = NSButton(title: "Calibrate (keep still 5 s)", target: nil, action: nil)
    private let testHapticButton = NSButton(title: "Test Haptic (5 s quiet)", target: nil, action: nil)
    private let experimentButton = NSButton(title: "Experiment: 8 s Speaker Sweep (plays audio — keep volume low)", target: nil, action: nil)
    private let csvExtraCheckbox = NSButton(checkboxWithTitle: "Include cleaned & ref channels in CSV", target: nil, action: nil)
    private let cancelSummaryLabel = NSTextField(labelWithString: "15–100 Hz Raw: -- mg  →  Cleaned: -- mg  (0.0 dB removed)")

    // Detector
    private let detectorMeter = MeterBarView()
    private let detectorScoreLabel = NSTextField(labelWithString: "0%")
    private let detectedBadge = NSTextField(labelWithString: "IDLE")
    private let detectorModeControl = NSSegmentedControl(labels: ["Fast (~0.15s)", "Legacy (~2.2s)"], trackingMode: .selectOne, target: nil, action: nil)
    private let detectorDetailLabel = NSTextField(labelWithString: "15–95 Hz: -- mg | Crest: -- | Env CV: -- | Activity: --% | Not-Impact: --%")
    private let hapticCheckbox = NSButton(checkboxWithTitle: "Gentle haptic tick on detect (off during recording)", target: nil, action: nil)
    private var lastHapticTime: Double = 0

    // Recording toolbar
    private let recBannerLabel = NSTextField(labelWithString: "Click a label above (or press 1–7) to record 8.0 s of raw 3-axis accelerometer data")
    private let recProgress = NSProgressIndicator()
    private let cancelRecButton = NSButton(title: "Cancel (Esc)", target: nil, action: nil)
    private let lastSavedLabel = NSTextField(labelWithString: "Saved files go to ~/Documents/MacSeismograph/recordings/")
    private var labelButtons: [NSButton] = []
    private var recordingsCount = 0

    private let recordClasses: [(title: String, slug: String)] = [
        ("Idle", "idle"),
        ("Scratch lid", "scratch-lid"),
        ("Rub lid (fingertips)", "rub-lid"),
        ("Typing", "typing"),
        ("Tap/slap", "tap-slap"),
        ("Desk bump", "desk-bump"),
        ("Walking/carrying", "walking-carrying")
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        appLog("MacSeismograph v0.2 launching (PID \(ProcessInfo.processInfo.processIdentifier))")
        buildWindow()
        refreshRecordingsCount()

        speakerTap.onSamples = { [weak self] batch in
            self?.dsp.cancellation.spkRef.pushBatch(batch)
        }

        dsp.onRecordingFinished = { [weak self] res in
            guard let self = self else { return }
            self.refreshRecordingsCount()
            self.lastSavedLabel.stringValue = String(
                format: "Saved: %@ (%d samples, %.2f s, %.1f Hz)",
                res.url.lastPathComponent, res.sampleCount, res.durationSec, res.sampleRate
            )
            self.setButtonsEnabled(true)
        }

        reader.onSample = { [weak self] t, x, y, z in
            self?.dsp.ingest(t: t, x: x, y: y, z: z)
        }

        if !reader.start() {
            statusDot.textColor = .systemRed
            statusLabel.stringValue = "Failed to open Apple SPU accelerometer (see /tmp/macseismograph.log)"
        }

        if let cv = window.contentView {
            let dl = cv.displayLink(target: self, selector: #selector(onDisplayFrame(_:)))
            dl.add(to: .main, forMode: .common)
            displayLink = dl
        }

        NSApp.activate(ignoringOtherApps: true)

        if CommandLine.arguments.contains("--layers-on") {
            l1Checkbox.state = .on; toggleLayer1()
            l2Checkbox.state = .on; toggleLayer2()
            l3Checkbox.state = .on; toggleLayer3()
            dsp.startLayer3Calibration(seconds: 4.0)
        }
        if CommandLine.arguments.contains("--benchmark") {
            runBenchmark()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        uiTimer?.invalidate(); displayLink?.invalidate()
        speakerPlayer.stop()
        speakerTap.stop()
        trackpad.cancel()
        reader.stop()
        appLog("MacSeismograph exiting")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildWindow() {
        let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let w = min(1060, vis.width - 40)
        let h = min(920, vis.height - 20)
        window = NSWindow(
            contentRect: NSRect(x: vis.minX + 20, y: vis.maxY - h, width: w, height: h),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "MacSeismograph"
        window.contentMinSize = NSSize(width: min(920, vis.width - 40), height: min(460, vis.height - 20))
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)

        let root = NSView()
        window.contentView = root

        // ===== Fixed top toolbar: 7 record buttons + recording status =====
        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.distribution = .fillEqually
        btnRow.spacing = 6
        for (idx, item) in recordClasses.enumerated() {
            let btn = NSButton(title: "\(idx + 1) \(item.title)", target: self, action: #selector(recordLabelClicked(_:)))
            btn.tag = idx
            btn.bezelStyle = .rounded
            btn.keyEquivalent = "\(idx + 1)"
            btn.keyEquivalentModifierMask = []
            btn.toolTip = "Record 8 s as \(item.title) (key \(idx + 1))"
            labelButtons.append(btn)
            btnRow.addArrangedSubview(btn)
        }

        recBannerLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        recBannerLabel.lineBreakMode = .byTruncatingTail
        recBannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        recProgress.isIndeterminate = false
        recProgress.minValue = 0; recProgress.maxValue = 1
        recProgress.isHidden = true
        cancelRecButton.target = self
        cancelRecButton.action = #selector(cancelRecordingClicked)
        cancelRecButton.bezelStyle = .rounded
        cancelRecButton.isHidden = true
        let recStatusRow = NSStackView(views: [recBannerLabel, recProgress, cancelRecButton])
        recStatusRow.orientation = .horizontal
        recStatusRow.alignment = .centerY
        recStatusRow.spacing = 8
        recProgress.widthAnchor.constraint(equalToConstant: 160).isActive = true

        let toolbar = NSStackView(views: [btnRow, recStatusRow])
        toolbar.orientation = .vertical
        toolbar.alignment = .leading
        toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 8, right: 14)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        btnRow.widthAnchor.constraint(equalTo: toolbar.widthAnchor, constant: -28).isActive = true
        recStatusRow.widthAnchor.constraint(equalTo: toolbar.widthAnchor, constant: -28).isActive = true

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false

        // ===== Scrollable body =====
        statusDot.font = .systemFont(ofSize: 14, weight: .bold)
        statusDot.textColor = .systemYellow
        statusLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        recCountLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let openFolderBtn = NSButton(title: "Open Recordings Folder", target: self, action: #selector(openRecordingsFolder))
        openFolderBtn.bezelStyle = .rounded
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let topBar = NSStackView(views: [statusDot, statusLabel, spacer, recCountLabel, openFolderBtn])
        topBar.orientation = .horizontal; topBar.alignment = .centerY; topBar.spacing = 8

        waveformView.titleText = "Raw Linear Accel Magnitude (gravity removed, ~5 s)"
        waveformView.traceColor = NSColor(calibratedRed: 0.22, green: 0.85, blue: 0.96, alpha: 1.0)
        cleanWaveformView.titleText = "Cleaned Linear Accel Magnitude (after active cancellation layers)"
        cleanWaveformView.traceColor = NSColor(calibratedRed: 0.28, green: 0.95, blue: 0.56, alpha: 1.0)

        for v in [waveformView, cleanWaveformView, spectrogramView, bandBarsView, detectorMeter] as [NSView] {
            v.wantsLayer = true
            v.layer?.masksToBounds = true
        }
        waveformView.heightAnchor.constraint(equalToConstant: 115).isActive = true
        cleanWaveformView.heightAnchor.constraint(equalToConstant: 115).isActive = true

        sameScaleCheckbox.state = .on
        let waveHeaderRow = NSStackView(views: [cancelSummaryLabel, NSView(), sameScaleCheckbox])
        waveHeaderRow.orientation = .horizontal; waveHeaderRow.alignment = .centerY
        cancelSummaryLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        cancelSummaryLabel.textColor = NSColor(calibratedRed: 0.45, green: 0.95, blue: 0.65, alpha: 1.0)

        let midRow = NSStackView(views: [spectrogramView, bandBarsView])
        midRow.orientation = .horizontal; midRow.distribution = .fill; midRow.spacing = 10
        midRow.heightAnchor.constraint(equalToConstant: 165).isActive = true
        spectrogramView.widthAnchor.constraint(equalTo: midRow.widthAnchor, multiplier: 0.56, constant: -5).isActive = true

        // ===== Cancellation Panel =====
        let cancelTitle = NSTextField(labelWithString: "Noise & Vibration Cancellation Layers (15–100 Hz dB removed over last ~3 s)")
        cancelTitle.font = .systemFont(ofSize: 12, weight: .semibold)

        l1Checkbox.target = self; l1Checkbox.action = #selector(toggleLayer1)
        l2Checkbox.target = self; l2Checkbox.action = #selector(toggleLayer2)
        l3Checkbox.target = self; l3Checkbox.action = #selector(toggleLayer3)
        for lbl in [l1Readout, l2Readout, l3Readout] {
            lbl.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            lbl.textColor = .secondaryLabelColor
            lbl.alignment = .right
        }
        let l1Row = NSStackView(views: [l1Checkbox, NSView(), l1Readout])
        let l2Row = NSStackView(views: [l2Checkbox, NSView(), l2Readout])
        let l3Row = NSStackView(views: [l3Checkbox, NSView(), l3Readout])
        for row in [l1Row, l2Row, l3Row] { row.orientation = .horizontal; row.alignment = .centerY }

        calButton.target = self; calButton.action = #selector(calibrateClicked); calButton.bezelStyle = .rounded
        testHapticButton.target = self; testHapticButton.action = #selector(testHapticClicked); testHapticButton.bezelStyle = .rounded
        experimentButton.target = self; experimentButton.action = #selector(experimentClicked); experimentButton.bezelStyle = .rounded
        csvExtraCheckbox.state = .on
        csvExtraCheckbox.target = self; csvExtraCheckbox.action = #selector(toggleCSVExtra)

        let actionRow = NSStackView(views: [calButton, testHapticButton, experimentButton, NSView(), csvExtraCheckbox])
        actionRow.orientation = .horizontal; actionRow.alignment = .centerY; actionRow.spacing = 8

        let cancelSep = NSBox(); cancelSep.boxType = .separator

        // ===== Scratch / Rub Detector =====
        let detTitle = NSTextField(labelWithString: "Scratch / Rub Detector")
        detTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        detectorModeControl.selectedSegment = 0
        detectorModeControl.controlSize = .small
        detectorModeControl.target = self
        detectorModeControl.action = #selector(detectorModeChanged)
        let detSpacer = NSView(); detSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let detHeader = NSStackView(views: [detTitle, detSpacer, detectorModeControl])
        detHeader.orientation = .horizontal; detHeader.alignment = .centerY
        detectorScoreLabel.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
        detectorScoreLabel.alignment = .right
        detectedBadge.font = .monospacedSystemFont(ofSize: 12, weight: .bold)
        detectedBadge.wantsLayer = true
        detectedBadge.layer?.cornerRadius = 6
        detectedBadge.layer?.backgroundColor = NSColor(calibratedWhite: 0.22, alpha: 1.0).cgColor
        detectedBadge.textColor = NSColor(calibratedWhite: 0.65, alpha: 1.0)
        detectedBadge.alignment = .center
        detectorDetailLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detectorDetailLabel.textColor = .secondaryLabelColor
        detectorDetailLabel.lineBreakMode = .byTruncatingTail
        detectorDetailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hapticCheckbox.state = .off
        detectorMeter.heightAnchor.constraint(equalToConstant: 18).isActive = true
        detectorScoreLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        detectedBadge.widthAnchor.constraint(equalToConstant: 100).isActive = true
        let detTop = NSStackView(views: [detectorMeter, detectorScoreLabel, detectedBadge])
        detTop.orientation = .horizontal; detTop.alignment = .centerY; detTop.spacing = 10
        let spacer2 = NSView(); spacer2.setContentHuggingPriority(.init(1), for: .horizontal)
        let detBot = NSStackView(views: [detectorDetailLabel, spacer2, hapticCheckbox])
        detBot.orientation = .horizontal; detBot.alignment = .centerY

        lastSavedLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        lastSavedLabel.textColor = .secondaryLabelColor

        let content = FlippedView()
        let stack = NSStackView(views: [
            topBar, waveformView, waveHeaderRow, cleanWaveformView, midRow,
            cancelTitle, l1Row, l2Row, l3Row, actionRow, cancelSep,
            detHeader, detTop, detBot, lastSavedLabel
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        content.translatesAutoresizingMaskIntoConstraints = false
        for v in [topBar, waveformView, waveHeaderRow, cleanWaveformView, midRow, l1Row, l2Row, l3Row, actionRow, cancelSep, detHeader, detTop, detBot] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = content

        root.addSubview(toolbar)
        root.addSubview(sep)
        root.addSubview(scroll)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: root.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sep.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: sep.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            if ev.keyCode == 53 { self.cancelRecordingClicked(); return nil }
            return ev
        }

        window.makeKeyAndOrderFront(nil)
        appLog("Window frame \(window.frame) on visibleFrame \(vis)")
    }

    private func tickUI() {
        // Save battery: skip all view rendering & FFT snapshot work when minimized or hidden!
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        if !visible { return }

        let snap = dsp.computeSnapshot()
        let cs = snap.cancelStats

        if snap.streaming {
            statusDot.textColor = .systemGreen
            statusLabel.stringValue = String(
                format: "Streaming %.1f Hz  |  %.0f fps  |  CPU: %.1f%%  |  RMS: %.2f mg  |  Peak: %.2f mg",
                snap.sampleRate, measuredFps, snap.cpuPercent, snap.currentRmsMg, snap.currentPeakMg
            )
        } else {
            statusDot.textColor = .systemOrange
            statusLabel.stringValue = "Waiting for accelerometer samples..."
        }


        cancelSummaryLabel.stringValue = String(
            format: "15–100 Hz Raw: %.2f mg  →  Cleaned: %.2f mg  (%+.1f dB removed)",
            cs.raw15to100Mg, cs.l3ResidualMg, cs.totalRemovedDb
        )

        spectrogramView.columns = snap.spectrogramCols
        spectrogramView.sampleRate = snap.sampleRate
        spectrogramView.needsDisplay = true

        bandBarsView.bandMg = snap.bandRmsMg
        bandBarsView.cleanBandMg = snap.cleanBandRmsMg
        bandBarsView.needsDisplay = true

        // Layer readouts
        if cs.l1Enabled {
            let freezeTag = cs.l1Frozen ? " [FROZEN]" : ""
            l1Readout.stringValue = String(format: "%@ | %+.1f dB | res %.2f mg%@",
                                           speakerTap.status, cs.l1RemovedDb, cs.l1ResidualMg, freezeTag)
        } else {
            l1Readout.stringValue = "Off"
        }

        if cs.l2Enabled {
            let freezeTag = cs.l2Frozen ? " [FROZEN]" : ""
            l2Readout.stringValue = String(format: "%+.1f dB | res %.2f mg%@",
                                           cs.l2RemovedDb, cs.l2ResidualMg, freezeTag)
        } else {
            l2Readout.stringValue = "Off"
        }

        if cs.l3Calibrating {
            l3Readout.stringValue = String(format: "Calibrating… %.1f s left (keep still)", cs.l3CalRemaining)
            calButton.isEnabled = false
        } else {
            calButton.isEnabled = true
            if cs.l3Enabled && cs.l3Calibrated {
                l3Readout.stringValue = String(format: "%+.1f dB | res %.2f mg", cs.l3RemovedDb, cs.l3ResidualMg)
            } else if cs.l3Calibrated {
                l3Readout.stringValue = "Calibrated (Off)"
            } else {
                l3Readout.stringValue = "Uncalibrated — click Calibrate"
            }
        }

        updateDetectorBadge(score: snap.scratchScore, detected: snap.scratchDetected, isRecording: snap.isRecording)
        if snap.detectorMode == .fast {
            let f = snap.fastSnap
            let vetoTag = f.vetoActive ? "  [IMPACT VETO]" : ""
            detectorDetailLabel.stringValue = String(
                format: "15–95 Hz: %.2f mg  |  Crest: %.2f  |  Env CV: %.2f  |  Activity: %.0f%%  |  Not-Impact: %.0f%%%@",
                f.bpRmsMg, f.crest, f.subBlockCV, f.pActivity * 100.0, f.pNotImpact * 100.0, vetoTag
            )
        } else {
            detectorDetailLabel.stringValue = String(
                format: "30–300 Hz: %.2f mg  |  Crest: %.2f  |  Mod 2–6 Hz: %.0f%%  |  Duty: %.0f%%",
                snap.scratchBandMg, snap.crestFactor, snap.modRatio2to6Hz * 100.0, snap.dutyCycle * 100.0
            )
        }

        if snap.isRecording {
            recBannerLabel.stringValue = String(format: "● RECORDING NOW: %@  —  %.1f s left", snap.recordingLabel, snap.recordingRemaining)
            recBannerLabel.textColor = .systemRed
            recProgress.isHidden = false
            recProgress.doubleValue = snap.recordingProgress
            cancelRecButton.isHidden = false
        } else {
            recBannerLabel.stringValue = "Click a label above (or press 1–7) to record 8.0 s of raw 3-axis accelerometer data"
            recBannerLabel.textColor = .labelColor
            recProgress.isHidden = true
            cancelRecButton.isHidden = true
        }
    }

    private func updateDetectorBadge(score: Double, detected: Bool, isRecording: Bool) {
        detectorMeter.score = score
        detectorMeter.detected = detected
        detectorMeter.needsDisplay = true
        detectorScoreLabel.stringValue = String(format: "%3.0f%%", score * 100.0)
        if detected {
            detectedBadge.stringValue = "DETECTED!"
            detectedBadge.layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.65, blue: 0.30, alpha: 1.0).cgColor
            detectedBadge.textColor = .white
            if hapticCheckbox.state == .on && !isRecording {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastHapticTime > 0.65 {
                    lastHapticTime = now
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
        } else {
            detectedBadge.stringValue = "IDLE"
            detectedBadge.layer?.backgroundColor = NSColor(calibratedWhite: 0.22, alpha: 1.0).cgColor
            detectedBadge.textColor = NSColor(calibratedWhite: 0.65, alpha: 1.0)
        }
    }

    @objc private func detectorModeChanged() {
        let mode: DetectorMode = (detectorModeControl.selectedSegment == 1) ? .legacy : .fast
        dsp.setDetectorMode(mode)
    }

    @objc private func toggleLayer1() {
        let on = (l1Checkbox.state == .on)
        if on {
            _ = speakerTap.start()
        } else {
            speakerTap.stop()
        }
        dsp.setLayerEnabled(layer: 1, enabled: on)
    }

    @objc private func toggleLayer2() {
        dsp.setLayerEnabled(layer: 2, enabled: l2Checkbox.state == .on)
    }

    @objc private func toggleLayer3() {
        let on = (l3Checkbox.state == .on)
        dsp.setLayerEnabled(layer: 3, enabled: on)
        if on && !dsp.getCancellationStats().l3Calibrated && !dsp.getCancellationStats().l3Calibrating {
            dsp.startLayer3Calibration(seconds: 5.0)
        }
    }

    @objc private func calibrateClicked() {
        dsp.startLayer3Calibration(seconds: 5.0)
    }

    @objc private func testHapticClicked() {
        testHapticButton.isEnabled = false
        trackpad.playTestHaptic(durationSec: 5.0, level: 0.18, onRefBatch: { [weak self] batch in
            self?.dsp.cancellation.hapRef.pushBatch(batch)
        }, onComplete: { [weak self] in
            self?.testHapticButton.isEnabled = true
        })
    }

    @objc private func experimentClicked() {
        experimentButton.isEnabled = false
        speakerPlayer.playSweep(durationSec: 8.0, gain: 0.28, onDirectRefBatch: { [weak self] batch in
            guard let self else { return }
            // Only feed direct sweep ref if CoreAudio tap is not delivering non-zero audio
            if !self.speakerTap.hasAudio {
                self.dsp.cancellation.spkRef.pushBatch(batch)
            }
        }, onComplete: { [weak self] in
            self?.experimentButton.isEnabled = true
        })
    }

    @objc private func toggleCSVExtra() {
        dsp.includeExtraCSVColumns = (csvExtraCheckbox.state == .on)
    }

    @objc private func recordLabelClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < recordClasses.count else { return }
        let item = recordClasses[idx]
        setButtonsEnabled(false)
        dsp.startRecording(label: item.title, slug: item.slug)
    }

    @objc private func cancelRecordingClicked() {
        dsp.cancelRecording()
        setButtonsEnabled(true)
    }

    @objc private func openRecordingsFolder() {
        NSWorkspace.shared.open(dsp.recordingsDir)
    }

    private func setButtonsEnabled(_ enabled: Bool) {
        for btn in labelButtons { btn.isEnabled = enabled }
    }

    private func refreshRecordingsCount() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dsp.recordingsDir.path)) ?? []
        recordingsCount = files.filter { $0.hasSuffix(".csv") }.count
        recCountLabel.stringValue = "Recordings: \(recordingsCount)"
    }

    /// Automated quiet benchmark (--benchmark): measures Layer 3 idle floor, Layer 2 haptic cancellation,
    /// and Layer 1 speaker sweep cancellation at low volume, logging exact 15-100 Hz metrics.
    private func runBenchmark() {
        appLog("BENCHMARK: starting automated quiet cancellation benchmark")
        // Phase 1 (t=4s): Idle raw baseline
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self else { return }
            let s = self.dsp.getCancellationStats()
            appLog(String(format: "BENCH_IDLE_RAW: 15-100Hz=%.3f mg", s.raw15to100Mg))
            self.dsp.startLayer3Calibration(seconds: 5.0)
            self.l3Checkbox.state = .on
            self.dsp.setLayerEnabled(layer: 3, enabled: true)
        }
        // Phase 2 (t=13.5s): Idle after Layer 3
        DispatchQueue.main.asyncAfter(deadline: .now() + 13.5) { [weak self] in
            guard let self else { return }
            let s = self.dsp.getCancellationStats()
            appLog(String(format: "BENCH_IDLE_L3: raw=%.3f mg | afterL3=%.3f mg | removed=%.2f dB",
                          s.raw15to100Mg, s.l3ResidualMg, s.l3RemovedDb))
            // Turn off L3, turn on L2, run quiet test haptic
            self.l3Checkbox.state = .off
            self.dsp.setLayerEnabled(layer: 3, enabled: false)
            self.l2Checkbox.state = .on
            self.dsp.setLayerEnabled(layer: 2, enabled: true)
            self.testHapticClicked()
        }
        // Phase 3 (t=18.2s): Measure Layer 2 near end of 5s haptic burst
        DispatchQueue.main.asyncAfter(deadline: .now() + 18.2) { [weak self] in
            guard let self else { return }
            let s = self.dsp.getCancellationStats()
            appLog(String(format: "BENCH_HAPTIC_L2: raw=%.3f mg | afterL2=%.3f mg | removed=%.2f dB | frozen=%@",
                          s.raw15to100Mg, s.l2ResidualMg, s.l2RemovedDb, s.l2Frozen ? "yes" : "no"))
        }
        // Phase 4 (t=20.0s): Turn off L2, turn on L1 (CoreAudio tap), run quiet 8s speaker sweep
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            guard let self else { return }
            self.l2Checkbox.state = .off
            self.dsp.setLayerEnabled(layer: 2, enabled: false)
            self.l1Checkbox.state = .on
            self.toggleLayer1()
            self.experimentClicked()
        }
        // Phase 5 (t=27.5s): Measure Layer 1 near end of 8s speaker sweep
        DispatchQueue.main.asyncAfter(deadline: .now() + 27.5) { [weak self] in
            guard let self else { return }
            let s = self.dsp.getCancellationStats()
            appLog(String(format: "BENCH_SPEAKER_L1: tapStatus=%@ | tapHasAudio=%@ | raw=%.3f mg | afterL1=%.3f mg | removed=%.2f dB | frozen=%@",
                          self.speakerTap.status, self.speakerTap.hasAudio ? "yes" : "no",
                          s.raw15to100Mg, s.l1ResidualMg, s.l1RemovedDb, s.l1Frozen ? "yes" : "no"))
            // Re-enable all 3 layers for screenshot & interactive use
            self.l2Checkbox.state = .on; self.dsp.setLayerEnabled(layer: 2, enabled: true)
            self.l3Checkbox.state = .on; self.dsp.setLayerEnabled(layer: 3, enabled: true)
            appLog("BENCHMARK: complete")
        }
    }
}

class FlippedView: NSView { override var isFlipped: Bool { true } }

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
