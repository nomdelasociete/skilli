import AppKit
import Carbon.HIToolbox
import SkilliCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let mode: LaunchMode
    private let appIndex = AppIndex()
    private let usage = UsageStore()
    private let layout = KeyboardLayout()
    private let overlay = LeaderOverlay()
    private let remapper = HyperKeyRemapper()
    /// The self-test's settings are a copy of the user's, in a suite of its
    /// own: changed and put back by each check, they never reach the real
    /// ones, even when a run is killed before it puts them back (2026-11-02:
    /// a killed run left Auto Quit on, and the test Mac's app quit apps).
    private let preferences: Preferences
    private let shortcuts: ShortcutStore
    private let learning: LearningStore
    /// What ↑ brings back in the launcher; the self-test and the benchmark
    /// keep theirs in memory.
    private let recentSearches: RecentSearchStore
    private lazy var launcher = LauncherController(index: appIndex, usage: usage, learning: learning, recentSearches: recentSearches)
    private lazy var settings: SettingsWindowController = {
        let settings = SettingsWindowController(preferences: preferences) { [unowned self] in
            self.makeSettingsContext()
        }
        // An app added from a link: its rows at once.
        settings.apps.onAppsChanged = { [unowned self] in self.launcher.reloadSources() }
        // Skillies added from a `.skilli` file or a link: the same.
        settings.skillies.library = self.scriptLibrary
        settings.skillies.onSkilliesChanged = { [unowned self] in self.launcher.reloadSources() }
        return settings
    }()
    /// The self-test keeps its own Keychain item: never the user's API key.
    private lazy var ai = AIStore(
        preferences: preferences,
        keyAccount: { if case .selftest = mode { "selftest-anthropic-api-key" } else { AIStore.apiKeyAccount } }(),
        decisionKeyPrefix: { if case .selftest = mode { "selftest-" } else { "" } }()
    )
    private lazy var selection = SelectionService(layout: layout)
    /// The cup in the menu bar while the Mac is kept awake.
    private lazy var awakeIndicator: AwakeIndicator = {
        let indicator = AwakeIndicator()
        indicator.allowSleep = { [weak self] in _ = self?.systemCommands.keepAwake(.allowSleep) }
        return indicator
    }()
    private let permissions = PermissionCenter()
    private lazy var systemCommands: SystemCommands = {
        // The self-test keeps its own Keep Awake, never taken at launch.
        let scratch = { () -> UserDefaults? in
            if case .selftest = self.mode { return UserDefaults(suiteName: "skilli-selftest-awake-\(getpid())") }
            return nil
        }()
        let commands = SystemCommands(defaults: scratch ?? .standard)
        commands.confirm = { [weak self] question, detail, verb in
            guard let self else { return false }
            return await self.aiActions.approve(question, detail: detail, caller: "skil.li", run: nil, once: true, verb: verb, fromUser: true) != .deny
        }
        commands.onChange = { [weak self] in
            guard let self else { return }
            rebuildStatusMenu()
            awakeIndicator.update(awake: systemCommands.isKeepingAwake, until: systemCommands.awakeUntil)
            launcher.awakeChanged()
        }
        // Settings → Windows → Space between windows, read at each press.
        commands.windows.gap = { [preferences] in CGFloat(preferences.windowGap) }
        // A place given with ✦W, the launcher or Ask is learned; any move
        // skil.li makes is not the user's.
        commands.windows.placedByUser = { [weak self] window, frame in self?.windowLearner.placedWithKey(window, at: frame) }
        WindowManager.didPlace = { [weak self] window, frame in self?.windowLearner.placed(window, at: frame) }
        commands.arrange = { [weak self] in await self?.windowArrange.run() ?? WindowArrange.Report() }
        return commands
    }()
    /// Where the user puts windows (Arrange Windows); the self-test keeps its own.
    private lazy var windowLearner: WindowLearner = {
        let learner = WindowLearner(file: {
            switch mode {
            case .normal: WindowLearner.defaultFile
            case .selftest: FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/placements.json")
            case .benchmark: nil
            }
        }())
        learner.isOn = { [preferences] in preferences.windowLearning }
        learner.leftOut = { [preferences] in Set(preferences.windowNeverPlace) }
        learner.gap = { [preferences] in CGFloat(preferences.windowGap) }
        learner.onChange = { [weak self] in self?.madeUsualPlaces?.refresh() }
        return learner
    }()
    /// Usual places: an app's first window where the user usually puts it,
    /// when they turned it on.
    private lazy var usualPlaces: UsualPlaces = {
        let usual = UsualPlaces(learner: windowLearner, manager: systemCommands.windows)
        usual.isOn = { [preferences] in preferences.usualPlaces }
        usual.leftOut = { [preferences] in Set(preferences.windowNeverPlace) }
        usual.gap = { [preferences] in CGFloat(preferences.windowGap) }
        madeUsualPlaces = usual
        return usual
    }()
    /// Made once started: settings and learning changes refresh what it watches.
    private var madeUsualPlaces: UsualPlaces?
    /// Arrange Windows: a saved layout for what is open, else every window
    /// where the user usually puts it.
    private lazy var windowArrange: WindowArrange = {
        let arrange = WindowArrange(arranger: arranger, learner: windowLearner, manager: systemCommands.windows)
        arrange.leftOut = { [preferences] in Set(preferences.windowNeverPlace) }
        arrange.gap = { [preferences] in CGFloat(preferences.windowGap) }
        return arrange
    }()
    private lazy var setup: SetupWindowController = {
        let setup = SetupWindowController(permissions: permissions, ai: ai, preferences: preferences)
        madeSetup = true
        // The keys each action has now, as the welcome draws them.
        setup.model.keys = { [shortcuts] action in
            shortcuts.config.shortcuts.first { $0.action == action }?.chords.map { $0.map(\.keycaps) } ?? []
        }
        // The launcher's key, chosen and recorded in the welcome as in Settings → Keys.
        setup.model.shortcuts = shortcuts
        // Start, Later or ✕: done (D7). It never opens by itself again;
        // Set Up skil.li… stays in the menu bar and Settings → General
        // while Accessibility is off, and Welcome to skil.li in the launcher.
        setup.onClose = { [weak self] _ in
            self?.preferences.didCompleteSetup = true
            self?.rebuildStatusMenu()
        }
        setup.model.onImport = { [weak self] in self?.importFromApps() }
        setup.model.onAccessibilityOn = { [weak self] in self?.permissionsChanged() }
        return setup
    }()
    /// The welcome was made: only then do keys and the launcher report to it.
    private var madeSetup = false
    /// The welcome, when it shows (its live steps).
    private var shownWelcome: WelcomeModel? { madeSetup && setup.isVisible ? setup.model : nil }

    /// The welcome from its first step, or `step`, with Caps Lock as it is
    /// now. Accessibility lost: on its step, whatever it was asked to open on.
    /// `lost`: known by the caller (a tap that could not be made again),
    /// else read from Accessibility now.
    private func showWelcome(at step: WelcomeModel.Step = .welcome, lost known: Bool? = nil) {
        setup.model.hyperKey = remapper.welcomeState
        let lost = known ?? SetupWindowController.accessLost(workedOnce: preferences.accessibilityWorkedOnce, trusted: Permissions.isAccessibilityTrusted)
        setup.show(at: lost && step == .welcome ? .accessibility : step, accessLost: lost)
    }
    /// What the user copies, on this Mac. The self-test keeps its own;
    /// the benchmark none.
    private lazy var clipboard: ClipboardHistory = {
        let folder: URL? = switch mode {
        case .normal: ClipboardKeychain.folder
        case .selftest: FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/clipboard", isDirectory: true)
        case .benchmark: nil
        }
        if mode == .normal, let folder {
            let history = ClipboardHistory(preferences: preferences, store: nil)
            history.openStorage(folder: folder, provider: ClipboardKeychain())
            return history
        }
        var store: ClipboardStore?
        if let folder {
            do {
                store = try ClipboardStore(folder: folder)
            } catch {
                Log.actions.error("\(error.localizedDescription, privacy: .public)")
            }
        }
        return ClipboardHistory(preferences: preferences, store: store)
    }()
    /// Snippets as files; the self-test keeps its own, the benchmark none.
    private lazy var snippetLibrary = SnippetLibrary(folder: {
        switch mode {
        case .normal: SnippetLibrary.defaultFolder
        case .selftest: FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/snippets", isDirectory: true)
        case .benchmark: nil
        }
    }())
    /// Window layouts as files; the self-test keeps its own.
    private lazy var arranger = WindowArranger(folder: {
        switch mode {
        case .normal: WindowArranger.defaultFolder
        case .selftest: FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/layouts", isDirectory: true)
        case .benchmark: nil
        }
    }())
    /// Backups (Settings → Backup); the self-test backs up its own scratch
    /// folder and settings, never the user's.
    private lazy var backup: BackupCenter = {
        if case .selftest = mode {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/backup-source", isDirectory: true)
            return BackupCenter(preferences: preferences, source: .init(folder: scratch, defaultsSuite: "skilli-selftest-backup-\(getpid())"))
        }
        return BackupCenter(preferences: preferences)
    }()
    /// Asks on a schedule (Settings → Ask); the self-test keeps its own.
    private lazy var scheduler: AskScheduler = {
        switch mode {
        case .normal: AskScheduler(fileURL: AskScheduler.defaultFileURL)
        case .selftest: AskScheduler(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/scheduled-asks.json"))
        case .benchmark: AskScheduler(fileURL: nil)
        }
    }()
    /// The SKILL.md skills Ask's agent reads (Settings → Ask → Skills); the
    /// self-test writes its own.
    private lazy var skillsFolder: URL = {
        if case .selftest = mode {
            return FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/skills", isDirectory: true)
        }
        return AskSkillsRows.folder
    }()
    /// skil.li's skills, then Claude Code's when Settings → Ask says so
    /// (never the self-test's Mac's own).
    private func agentSkills() -> [AgentSkill] {
        var folders = [skillsFolder]
        if preferences.askUsesClaudeCodeSkills, case .normal = mode {
            folders.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills", isDirectory: true))
        }
        return AgentSkill.find(in: folders)
    }
    /// Where a window layout is looked over before it is saved.
    private lazy var layoutEditor = LayoutEditorController(arranger: arranger, preferences: preferences)
    /// Displays plugged in, and the question asked in their middle.
    private lazy var displayWatch = DisplayWatch()
    /// Sparkle, in the Developer ID build only (nil otherwise, and in the
    /// self-test and the benchmark).
    private var updates: SoftwareUpdate?
    /// Made the first time a display is asked about: its panel and views
    /// are not kept while nothing is plugged in (idle memory).
    private var madeDisplayPrompt: DisplayPrompt?
    /// A panel of skil.li's that took the keyboard to ask something, which
    /// a card behind it must not take keys from (the launcher is checked on
    /// its own). Settings is not one: an agent's question there is answered
    /// with ↩ in the card.
    private var ownWindowHasKeyboard: Bool {
        madeDisplayPrompt?.isKey == true || madeMeetingCard?.isKey == true || madeRecorderCenter?.cardWindow?.isKeyWindow == true
    }
    private var displayPrompt: DisplayPrompt {
        if let madeDisplayPrompt { return madeDisplayPrompt }
        let prompt = DisplayPrompt()
        prompt.onApply = { [weak self] layout in self?.applyLayout(layout) }
        prompt.onAlways = { [weak self] layout in self?.setAutomatic(layout, .always) }
        prompt.onNever = { [weak self] layout in self?.setAutomatic(layout, .never) }
        prompt.onIgnoreMonitors = { [weak self] monitors in self?.ignoreMonitors(monitors) }
        prompt.onEdit = { [weak self] layout in self?.layoutEditor.edit(layout) }
        prompt.onRecord = { [weak self] in self?.layoutEditor.capture(name: "") }
        prompt.onArrange = { [weak self] in self?.actions.perform(.mac(.system(.arrangeWindows)), triggeredAt: .now) }
        prompt.onNeverArrange = { [weak self] displays in self?.neverArrange(displays) }
        madeDisplayPrompt = prompt
        return prompt
    }
    /// ⌘↩ in the card: the conversation goes on in Claude Code or Codex.
    private let handoff = HandoffLauncher()
    /// The editors' recent projects (read-only).
    private let editorProjects = EditorProjects()
    /// The user's contacts (the self-test's own, in memory, when it runs).
    private let contactBook = ContactBook()
    /// The card's Home and Work addresses found on Apple Maps, by address.
    private var cardPlaces: [String: SavedPlace] = [:]
    /// The user's calendars (the self-test's own events, in memory, when it
    /// runs).
    private let calendarBook = CalendarBook()
    /// The user's reminders (the self-test's own, in memory, when it runs).
    private let reminderBook = ReminderBook()
    /// The user's GitHub: pull requests and notifications (the self-test
    /// keeps its own token, never the user's).
    private lazy var githubBook: GitHubBook = {
        if case .selftest = mode { return GitHubBook(keychainPrefix: "selftest-") }
        return GitHubBook()
    }()
    /// The GitHub workflows started from skil.li (docs/github-workflow-runs.md):
    /// followed in the menu bar, said in the card when they end.
    private lazy var workflows: GitHubWorkflows = {
        let workflows = GitHubWorkflows(github: { [weak self] in self?.githubBook })
        workflows.onChange = { [weak self, unowned workflows] in
            self?.workflowIndicator.update(workflows.followed, problems: workflows.problems)
        }
        workflows.onFinished = { [weak self] progress in
            Task { await self?.aiActions.presentWorkflowEnd(progress) }
        }
        return workflows
    }()
    private lazy var workflowIndicator: WorkflowIndicator = {
        let indicator = WorkflowIndicator()
        indicator.cancel = { [weak self] id in self?.workflows.cancel(id) }
        return indicator
    }()
    /// Today's reminders in the menu bar.
    private lazy var reminderWatch = ReminderWatch(reminders: reminderBook, preferences: preferences)
    /// The next meeting in the menu bar, joined or offered as it starts.
    private lazy var meetingWatch = MeetingWatch(calendar: calendarBook, preferences: preferences)
    /// A meeting alert, in the middle of the screen: made for the first
    /// one (its card and views are not kept idle).
    private var madeMeetingCard: MeetingCard?
    private var meetingCard: MeetingCard {
        if let madeMeetingCard { return madeMeetingCard }
        let card = MeetingCard()
        card.onJoin = { [weak self] event in self?.calendarBook.join(event) }
        card.onShowInCalendar = { [weak self] event in self?.calendarBook.openInCalendar(event) }
        // Record ⌘R (docs/meeting-recorder-views.md): the case read as the
        // card shows; recorded, then its call joined.
        card.recordOffer = { [weak self] event in self?.recordOffer(for: event) }
        card.onRecordLineShown = { [weak self] in self?.preferences.recorderCardHintShown = true }
        card.onRecord = { [weak self] event, said in
            guard let self else { return }
            self.recorderCenter.recordMeeting(event, joining: event.meeting != nil && !self.meetingWatch.isInCall(event), consentSaid: said)
        }
        card.onOpenPrivacy = { [weak self] in
            self?.meetingCard.dismiss()
            self?.settings.show(pane: .privacy)
        }
        madeMeetingCard = card
        return card
    }
    /// The meeting recorder: made the first time it is used (its card,
    /// menu bar and engine are not kept idle).
    private var madeRecorderCenter: RecorderCenter?
    private var recorderCenter: RecorderCenter {
        if let madeRecorderCenter { return madeRecorderCenter }
        let center = RecorderCenter(recordings: Recordings(root: recordingsFolder), preferences: preferences, deletes: deletes)
        center.notify = { [weak self] message in self?.aiActions.notify(message, caller: "Recorder", run: nil, seconds: 6) }
        center.openPrivacy = { [weak self] permission in self?.permissions.grant(permission) }
        center.currentMeeting = { [weak self] in
            guard let self, self.calendarBook.isAllowed else { return nil }
            return self.calendarBook.recordableMeeting()
        }
        center.appJoining = { [weak self] event in self?.calendarBook.appJoining(event) }
        center.join = { [weak self] event in self?.calendarBook.join(event) }
        center.recordingsMoving = { [weak self] in self?.recordingLibrary.moving }
        center.ownName = { [contactBook] in
            guard contactBook.isAllowed, let me = await contactBook.me() else { return nil }
            let name = [me.givenName, me.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            return name.isEmpty ? nil : name
        }
        center.contactNames = { [weak self] in await self?.aiActions.dictationVocabulary?().phrases ?? [] }
        center.openSettings = { [weak self] pane in self?.settings.show(pane: pane) }
        // Phase 5: the user's AI, their reminders and mail app.
        let followUps = center.followUps
        followUps.ai = ai
        followUps.reminders = reminderBook
        followUps.ownName = center.ownName
        followUps.askInCard = { [weak self] title, message in self?.aiActions.askAboutRecording(title, message: message) }
        // Skillies for recordings: listed in ⌘K, one marked after every transcript.
        followUps.skillies = { [weak self] in self?.scriptLibrary.all() ?? [] }
        followUps.marked = { [preferences] in preferences.recorderAfterTranscript }
        followUps.runInCard = { [weak self] skillie, folder, ran in
            self?.runScript(skillie, arguments: [], recording: folder, ran: ran)
        }
        followUps.runQuietly = { [scriptLibrary] skillie, folder in
            try await scriptLibrary.run(skillie, arguments: [], recording: folder)
        }
        followUps.onPermissionNeeded = { [weak self] permission in self?.permissions.grant(permission) }
        followUps.ownAddresses = { [contactBook] in
            guard contactBook.isAllowed, let me = await contactBook.me() else { return [] }
            return me.emails.map(\.value)
        }
        followUps.eventAddresses = { [weak self] link in
            guard let self, self.calendarBook.isAllowed else { return [] }
            let event = self.calendarBook.events(from: link.start.addingTimeInterval(-1), to: link.end.addingTimeInterval(1)).first { $0.id == link.id }
            return event?.attendees.compactMap(\.email) ?? []
        }
        madeRecorderCenter = center
        return center
    }
    /// Better transcription's download (Settings → Recorder): made when its
    /// pane or a recording's window first needs it.
    private var madeBetterTranscription: BetterTranscription?
    private var betterTranscription: BetterTranscription {
        if let madeBetterTranscription { return madeBetterTranscription }
        let store = BetterTranscription()
        store.onFailureOutOfSight = { [weak self] line in self?.aiActions.notify(line, caller: "Recorder", run: nil, seconds: 8) }
        // A window still offering it (its taught-once line): the line goes.
        store.onDownloaded = { [weak self] in self?.madeRecorderCenter?.betterTranscriptionReady() }
        madeBetterTranscription = store
        return store
    }
    /// The recordings as the launcher and Settings → Recorder list them;
    /// read at launch (4 s in) when there is a Recordings folder, and again
    /// when one changes.
    private lazy var recordingLibrary: RecordingLibrary = {
        let index: URL
        if case .selftest = mode {
            index = recordingsFolder.deletingLastPathComponent().appendingPathComponent(RecordingSearch.indexFile)
        } else {
            index = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("skil.li", isDirectory: true).appendingPathComponent(RecordingSearch.indexFile)
        }
        return RecordingLibrary(root: recordingsFolder, index: index)
    }()
    /// Delete after (Settings → Recorder): each hour, as the clipboard's.
    private var recordingPruneTimer: Timer?

    /// The hourly pass of Delete after, set when it is on; nothing pruned
    /// as it is set (the pane says first what the next pass removes).
    private func scheduleRecordingPrune() {
        guard preferences.recorderRetention != .never else {
            recordingPruneTimer?.invalidate()
            recordingPruneTimer = nil
            return
        }
        guard recordingPruneTimer == nil else { return }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pruneRecordings() }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        recordingPruneTimer = timer
    }

    private func pruneRecordings() {
        let retention = preferences.recorderRetention
        guard retention != .never else { return }
        Task { await recordingLibrary.prune(retention) }
    }

    /// Where recordings are kept (Settings → Recorder); the self-test keeps
    /// its own.
    private var recordingsFolder: URL {
        if case .selftest = mode {
            return FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/Recordings", isDirectory: true)
        }
        return preferences.recordingsFolder
    }

    /// A recording's transcript on the clipboard, as `transcript.md` has it;
    /// one still being made says so.
    private func copyTranscript(of name: String) {
        guard let text = try? String(contentsOf: recordingLibrary.folder(name).appendingPathComponent("transcript.md"), encoding: .utf8) else {
            aiActions.notify("This recording has no transcript yet.", caller: "Recorder", run: nil, seconds: 4)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A recording to the Trash, ⌘Z bringing it back (`UndoableDeletes`);
    /// never one being made or transcribed, and only the one the row shows
    /// (a row older than a move may name another recording's folder).
    private func deleteRecording(_ summary: RecordingSummary) {
        let folder = recordingLibrary.folder(summary.folder)
        guard let current = Recordings(root: recordingLibrary.root).read(folder), current.started == summary.started, current.title == summary.title else {
            aiActions.notify("“\(summary.title)” is no longer where this list saw it: open the list again.", caller: "Recorder", run: nil, seconds: 5)
            recordingLibrary.reload()
            return
        }
        if let recorder = madeRecorderCenter?.recorder,
           recorder.folder?.standardizedFileURL == folder.standardizedFileURL || recorder.transcribing?.folder.standardizedFileURL == folder.standardizedFileURL {
            aiActions.notify("“\(summary.title)” is being recorded or transcribed: stop it first.", caller: "Recorder", run: nil, seconds: 5)
            return
        }
        madeRecorderCenter?.window(for: folder)?.close()
        do {
            try deletes.recording(folder, title: summary.title)
        } catch {
            aiActions.notify("“\(summary.title)” was not moved to the Trash: \(error.localizedDescription)", caller: "Recorder", run: nil, seconds: 6)
        }
    }

    /// Settings → Recorder → Keep recordings in: the recordings moved
    /// there, then the folder kept; refused while one is recorded or
    /// transcribed (and no recording starts while they move). One that
    /// cannot move puts back those moved before it: they all stay in the
    /// folder they were in. Nil once moved, else why not.
    private func moveRecordings(to folder: URL) async -> String? {
        if let recorder = madeRecorderCenter?.recorder, recorder.isRecording || recorder.phase == .stopping || recorder.transcribing != nil {
            return "A recording is being made or transcribed: stop it first."
        }
        guard recordingLibrary.moving == nil else { return "The recordings are moving already." }
        guard await recordingLibrary.move(to: folder) else {
            return recordingLibrary.moveFailures.first ?? "The recordings could not move."
        }
        let standard = folder.standardizedFileURL == Recordings.standard.standardizedFileURL
        preferences.recorderFolderPath = standard ? "" : folder.path
        madeRecorderCenter?.recordings.root = folder
        return nil
    }

    /// Record ⌘R on a meeting's card: its label for the case, the line
    /// said the first time; nil when a recording is on, Settings →
    /// Recorder turned it off, it is Settings' Try (a sample: nothing to
    /// record, and the line kept for a real card), or the meeting is more
    /// than 10 minutes away (an alert an hour before records nothing).
    private func recordOffer(for event: AgendaEvent) -> MeetingCard.RecordOffer? {
        guard preferences.recorderMeetingCard, madeRecorderCenter?.recorder.isRecording != true, event.id != MeetingCardView.sampleID,
              MeetingMoment.isRecordable(event, now: .now)
        else { return nil }
        let reading = recorderCenter.moment(for: event)
        guard !preferences.recorderCardHintShown else { return MeetingCard.RecordOffer(label: reading.recordLabel, line: nil) }
        let line = switch reading.kind {
        case .inPerson:
            "⌘R records this meeting with this Mac's microphone: set it in the middle of the table. Everyone in it must agree to be recorded."
        case .callLink:
            "⌘R records this call as you join it: your microphone and the Mac's sound, on this Mac. Everyone in it must agree to be recorded."
        default:
            "⌘R records this meeting on this Mac: your microphone and the Mac's sound. Everyone in it must agree to be recorded."
        }
        return MeetingCard.RecordOffer(label: reading.recordLabel, line: line)
    }
    /// Settings → Auto Quit: the apps listed, each after its own delay.
    private lazy var autoQuitter: AutoQuitter = {
        let quitter = AutoQuitter(preferences: preferences)
        quitter.decisionKeys = { [ai] in AskRouter.keys(ai) }
        quitter.onFailure = { [weak self] message in self?.aiActions.notify(message, caller: "Auto Quit", run: nil, seconds: 6) }
        return quitter
    }()
    /// The folder whose new images join the clipboard history (screenshots).
    private let imageFolder = ImageFolderWatcher()
    /// Homebrew; the self-test only ever asks for --dry-run.
    private lazy var homebrew: Homebrew = {
        let homebrew = Homebrew()
        if case .selftest = mode { homebrew.dryRun = true }
        return homebrew
    }()
    /// Skillies; the self-test keeps its own folder.
    private lazy var scriptLibrary = ScriptLibrary(folders: { [mode] in
        switch mode {
        case .selftest: [FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/skillies", isDirectory: true)]
        default: [ScriptLibrary.defaultFolder]
        }
    })
    /// Inline skillies shown in the menu bar (Settings → Skillies).
    private lazy var menuBarSkillies = MenuBarSkillies(library: scriptLibrary, preferences: preferences)
    /// Quicklinks; the self-test keeps them in memory.
    private lazy var quicklinkStore = QuicklinkStore(fileURL: {
        if case .normal = mode { return QuicklinkStore.defaultFileURL }
        return nil
    }())
    /// Timers; the self-test keeps its own.
    private lazy var timers: TimerCenter = {
        if case .selftest = mode, let scratch = UserDefaults(suiteName: "skilli-selftest-timers-\(getpid())") {
            return TimerCenter(defaults: scratch)
        }
        return TimerCenter()
    }()
    /// Recent emoji: the self-test keeps its own.
    private lazy var emojiLibrary: EmojiLibrary = {
        if case .selftest = mode, let scratch = UserDefaults(suiteName: "skilli-selftest-emoji-\(getpid())") {
            return EmojiLibrary(defaults: scratch)
        }
        return EmojiLibrary()
    }()
    /// Search GIFs: Recently Used kept as ids; the self-test keeps its own.
    private lazy var gifLibrary: GIFLibrary = {
        if case .normal = mode { return GIFLibrary(recentsURL: GIFLibrary.defaultRecentsURL) }
        return GIFLibrary(recentsURL: nil, keychainAccount: "selftest-" + GIFLibrary.keyAccount)
    }()
    /// The day's exchange rates for the calculator; the self-test and the
    /// benchmark seed their own, nothing read from the network.
    private lazy var currencyRates: CurrencyRateStore = {
        if case .normal = mode { return CurrencyRateStore(fileURL: CurrencyRateStore.defaultURL) }
        return CurrencyRateStore(fileURL: nil, fetches: false)
    }()
    private lazy var snippetExpander = SnippetExpander(library: snippetLibrary, selection: selection, preferences: preferences)
    private lazy var aiActions = AIActionController(selection: selection, ai: ai, library: PromptLibrary.shared, layout: layout)
    /// Every delete of the user's data: at once, ⌘Z for 10 s (rule 2).
    /// Made in Settings, undone in its window; anywhere else, the card.
    /// Only the latest comes back: the other one goes (a card left up
    /// would take ⌘Z from Settings through the tap; any card offer drops
    /// Settings', `onUndoOffered`).
    private lazy var deletes = UndoableDeletes { [weak self] title, details, row, undo in
        guard let self else { return }
        if self.settings.offerUndo(title, details: details, row: row, undo) {
            self.aiActions.dropUndo()
        } else {
            self.aiActions.offerUndo(title, details: details, undo)
        }
    }
    /// Import from Raycast or Alfred… (Settings → Backup).
    private lazy var importer: ImportCenter = {
        let importer = ImportCenter(snippets: snippetLibrary, quicklinks: quicklinkStore, clipboard: clipboard, preferences: preferences,
                                    shortcuts: shortcuts, deletes: deletes)
        // The pane says it itself, when it is what the user looks at.
        importer.onUndoLine = { [weak self] line in
            guard let self, !(self.settings.isKey && self.settings.pane == .backup) else { return }
            self.aiActions.notify(line, caller: "Import", run: nil, seconds: 6)
        }
        return importer
    }()
    private lazy var aiCommands: AICommandsModel = {
        let model = AICommandsModel(library: PromptLibrary.shared, shortcuts: shortcuts)
        model.toolSettings = toolSettings
        model.ai = ai
        model.deletes = deletes
        return model
    }()
    private let toolSettings: ToolSettings
    /// Where skil.li's tool server listens; nil in the benchmark.
    private let toolSocketPath: String?
    private lazy var toolServer = MCPService(
        tools: SkilliTools(selection: selection, library: PromptLibrary.shared, ai: ai),
        settings: toolSettings
    )
    /// skil.li's own settings for agents: the same preferences and stores
    /// as the panes (the self-test's scratch ones when it runs).
    private lazy var settingTools: SettingTools = {
        let tools = SettingTools(preferences: preferences, shortcuts: shortcuts, quicklinks: quicklinkStore, snippets: snippetLibrary,
                                 toolSettings: toolSettings)
        tools.ai = ai
        tools.aiCommands = aiCommands
        tools.github = githubBook
        tools.gifs = gifLibrary
        tools.moveRecordings = { [weak self] folder in await self?.moveRecordings(to: folder) }
        tools.permissions = permissions
        tools.clipboard = clipboard
        tools.calendarAccounts = { [calendarBook] in calendarBook.calendarAccounts() }
        tools.reminderLists = { [reminderBook] in reminderBook.listNames() }
        tools.windowLayouts = { [arranger] in arranger.layouts().map(\.name) }
        tools.skillies = { [scriptLibrary] in scriptLibrary.all() }
        tools.findApp = { [weak self] name in self?.toolServer.tools.findApp?(name) }
        tools.aliasTargets = { [weak self] in self?.aliasTargets() ?? [] }
        tools.shortcutActions = { [weak self] in self?.shortcutActions() ?? [] }
        tools.catalogEntries = { [weak self] in FeatureCatalog.entries(self?.catalogInput() ?? FeatureCatalog.Input()) }
        tools.scheduler = scheduler
        tools.agentSkills = { [weak self] in self?.agentSkills() ?? [] }
        return tools
    }()
    private lazy var actions = ActionRunner(launcher: launcher, selection: selection, ai: aiActions)
    /// Settings → Launcher → Type in English while open.
    private lazy var englishTyping: EnglishTyping = {
        let typing = EnglishTyping(layout: layout)
        typing.isOn = { [preferences] in preferences.launcherEnglishInput }
        return typing
    }()
    /// `skilli://run/…`, `quicklink/…`, `layout/…`, `skillie/…`: what each
    /// Catalog row does, from another app (asked first when it must).
    private lazy var links: LinkRunner = {
        let runner = LinkRunner()
        runner.entries = { [weak self] in FeatureCatalog.entries(self?.catalogInput() ?? FeatureCatalog.Input()) }
        runner.quicklinks = { [quicklinkStore] in quicklinkStore.links }
        runner.skillies = { [scriptLibrary] in scriptLibrary.all() }
        runner.skillieFolders = { [scriptLibrary] in scriptLibrary.folders() }
        runner.approve = { [weak self] title, detail, offersAlways in
            guard let self else { return .deny }
            return await self.aiActions.approve(title, detail: detail, caller: "skil.li Link", run: nil, once: !offersAlways)
        }
        runner.trust = { [toolSettings] in toolSettings.linkTrust }
        runner.onAlways = { [toolSettings] run, entry, title, arguments in
            toolSettings.trustLink(run, entry: entry, title: title, arguments: arguments)
        }
        runner.runEntry = { [weak self] entry in self?.launcher.run(fromLink: entry) }
        runner.openAddress = { [weak self] url in self?.openQuicklinkAddress(url) }
        runner.onQuicklinkUsed = { [weak self] id in self?.importer.used(quicklink: id) }
        runner.selectedText = { [weak self] in await self?.selection.read()?.text }
        runner.runSkillie = { [weak self] command, arguments in self?.runScript(command, arguments: arguments) }
        runner.notify = { [weak self] message in self?.aiActions.notify(message, caller: "skil.li Link", run: nil, seconds: 6) }
        runner.bringForward = { [weak self] name in
            try await ControlTarget.bringForward(name, findApp: { self?.toolServer.tools.findApp?($0) })
        }
        runner.doItHere = { [weak self] goal, pid in
            await self?.aiActions.doItHere(goal, pid: pid, caller: "skil.li Link", run: nil, saysStop: true).outcome == .done
        }
        runner.onAlwaysDo = { [toolSettings] goal, app in toolSettings.trustDoLink(goal: goal, app: app, title: "Do It Here") }
        runner.openRecordCard = { [weak self] title in self?.recorderCenter.showCard(title: title, fromOutside: true) }
        runner.openImport = { [weak self] file in self?.recorderCenter.importRecording(selecting: file) }
        runner.openRecording = { [weak self] name, at in self?.recorderCenter.open(named: name, at: at) ?? false }
        runner.recordingNamed = { [weak self] name in
            guard let (folder, record) = try? self?.recorderCenter.recordingForTool(name) else { return nil }
            return (folder.lastPathComponent,
                    "“\(record.title)” · " + record.started.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))
        }
        runner.followUpRecording = { [weak self] action, name, question in self?.recorderCenter.followUp(action, on: name, question: question) }
        runner.renameRecording = { [weak self] name, title in
            guard let self, let folder = self.recorderCenter.recording(named: name) else { return }
            self.recorderCenter.rename(folder, to: title)
        }
        runner.recordingWriter = { [weak self] in self?.ai.defaultModel.provider.title ?? WritingProvider.claude.title }
        runner.startWorkflow = { [weak self] dispatch in
            guard let self else { throw GitHubWorkflows.Failure(message: "skil.li is quitting.") }
            return try await self.workflows.start(dispatch)
        }
        runner.recordingTitle = { [weak self] in
            guard let recorder = self?.madeRecorderCenter?.recorder, recorder.isRecording else { return nil }
            return recorder.title
        }
        runner.controlRecording = { [weak self] control in self?.madeRecorderCenter?.control(control) }
        runner.recordingSourceTarget = { [weak self] in
            guard let center = self?.madeRecorderCenter, let moment = center.sourceMoment else { return nil }
            return (moment, center.recorder.isRecording ? "“\(center.recorder.title)”" : "The Record card")
        }
        runner.screenNamed = { [weak self] name in
            ScreenDisplays.named(name, meeting: self?.madeRecorderCenter?.meetingWindow?.id).map { ($0.id, $0.title) }
        }
        runner.setRecordingSource = { [weak self] source, on, screen in
            guard let center = self?.madeRecorderCenter else { throw MeetingRecorder.Failure(message: "No recording is on, and the Record card is not open.") }
            return try await center.setSource(source.rawValue, on: on, screen: screen)
        }
        if case .selftest = mode { runner.handsFocusBack = false }
        return runner
    }()
    private var router: KeyRouter?
    private var statusItem: NSStatusItem?
    /// "Shortcuts paused…" in the status menu while Secure Input is on.
    private var secureInputItem: NSMenuItem?
    private var didPromptForAccessibility = false
    /// tccd's changes watched (`Permissions.watchChanges`), from the first
    /// start of the key tap.
    private var watchesPermissions = false
    private var signalSource: DispatchSourceSignal?
    private var selfTestStarted = false

    init(mode: LaunchMode) {
        self.mode = mode
        // The self-test's sensitive form fields never touch the user's.
        if case .selftest = mode { FormSecrets.prefix = "selftest-" }
        // The linked apps' files before the shortcuts, which name their
        // commands by id: a few small files, read here without their SF
        // Symbols (checked off the main thread just after). The self-test
        // keeps its own folder; the benchmark reads skil.li's only.
        switch mode {
        case .normal: break
        case .selftest:
            LinkedApps.folder = FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())/Apps", isDirectory: true)
        case .benchmark: LinkedApps.folder = nil
        }
        LinkedApps.readFiles(force: true, checkSymbols: false)
        switch mode {
        case .normal:
            shortcuts = ShortcutStore(fileURL: ShortcutStore.defaultFileURL)
            learning = LearningStore(fileURL: LearningStore.defaultFileURL)
            recentSearches = RecentSearchStore(fileURL: RecentSearchStore.defaultFileURL)
            toolSettings = ToolSettings(fileURL: ToolSettings.defaultFileURL)
            toolSocketPath = MCPSocketServer.defaultPath
            preferences = Preferences()
        case .selftest:
            // Never touch the user's shortcuts, prompts or what skil.li learned.
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("skilli-selftest-\(getpid())")
            PromptLibrary.shared = PromptLibrary(folder: scratch.appendingPathComponent("prompts", isDirectory: true))
            shortcuts = ShortcutStore(fileURL: scratch.appendingPathComponent("shortcuts.json"))
            learning = LearningStore(fileURL: nil)
            recentSearches = RecentSearchStore(fileURL: nil)
            toolSettings = ToolSettings(fileURL: scratch.appendingPathComponent("tools.json"), keychainPrefix: "selftest-")
            toolSocketPath = scratch.appendingPathComponent("mcp.sock").path
            preferences = Preferences(defaults: Self.selfTestDefaults())
        case .benchmark:
            PromptLibrary.shared = PromptLibrary(folder: nil)
            shortcuts = ShortcutStore(fileURL: nil)
            learning = LearningStore(fileURL: nil)
            recentSearches = RecentSearchStore(fileURL: nil)
            toolSettings = ToolSettings(fileURL: nil)
            toolSocketPath = nil
            preferences = Preferences()
        }
        super.init()
    }

    private static var selfTestSuite: String { "skilli-selftest-preferences-\(getpid())" }

    /// The user's defaults copied into the self-test's own suite. The suites
    /// runs killed before their end left behind (their process gone) are
    /// dropped first.
    private static func selfTestDefaults() -> UserDefaults {
        let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Preferences", isDirectory: true)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where file.hasPrefix("skilli-selftest-") && file.hasSuffix(".plist") {
            let suite = String(file.dropLast(".plist".count))
            if let pid = suite.split(separator: "-").last.flatMap({ pid_t($0) }), pid != getpid(), kill(pid, 0) == 0 { continue }
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
        // Only the app's own bundle id or the global domain give nil.
        let defaults = UserDefaults(suiteName: selfTestSuite)!
        let real = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        defaults.setPersistentDomain(real, forName: selfTestSuite)
        return defaults
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainMenu.install()
        routeTerminationSignal()
        // The benchmark and the self-tests hold the main thread on purpose.
        if mode == .normal { MainThreadWatchdog.shared.start() }
        #if SKILLI_SELFTEST
        // `--hold-main` (`remote-watchdog`): ten seconds in, the main
        // thread held for good, as a hang holds it.
        if mode == .normal, ProcessInfo.processInfo.arguments.contains("--hold-main") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { MainThreadWatchdog.holdMainForSelfTest() }
        }
        // The self-test's own Better transcription, the Mac's left alone.
        if case .selftest = mode {
            BetterTranscription.testFolder = recordingsFolder.deletingLastPathComponent().appendingPathComponent(BackupPlan.modelsFolder, isDirectory: true)
        }
        #endif
        // LaunchServices' first answer (~15 ms) off the main thread, before
        // the launcher's rows ask for CleanShot X; the user's shortcuts with
        // it (Apple's tool, a process).
        Task.detached(priority: .userInitiated) {
            LinkedApps.read()
            AppleShortcuts.read()
        }
        launcher.prewarm()

        if case .benchmark(let outputPath) = mode {
            Task {
                await appIndex.reload(usage: usage)
                let snapshotDirectory = outputPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                let report = await Benchmark.run(
                    launcher: launcher,
                    index: appIndex,
                    usage: usage,
                    layout: layout,
                    overlay: overlay,
                    snapshotDirectory: snapshotDirectory
                )
                Benchmark.emit(report, to: outputPath)
                NSApp.terminate(nil)
            }
            return
        }

        Task { await appIndex.reload(usage: usage) }
        // System Settings' panes, for the launcher and Ask: read once
        // (~50 ms), not on the first key.
        Task.detached(priority: .utility) { _ = SystemSettingsPanes.all() }

        // First launch: the setup window says why Accessibility and the
        // user's SI, before macOS's own prompt. Closed once, never again by
        // itself (D7): the menu bar, Settings → General and the launcher's
        // first row offer it while Accessibility is off.
        if case .normal = mode, SetupWindowController.showsByItself(closedOnce: preferences.didCompleteSetup) {
            showWelcome()
        }

        let plan = remapper.activate()
        Log.input.notice("Hyper plan: \(String(describing: plan), privacy: .public)")
        // The welcome opened just before: Caps Lock as it is now.
        if madeSetup { setup.model.hyperKey = remapper.welcomeState }

        var triggerKeyCodes = remapper.triggerKeyCodes
        if case .selftest = mode {
            // A trigger no other Hyper tool listens to, so the self-test can
            // exercise skil.li's own Hyper handling next to Raycast's.
            #if SKILLI_SELFTEST
            triggerKeyCodes.insert(SelfTest.ownTriggerKeyCode)
            #endif
        }
        shortcuts.resolveKey = { [layout] code in layout.key(for: CGKeyCode(code)) }
        // Before the engine binds the shortcuts' names (✦K's overlay).
        SkilliAction.snippetName = { [snippetLibrary] id in snippetLibrary.snippet(id)?.name }
        SkilliAction.quicklinkName = { [quicklinkStore] id in quicklinkStore.links.first { $0.id == id }?.name }
        let router = KeyRouter(
            engine: shortcuts.makeEngine(),
            triggerKeyCodes: triggerKeyCodes,
            layout: layout,
            overlay: overlay
        ) { [weak self] action, triggeredAt in
            self?.actions.perform(action, triggeredAt: triggeredAt)
        }
        self.router = router
        remapper.onTriggersChanged = { [weak self] codes in
            self?.router?.useTriggers(codes)
        }
        if case .normal = mode { remapper.watchKeyboards() }
        router.onTypedKey = { [weak self] event in self?.snippetExpander.keyDown(event) ?? false }
        router.onHyperChange = { [weak self] held, tapped in self?.shownWelcome?.hyperChanged(held: held, tapped: tapped) }
        launcher.onTypingWindowChange = { [weak router] in router?.launcherWindowChanged($0) }
        router.launcherReady = { [weak self] in self?.launcher.readyForTyping == true }
        aiActions.onCardKeys = { [weak router] in router?.cardChanged($0) }
        aiActions.popover.onVisibilityChange = { [weak self] _ in self?.aiActions.updateCardKeys() }
        router.launcherVisible = { [weak self] in self?.launcher.isVisible == true }
        router.forwardToLauncher = { [weak self] event in
            self?.launcher.deliver(event) ?? false
        }
        launcher.onCommand = { [weak self] command in
            self?.run(command)
        }
        if case .normal = mode {
            // Not in the self-test: its launcher checks read the first row.
            launcher.missingPermissions = { [weak self] in
                guard let self else { return [] }
                // Only what the rows can show (once per show).
                self.permissions.refreshAttention()
                return self.permissions.needsAttention
            }
            launcher.onSetup = { [weak self] permission in
                self?.permissions.refresh([permission])
                switch permission.askedFrom {
                case .setup: self?.showWelcome(at: .accessibility)
                case .privacyPane: self?.settings.show(pane: .privacy)
                // macOS's own question right here, or its list once refused (D7).
                case .inPlace: self?.permissions.grant(permission)
                }
            }
            aiActions.onPermissionNeeded = { [weak self] permission in self?.permissions.needed(permission) }
            aiActions.onGrant = { [weak self] permission in self?.permissions.grant(permission) }
            toolServer.tools.onPermissionNeeded = { [weak self] permission in self?.permissions.needed(permission) }
        }
        launcher.systemCommands = { [weak self] in
            let current = (output: AudioDevices.current(output: true)?.uid, input: AudioDevices.current(output: false)?.uid)
            // Wi-Fi as last read: only the way it can go (no Wi-Fi: neither).
            let wifi = WiFi.cachedIsOn
            return MacAction.all.filter { action in
                switch action {
                case .system(.wifiOn): wifi == false
                case .system(.wifiOff): wifi == true
                default: true
                }
            }.map { action in
                (action, action == .system(.keepAwake) && self?.systemCommands.isKeepingAwake == true ? AwakeStatus.turnOff : action.title)
            } + MacAction.sounds().map { action in
                guard case .sound(let target) = action, target.uid == (target.output ? current.output : current.input) else { return (action, action.title) }
                return (action, action.title + " (current)")
            } + MacAction.bluetoothDevices().map { ($0, $0.title) }
                + MacAction.settingsPanes().map { ($0, $0.title) }
                + MacAction.appLinks().map { ($0, $0.title) }
                + MacAction.appleShortcuts().map { ($0, $0.title) }
        }
        // Wi-Fi, Bluetooth, the linked apps and the shortcuts read again as
        // the launcher opens, off the main thread; a change redraws the rows.
        launcher.onShow = { [weak self] in self?.refreshRadios() }
        launcher.bluetoothAskable = { BluetoothDevices.authorization == .notDetermined }
        launcher.clipboardItems = { [weak self] text, before, only in self?.clipboard.page(text, before: before, only: only) ?? [] }
        launcher.clipboardClose = { [weak self] text, only in self?.clipboard.close(to: text, only: only) }
        launcher.onPinClip = { [weak self] item, pinned in self?.clipboard.setPinned(pinned, item) }
        launcher.clipboardPicture = { [weak self] item in self?.clipboard.store?.picture(item) }
        clipboard.onStorageChange = { [weak self] in
            self?.launcher.clipboardPreview.links = self?.clipboard.links
        }
        launcher.clipboardPreview.links = clipboard.links
        launcher.clipboardPreview.onPictureFileShown = { [weak self] item in
            self?.clipboard.readText(inPictureFile: item) { [weak self] read in self?.launcher.clipChanged(read) }
        }
        launcher.clipboardStatus = { [weak self] in self?.clipboardStatus }
        launcher.onClipboardMode = { [weak self] in
            // What was copied since the last tick (0.4 s apart) is in the
            // list as it opens: copy, ✦C at once.
            self?.clipboard.poll()
            guard let self, self.preferences.clipboardHistory, !self.clipboard.mayRead else { return }
            self.permissions.needed(.pasteboard)
        }
        clipboard.onNotKeptLater = { [weak self] in self?.launcher.sayClipNotKept() }
        launcher.clipboardNotKept = { [weak self] in
            self?.clipboard.takeNotKept().map { $0.line(time: $0.date.formatted(date: .omitted, time: .shortened)) }
        }
        launcher.onDeleteClip = { [weak self] item in
            guard let self else { return }
            self.deletes.clip(item, in: self.clipboard) { [weak self] in
                if self?.launcher.isVisible == true { self?.launcher.refreshResults() }
            }
        }
        launcher.onMovedToTrash = { [weak self] original, trashed in self?.deletes.movedToTrash(original, now: trashed) }
        launcher.snippets = { [snippetLibrary] in snippetLibrary.all }
        launcher.onSnippet = { [weak self] snippet, copy in
            guard let self else { return }
            if copy {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(self.snippetExpander.text(of: snippet), forType: .string)
                return
            }
            // Let the app that was in front get its focus back first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                Task { await self.snippetExpander.insert(snippet) }
            }
        }
        // Search Snippets' preview: what the expander would type now, when
        // keywords expand, the file's date.
        launcher.snippetPreviewPieces = { [weak self] snippet in
            self?.snippetExpander.preview(of: snippet) ?? (snippet.expansion([:]), [])
        }
        launcher.snippetExpands = { [preferences] in
            guard preferences.snippetExpansion else { return "Off" }
            if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
               preferences.snippetExcludedApps.contains(id) {
                return "Not in \(app.localizedName ?? "this app")"
            }
            return preferences.snippetExpansionMode.title
        }
        launcher.snippetModified = { [snippetLibrary] snippet in snippetLibrary.modified(snippet.id) }
        launcher.snippetMeaningAvailable = { [weak self] in
            guard let self else { return false }
            return self.preferences.snippetMeaningSearch && !AskRouter.keys(self.ai).isEmpty
        }
        launcher.snippetMeaning = { [weak self] request in
            guard let self, self.preferences.snippetMeaningSearch else { return nil }
            return await self.snippetLibrary.searchByMeaning(request, keys: AskRouter.keys(self.ai))
        }
        actions.onPasteInSequence = { [weak self] in self?.pasteInSequence() }
        // Every launcher command, snippet and quicklink takes a shortcut:
        // what opens no mode runs as its row does, a snippet is typed.
        actions.onCommand = { [weak self] command in self?.run(command) }
        actions.onSnippet = { [weak self] snippet in
            guard let self else { return }
            Task { await self.snippetExpander.insert(snippet) }
        }
        launcher.filesByMeaningAvailable = { [weak self] in
            guard let self else { return false }
            return self.preferences.fileMeaningSearch && !AskRouter.keys(self.ai).isEmpty
        }
        launcher.fileDecisionKeys = { [weak self] in self.map { AskRouter.keys($0.ai) } ?? [:] }
        launcher.historyByMeaningAvailable = { [weak self] in
            guard let self else { return false }
            return self.preferences.historyMeaningSearch && !AskRouter.keys(self.ai).isEmpty
        }
        launcher.historyDecisionKeys = { [weak self] in self.map { AskRouter.keys($0.ai) } ?? [:] }
        launcher.onOpenVisit = { visit, copy in BrowserHistory.open(visit, copy: copy) }
        launcher.homebrew = homebrew
        launcher.onBrew = { [weak self] action, package in self?.runBrew(action, package) }
        toolServer.tools.homebrew = homebrew
        launcher.quicklinks = { [quicklinkStore] in quicklinkStore.links }
        launcher.onOpenURL = { [weak self] url in self?.openQuicklinkAddress(url) }
        launcher.onQuicklinkUsed = { [weak self] id in self?.importer.used(quicklink: id) }
        snippetExpander.onUse = { [weak self] id in self?.importer.used(snippet: id) }
        launcher.onOpened = { [weak self] in
            self?.currencyRates.refreshIfDue()
            self?.englishTyping.launcherOpened()
            self?.shownWelcome?.launcherShown()
        }
        launcher.onClosed = { [weak self] in
            self?.englishTyping.launcherClosed()
            self?.shownWelcome?.launcherClosed()
        }
        launcher.chordEvent = { [weak self] event in self?.englishTyping.chordEvent(event) ?? event }
        launcher.skilliePath = { [scriptLibrary] path in SkilliLink.skilliePath(path, folders: scriptLibrary.folders().map(\.path)) }
        launcher.runningTimers = { [timers] in timers.timers }
        launcher.timerRemaining = { [timers] timer in timers.remaining(timer) }
        launcher.onStartTimer = { [weak self] request in self?.startTimer(request) }
        launcher.onKeepAwake = { [weak self] request in self?.aiActions.keepAwake(request) }
        launcher.awakeState = { [weak self] in (self?.systemCommands.isKeepingAwake ?? false, self?.systemCommands.awakeUntil) }
        launcher.onCancelTimer = { [timers] timer in timers.cancel(timer.id) }
        // "rec Weekly sync", and the recording on now (read from memory:
        // nothing made on a key).
        launcher.onRecord = { [weak self] name in self?.recorderCenter.showCard(title: name) }
        launcher.recordingState = { [weak self] in self?.madeRecorderCenter?.launcherRow }
        launcher.onRecordingControl = { [weak self] control in self?.madeRecorderCenter?.control(control) }
        launcher.onShowRecordingFolder = { [weak self] in self?.madeRecorderCenter?.showFolder() }
        // ⌘R on the meeting's row: read from memory (the place, the link);
        // the microphone is read when pressed.
        launcher.recordLabel = { [weak self] event in
            guard let self, MeetingMoment.isRecordable(event, now: .now), self.madeRecorderCenter?.recorder.isRecording != true else { return nil }
            return event.meeting == nil && MeetingMoment.place(event.location) != nil ? "Record (in person)" : "Record"
        }
        launcher.onRecordMeeting = { [weak self] event in
            guard let self else { return }
            self.recorderCenter.recordMeeting(event, joining: event.meeting != nil && !self.meetingWatch.isInCall(event))
        }
        // Recordings made: from memory for any search, the words said off
        // the main thread (Search Recordings).
        launcher.recordingSummaries = { [weak self] in
            guard let library = self?.recordingLibrary else { return [] }
            // Never read yet (no folder at launch): read now, shown next time.
            guard library.isLoaded else {
                library.reload()
                return []
            }
            return library.summaries
        }
        launcher.searchRecordingWords = { [weak self] text in await self?.recordingLibrary.searchWords(text) ?? [] }
        launcher.onRecordingsMode = { [weak self] in self?.recordingLibrary.reload() }
        // Read again (one renamed, deleted, made): its rows follow.
        recordingLibrary.onChange = { [weak self] in self?.launcher.recordingsChanged() }
        launcher.onOpenRecording = { [weak self] name in
            guard let self else { return }
            self.recorderCenter.open(self.recordingLibrary.folder(name))
        }
        launcher.onShowRecordingFolderNamed = { [weak self] name in
            guard let self else { return }
            NSWorkspace.shared.activateFileViewerSelecting([self.recordingLibrary.folder(name)])
        }
        launcher.onCopyRecordingTranscript = { [weak self] name in self?.copyTranscript(of: name) }
        launcher.onDeleteRecording = { [weak self] summary in self?.deleteRecording(summary) }
        launcher.onAskAboutRecording = { [weak self] name, question in
            guard let self else { return }
            self.recorderCenter.ask(question, about: self.recordingLibrary.folder(name))
        }
        launcher.onRenameRecording = { [weak self] name, title in
            guard let self else { return }
            self.recorderCenter.rename(self.recordingLibrary.folder(name), to: title)
        }
        launcher.recordingProvider = { [weak self] in self?.ai.defaultModel.provider.title ?? WritingProvider.claude.title }
        toolServer.tools.recorder = { [weak self] in self?.recorderCenter }
        toolServer.tools.updateSkilli = { [weak self] in self?.checkSkilliForUpdates() ?? SoftwareUpdate.unavailable }
        aiActions.startTimer = { [weak self] request in self?.startTimer(request) ?? UUID() }
        aiActions.cancelTimer = { [timers] id in timers.cancel(id) }
        timers.onDone = { [weak self] timer in
            self?.aiActions.notify("⏱ \(timer.label.isEmpty ? "Timer" : timer.label) — \(TimerRequest.spoken(timer.seconds)), done.",
                                   caller: "Timer", run: nil, seconds: 12)
        }
        toolServer.tools.timers = timers
        launcher.windowLayouts = { [arranger] in arranger.layouts() }
        launcher.onLayout = { [weak self] layout in self?.applyLayout(layout) }
        // "save layout Coding": every window open, looked over in the editor first.
        launcher.onSaveLayout = { [layoutEditor] name in layoutEditor.capture(name: name) }
        launcher.onEditLayout = { [layoutEditor] layout in layoutEditor.edit(layout) }
        launcher.onUpdateLayout = { [layoutEditor] layout in layoutEditor.update(layout) }
        launcher.onDeleteLayout = { [weak self] layout in self?.deleteLayout(layout) }
        // ⌘K on a snippet, a quicklink, a command: the editor Settings opens
        // for it; deleted as there (`deletes`), an open pane reads it again.
        launcher.onEditSnippet = { [weak self] snippet in self?.settings.showNew(.snippet, id: snippet.id) }
        launcher.onSaveAsSnippet = { [weak self] text in self?.settings.showNew(.snippet, text: text) }
        launcher.onEditQuicklink = { [weak self] link in self?.settings.showNew(.quicklink, id: link.id.uuidString) }
        launcher.onEditCommand = { [weak self] id in self?.settings.showNew(.command, id: id) }
        launcher.onDeleteSnippet = { [weak self] snippet in
            guard let self else { return }
            self.deletes.snippet(snippet, in: self.snippetLibrary, shortcuts: self.shortcuts)
            NotificationCenter.default.post(name: SettingTools.changed, object: nil)
        }
        launcher.onDeleteQuicklink = { [weak self] link in
            guard let self else { return }
            self.deletes.quicklink(link, in: self.quicklinkStore, shortcuts: self.shortcuts)
            NotificationCenter.default.post(name: SettingTools.changed, object: nil)
        }
        launcher.onDeleteCommand = { [weak self] id in
            guard let self else { return }
            self.deletes.command(id, in: self.aiCommands)
        }
        shortcuts.deletes = deletes
        layoutEditor.onTry = { [weak self] layout in self?.applyLayout(layout) }
        displayWatch.onPlugged = { [weak self] plugged in self?.displaysPlugged(plugged) }
        displayWatch.onUnplugged = { [weak self] gone in self?.displaysUnplugged(gone) }
        // The self-test offers displays itself: nothing is plugged there.
        if case .normal = mode {
            displayWatch.start()
            if SoftwareUpdate.isConfigured { updates = SoftwareUpdate() }
        }
        // Made now: it follows which app is in front, for links to come.
        if case .normal = mode { _ = links }
        launcher.openWindows = { [arranger] in arranger.windows() }
        launcher.onFocusWindow = { [arranger] window in arranger.focus(window) }
        actions.onWindowLayout = { [weak self] id in
            guard let self, let layout = self.arranger.layouts().first(where: { $0.id == id }) else { return }
            self.applyLayout(layout)
        }
        toolServer.tools.arranger = arranger
        toolServer.tools.layoutIgnoredApps = { [preferences] in preferences.windowLayoutIgnoredApps }
        toolServer.tools.projects = editorProjects
        launcher.projects = { [editorProjects] in editorProjects.all() }
        aiActions.recentProjects = { [editorProjects] in editorProjects.all() }
        launcher.onOpenProject = { project, reveal in EditorProjects.open(project, reveal: reveal) }
        launcher.scripts = { [scriptLibrary] in scriptLibrary.all() }
        launcher.scriptInline = { [scriptLibrary] in scriptLibrary.inlineLine($0) }
        launcher.refreshInlineScripts = { [scriptLibrary] done in scriptLibrary.refreshInline(done: done) }
        launcher.onRunScript = { [weak self] command, arguments in self?.runScript(command, arguments: arguments) }
        toolServer.tools.scripts = scriptLibrary
        scriptLibrary.toolSocket = { [toolServer] in toolServer.socketPath }
        aiActions.scriptCommands = { [scriptLibrary] in scriptLibrary.all() }
        aiActions.runScript = { [weak self] command, askFirst in self?.runScript(command, arguments: [], askFirst: askFirst) }
        aiActions.appleShortcuts = { AppleShortcuts.all() }
        aiActions.runShortcut = { [weak self] shortcut, input, askFirst in self?.runShortcut(shortcut, input: input, askFirst: askFirst) }
        launcher.onRunShortcut = { [weak self] shortcut, input in self?.runShortcut(shortcut, input: input) }
        launcher.onEditShortcut = { [weak self] shortcut in self?.editShortcut(shortcut) }
        launcher.emojiSearch = { [emojiLibrary] text in emojiLibrary.search(text) }
        launcher.emojiByFeelingAvailable = { [weak self] in
            guard let self else { return false }
            return self.preferences.emojiMeaningSearch && !AskRouter.keys(self.ai).isEmpty
        }
        launcher.emojiByFeeling = { [weak self] text in
            guard let self else { return nil }
            return await self.emojiLibrary.searchByMeaning(text, keys: AskRouter.keys(self.ai))
        }
        launcher.emojiTone = { [preferences] in preferences.emojiSkinTone }
        launcher.typingKeys = { [layout] character in layout.keys(typing: character) }
        launcher.onEmoji = { [weak self] emoji, copy, saidAs in
            guard let self else { return }
            self.emojiLibrary.used(emoji)
            if let saidAs { self.emojiLibrary.learn(saidAs, for: emoji) }
            let character = emoji.character(in: self.preferences.emojiSkinTone)
            if copy {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(character, forType: .string)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                Task { await self.selection.replace(with: character) }
            }
        }
        launcher.gifLibrary = gifLibrary
        launcher.gifEditors = Set(EditorProjects.editors.map(\.bundleID))
        launcher.onGIF = { [weak self] gif, use, query in self?.useGIF(gif, use, query: query) }
        // A paste's temp file from a run before: Klipy's GIFs are not kept.
        GIFLibrary.removePasteFiles()
        currencyRates.isOn = { [preferences] in !preferences.catalogOff.contains("catalog.currency") }
        currencyRates.onChange = { [weak self] in self?.launcher.reloadSources() }
        currencyRates.start()
        launcher.currency = { [currencyRates] in currencyRates.context }
        // A tool call reads a table past its time again, as a launcher show does.
        toolServer.tools.currency = { [currencyRates] in
            currencyRates.refreshIfDue()
            return currencyRates.context
        }
        launcher.onCalculation = { [weak self] result, paste in
            guard let self else { return }
            if let conversion = result.conversion { currencyRates.picked(conversion) }
            if paste {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    Task { await self.selection.replace(with: result.copy) }
                }
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result.copy, forType: .string)
        }
        toolServer.tools.snippets = snippetLibrary
        toolServer.tools.insertSnippet = { [weak self] snippet in await self?.snippetExpander.insert(snippet) }
        launcher.clipboardMeaningAvailable = { [weak self] in
            guard let self else { return false }
            return self.preferences.clipboardMeaningSearch && !AskRouter.keys(self.ai).isEmpty
        }
        launcher.clipboardMeaning = { [weak self] request in
            guard let self, self.preferences.clipboardMeaningSearch else { return nil }
            return await self.clipboard.searchByMeaning(request, keys: AskRouter.keys(self.ai))
        }
        launcher.onClip = { [weak self] item, use in
            guard let self else { return }
            // Files moved or deleted since they were copied: said, the
            // others pasted (docs/clipboard-missing-files.md).
            let files = use == .pastePlain ? (there: [], gone: []) : self.clipboard.files(of: item)
            let gone = ClipboardFiles.line(gone: files.gone, of: files.there.count + files.gone.count, done: use == .copy ? "copied" : "pasted")
            guard self.clipboard.write(item, plain: use == .pastePlain) else {
                // Rule 6: what happened and what to do, never a bare beep.
                let line = switch (item.kind, use) {
                case (.files, _) where gone != nil: gone ?? ""
                case (.image, .pastePlain): "This image has no text to paste as plain text: ↩ pastes the image itself."
                case (.image, _): "This image is no longer in the history's folder: pick another copy with ✦C."
                default: "macOS did not take this copy on the clipboard: try it again with ✦C."
                }
                self.aiActions.notify(line, caller: "Clipboard", run: nil)
                return
            }
            Log.trace("Clipboard: \(use) \(item.kind.rawValue)")
            if let gone { self.aiActions.notify(gone, caller: "Clipboard", run: nil, seconds: 4) }
            guard use != .copy else { return }
            // Let the app that was in front get its focus back first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.selection.press("v", flags: .maskCommand)
            }
        }
        launcher.onClips = { [weak self] paste, use in
            guard let self else { return }
            let (written, gone) = self.clipboard.write(paste, plain: use == .pastePlain)
            var total = 0
            if case .files(let paths) = paste { total = paths.count }
            let line = ClipboardFiles.line(gone: gone, of: total, done: use == .copy ? "copied" : "pasted")
            guard written else {
                self.aiActions.notify(line ?? "macOS did not take these copies on the clipboard: try again with ✦C.", caller: "Clipboard", run: nil)
                return
            }
            // Never what was copied: only how much.
            Log.trace("Clipboard: several copies used as one, \(use)")
            if let line { self.aiActions.notify(line, caller: "Clipboard", run: nil, seconds: 4) }
            guard use != .copy else { return }
            // The launcher never takes the front: the app in front now
            // is the one the paste is for.
            let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard !self.launcher.isVisible, NSWorkspace.shared.frontmostApplication?.processIdentifier == target else {
                    self.aiActions.notify("The copies are on the clipboard: ⌘V pastes them.", caller: "Clipboard", run: nil, seconds: 3)
                    return
                }
                self.selection.press("v", flags: .maskCommand)
            }
        }
        launcher.onClipsInSequence = { [weak self] items in
            guard let self else { return }
            if let problem = self.clipboard.putFirstInSequence(of: items) {
                self.aiActions.notify(problem, caller: "Paste in Sequence", run: nil, seconds: 2.5)
                return
            }
            if let note = self.clipboard.sequenceNote { self.aiActions.notify(note, caller: "Paste in Sequence", run: nil, seconds: 4) }
            // The launcher never takes the front: the app in front now
            // is the one the paste is for. And only this copy: anything
            // put on the clipboard meanwhile is not pasted in its place.
            let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let written = NSPasteboard.general.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard NSPasteboard.general.changeCount == written else {
                    self.aiActions.notify("The clipboard changed before the paste: nothing was pasted.", caller: "Paste in Sequence", run: nil, seconds: 3)
                    return
                }
                guard !self.launcher.isVisible, NSWorkspace.shared.frontmostApplication?.processIdentifier == target else {
                    self.aiActions.notify("The first copy is on the clipboard: ⌘V pastes it, Paste in Sequence the next.", caller: "Paste in Sequence", run: nil, seconds: 3)
                    return
                }
                self.selection.press("v", flags: .maskCommand)
            }
        }
        launcher.onClipText = { [weak self] text in
            guard let self else { return }
            guard self.clipboard.write(text: text) else {
                self.aiActions.notify("macOS did not take this text on the clipboard: try it again with ✦C.", caller: "Clipboard", run: nil)
                return
            }
            // Never the text: only that it was pasted another way.
            Log.trace("Clipboard: a copy pasted another way, \(text.count) characters")
            // The launcher never takes the front: the app in front now
            // is the one the paste is for.
            let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
            // Let it get its focus back first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                // Another app in front meanwhile, or the launcher open
                // again: ⌘V would land there. Left on the clipboard.
                guard !self.launcher.isVisible, NSWorkspace.shared.frontmostApplication?.processIdentifier == target else {
                    self.aiActions.notify("The text is on the clipboard: ⌘V pastes it.", caller: "Clipboard", run: nil, seconds: 3)
                    return
                }
                self.selection.press("v", flags: .maskCommand)
            }
        }
        launcher.onQuitProcess = { [weak self] group, force in
            guard let self else { return }
            Task {
                let others = group.entries.count - 1
                let title = (force ? "Force Quit " : "Quit ") + group.name + (others > 0 ? " and its \(others) other process" + (others > 1 ? "es" : "") : "")
                // A quit at once: the app asks to save itself. A force quit
                // loses what is not saved: asked.
                if force {
                    guard await self.aiActions.approve(title, detail: "Unsaved changes are lost.", caller: "Kill Process", run: nil,
                                                       once: true, verb: "Force Quit", fromUser: true) != .deny else {
                        Log.trace("Kill Process: \(title), denied")
                        return
                    }
                }
                do {
                    // The app gone is the answer: nothing said.
                    let said = try Processes.quit(group, force: force)
                    Log.trace("Kill Process: \(said)")
                } catch {
                    Log.actions.notice("Kill Process: \(error.localizedDescription, privacy: .public)")
                    self.aiActions.notify(error.localizedDescription, caller: "Kill Process", run: nil)
                }
            }
        }
        launcher.onSystemCommand = { [weak self] action in self?.runMac(action) }
        launcher.onOpenFile = { [weak self] file, command, title in self?.aiActions.openFile(file, with: command, title: title) }
        actions.onMac = { [weak self] action in self?.runMac(action) }
        aiActions.systemCommands = systemCommands
        toolServer.tools.systemCommands = systemCommands
        systemCommands.pressPaste = { [selection] in
            // From the launcher or the card: the app that was in front
            // gets its focus back first.
            try? await Task.sleep(for: .milliseconds(50))
            selection.press("v", flags: .maskCommand)
        }
        systemCommands.screenshotFolders = { [preferences] in [ImageFolderWatcher.screenshotsFolder, preferences.imageFolder] }
        systemCommands.appLinkDefault = { [preferences] command in
            CleanShot.defaultVariant(of: command, lineBreaks: preferences.cleanShotTextLineBreaks)
        }
        toolServer.tools.contacts = contactBook
        launcher.contacts = contactBook
        aiActions.contacts = contactBook
        // Dictate: the contacts' names for the recognizer, only when they
        // are allowed already; the ones picked in the launcher first.
        aiActions.dictationVocabulary = { [contactBook, learning] in
            guard contactBook.isAllowed else { return .empty }
            let records = await contactBook.records()
            let me = await contactBook.me()
            let picks = learning.picks(prefix: "contact:")
            return await Task.detached(priority: .userInitiated) { DictationVocabulary(contacts: records, me: me, picks: picks) }.value
        }
        aiActions.dictateChords = { [shortcuts] in
            shortcuts.config.shortcuts.compactMap { entry in
                guard entry.action == .dictate, shortcuts.problems[entry.id] == nil, let chords = entry.chords, chords.count == 1 else { return nil }
                return chords[0]
            }
        }
        aiActions.dictationExcludedApps = { [preferences] in Set(preferences.clipboardExcludedApps) }
        aiActions.formProfiles = { [preferences] in preferences.formProfiles }
        launcher.aliases = { [preferences] in preferences.launcherAliases }
        launcher.onUninstall = { [weak self] app in self?.aiActions.runUninstall(app) }
        launcher.onSetShortcut = { [weak self] action, name in self?.recordShortcut(for: action, named: name) }
        launcher.onSetAlias = { [weak self, preferences] id, title, alias in
            // Removed (⌘K → Remove Alias, or the field left empty): ⌘Z
            // gives it back.
            if alias.trimmingCharacters(in: .whitespaces).isEmpty, preferences.launcherAliases.contains(where: { $0.id == id }) {
                self?.deletes.alias(of: id, in: preferences) { [weak self] in
                    if self?.launcher.isVisible == true { self?.launcher.refreshResults() }
                }
                return
            }
            preferences.launcherAliases = LauncherAliases.setting(alias, id: id, title: title, in: preferences.launcherAliases)
        }
        toolServer.tools.calendar = calendarBook
        launcher.calendar = calendarBook
        aiActions.calendar = calendarBook
        launcher.onShowAgenda = { [weak self] request in self?.aiActions.showAgenda(request) }
        launcher.onShowEvent = { [weak self] event in self?.aiActions.showEvent(event) }
        launcher.onCreateEvent = { [weak self] request in self?.aiActions.createEvent(request) }
        if case .selftest = mode {
            // Never the Mac's own: each check brings its events and reminders.
            calendarBook.readsTheMac = false
            reminderBook.readsTheMac = false
            // Contacts already allowed are read; never asked for there.
            contactBook.asksTheMac = false
        }
        toolServer.tools.reminders = reminderBook
        launcher.reminders = reminderBook
        aiActions.reminders = reminderBook
        launcher.onAddReminder = { [weak self] request in self?.aiActions.addReminder(request) }
        launcher.onReminderAction = { [weak self] item, choice in self?.aiActions.runReminderAction(item, choice) }
        launcher.onDeleteReminder = { [weak self] item in self?.aiActions.deleteReminder(item) }
        reminderBook.onChange = { [weak self] in self?.reminderWatch.refresh() }
        reminderWatch.onOpenReminders = { [weak self] in self?.launcher.openReminders() }
        toolServer.tools.github = githubBook
        toolServer.tools.workflows = workflows
        launcher.github = githubBook
        aiActions.github = githubBook
        launcher.showsGitHubStrip = { [preferences] in preferences.githubUnderSearch }
        launcher.onPullRequestAction = { [weak self] pullRequest, choice in self?.aiActions.runPullRequestAction(pullRequest, choice) }
        launcher.onNotice = { [weak self] message in self?.aiActions.notify(message, caller: "skil.li", run: nil, seconds: 1.5) }
        launcher.onChangedInPlace = { [weak self] in self?.aiActions.dropUndo() }
        launcher.onFailure = { [weak self] message in self?.aiActions.notify(message, caller: "skil.li", run: nil) }
        ContactBook.onFailure = { [weak self] message in self?.aiActions.notify(message, caller: "Contacts", run: nil) }
        launcher.onGitHubSettings = { [weak self] in self?.settings.show(pane: .github) }
        githubBook.onChange = { [weak self] in self?.launcher.updateGitHubStrip() }
        calendarBook.onChange = { [weak self] in self?.meetingWatch.refresh() }
        // Joined from skil.li: the menu bar counts down at once.
        calendarBook.onJoin = { [weak self] in self?.meetingWatch.refresh() }
        permissions.onCalendarGranted = { [weak self] in self?.meetingWatch.refresh() }
        meetingWatch.onOpenAgenda = { [weak self] in self?.launcher.openAgenda() }
        // Record in the meeting's menu, once in its call.
        meetingWatch.canRecord = { [weak self] in self?.madeRecorderCenter?.recorder.isRecording != true }
        meetingWatch.onRecord = { [weak self] event in self?.recorderCenter.recordMeeting(event, joining: false) }
        meetingWatch.onAlert = { [weak self] event, alert in self?.meetingCard.show(event, dark: alert.style == .dark) }
        // In the call already (Join from the menu bar, the launcher or Ask,
        // or a call on the microphone): its alert goes, the screens come back.
        meetingWatch.onInCall = { [weak self] calls in
            if let card = self?.madeMeetingCard, let event = card.event, calls.contains(MeetingBar.key(event)) { card.dismiss() }
        }
        launcher.onDeleteEvent = { [weak self] event in self?.aiActions.deleteEvent(event) }
        launcher.onShowContact = { [weak self] record in self?.aiActions.showContact(record) }
        launcher.siCommands = {
            PromptLibrary.shared.all.map { LauncherSICommand(id: $0.id, title: $0.title) }
        }
        // The Catalog ("?"): what the user made, and each action's first
        // shortcut that works; what is off in Settings → Catalog.
        launcher.catalogInput = { [weak self] in self?.catalogInput() ?? FeatureCatalog.Input() }
        launcher.catalogOff = { [preferences] in preferences.catalogOff }
        launcher.shortcutKeys = { [shortcuts] in
            var keys: [String: [Chord]] = [:]
            for entry in shortcuts.config.shortcuts where shortcuts.problems[entry.id] == nil && keys[entry.action.id] == nil {
                if let chords = entry.chords { keys[entry.action.id] = chords }
            }
            return keys
        }
        launcher.onAction = { [weak self] action in
            // Let the app that was in front get its focus back first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self?.actions.perform(action, triggeredAt: .now)
            }
        }
        launcher.onSettingsPane = { [weak self] pane, section in self?.settings.show(pane: pane, section: section) }
        launcher.onSICommand = { [weak self] id, instruction in
            // The card takes the launcher's place.
            let frame = self?.launcher.glassFrame
            // Let the app that was in front get its focus back first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self?.aiActions.run(id, triggeredAt: .now, answers: instruction.map { ["instruction": $0] } ?? [:], fromLauncher: frame)
            }
        }
        aiActions.launcherSpot = { [weak self] in self?.launcher.restingGlassFrame() ?? .zero }
        aiActions.onUndoOffered = { [weak self] in self?.settings.dropUndo() }
        aiActions.openLauncherFrame = { [weak self] in
            guard let launcher = self?.launcher, launcher.isVisible else { return nil }
            return launcher.glassFrame
        }
        handoff.claudeBinary = { [ai] in ai.subscription.binary }
        aiActions.handoff = handoff
        aiActions.handoffChoice = { [preferences] in (preferences.handoffTarget, preferences.handoffTerminal) }
        launcher.onOpenSettings = { [weak self] in
            self?.settings.show()
        }
        launcher.resolveKey = { [layout] code in layout.key(for: CGKeyCode(code)) }
        launcher.openSettingsChord = shortcuts.launcherOpenSettingsChord
        launcher.savedPlace = { [preferences] in preferences.launcherPlace }
        launcher.screenChoice = { [preferences] in preferences.launcherScreen }
        launcher.resetChoice = { [preferences] in preferences.launcherReset }
        launcher.pins = { [preferences] in preferences.launcherPins }
        launcher.onPinsChange = { [preferences] pins in preferences.launcherPins = pins }
        deletes.pins = (read: { [preferences] in preferences.launcherPins }, write: { [preferences] pins in preferences.launcherPins = pins })
        launcher.onPlaceChange = { [preferences] place in preferences.launcherPlace = place }
        actions.onOpenSettings = { [weak self] in
            self?.settings.show()
        }
        router.interceptForAI = { [weak self] key, modifiers, keyCode, event in
            guard let self else { return false }
            // The launcher opened over a card gets the keys: Esc closes the
            // launcher, not the card behind it. Only ⌘Z goes to an undo
            // card shown under it (a copy forgotten with ⌘⌫).
            if self.launcher.isVisible { return self.aiActions.undoKey(key, modifiers) }
            // A panel of skil.li's that took the keyboard to ask something
            // (a display plugged in, a meeting alert with the screens dark):
            // its keys are its own, esc included; a card behind it takes
            // only ⌘Z for its undo (rule 4).
            if self.ownWindowHasKeyboard { return self.aiActions.undoKey(key, modifiers) }
            return self.aiActions.handleKey(key, modifiers, keyCode, flags: event.flags, event: event)
        }
        router.repeatForAI = { [weak self] event in
            guard let self, !self.launcher.isVisible, !self.ownWindowHasKeyboard else { return false }
            return self.aiActions.repeatKey(event)
        }
        aiActions.onOpenSettings = { [weak self] in
            self?.settings.show(pane: .aiAccounts)
        }
        startToolServer()
        shortcuts.onEngineChange = { [weak self] engine in
            guard let self else { return }
            self.router?.replaceEngine(engine)
            self.launcher.openSettingsChord = self.shortcuts.launcherOpenSettingsChord
            // The status menu says the launcher's keys as they are now.
            if let menu = self.statusItem?.menu { self.showStatusMenuKeys(menu) }
            // ⌘Space for the launcher turns Spotlight's off, as Raycast does;
            // never from the self-test or the benchmark.
            if case .normal = self.mode {
                SpotlightKey.launcherKeysChanged(self.shortcuts.launcherEntry?.keys)
            }
        }
        shortcuts.onRecordingChange = { [weak self] recording in
            self?.router?.isRecording = recording
        }
        router.recordHandler = { [weak self] event in
            self?.shortcuts.handleRecording(event) ?? false
        }

        installStatusItem()
        preferences.onChange = { [weak self] preferences in
            self?.apply(preferences)
            // Convert Currencies turned on: the day's table now, not at the next show.
            self?.currencyRates.refreshIfDue()
        }
        apply(preferences)
        startEventTap()
        if case .normal = mode {
            // Finds Claude Code and starts the spare if the user wants it;
            // writes the built-in AI prompt files the first time.
            Task { await ai.refresh() }
            PromptLibrary.shared.reload()
        }

        #if SKILLI_SELFTEST
        if case .selftest(let outputPath, _) = mode {
            // Without Accessibility the tap never starts; report instead of hanging.
            Task {
                try? await Task.sleep(for: .seconds(8))
                guard !self.selfTestStarted else { return }
                SelfTest.emit(.init(passed: 0, failed: 1, checks: [
                    .init(name: "Event tap", passed: false, detail: "tap not running — Accessibility not granted to this build", latencyMs: nil)
                ]), to: outputPath)
                NSApp.terminate(nil)
            }
        }
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let relaunch = mode == .normal && Relaunch.quitBySystemSettings()
        if mode == .normal, let change = clipboard.storageChange {
            // Let the conversion finish opening its replacement and removing
            // the old copy before flushing and answering the original Quit.
            Task {
                await change.value
                sender.reply(toApplicationShouldTerminate: finishQuit(relaunch: relaunch) == .terminateNow)
            }
            return .terminateLater
        }
        return finishQuit(relaunch: relaunch)
    }

    private func finishQuit(relaunch: Bool) -> NSApplication.TerminateReply {
        if mode == .normal, let store = clipboard.storeForQuit, store.encrypted {
            do { try store.close() }
            catch {
                let alert = NSAlert()
                alert.messageText = "Clipboard history could not be saved."
                alert.informativeText = "Recent changes may be lost. Check available disk space and retry in Settings → Clipboard."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Quit Anyway")
                if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
            }
        }
        // System Settings quits skil.li so a permission takes effect, and on
        // macOS 26 does not open it again: skil.li does, once it has quit.
        if relaunch { Relaunch.afterExit() }
        // A recording on is closed first, its files whole (about a second,
        // before answering); its transcript waits for the next launch.
        // Nothing asked.
        madeRecorderCenter?.recorder.closeForQuit()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Better transcription's download: what came is kept to resume.
        madeBetterTranscription?.keepForQuit()
        remapper.deactivate()
        if case .benchmark = mode {} else { windowLearner.stop() }
        // The user's own input source, if the launcher had switched it.
        englishTyping.launcherClosed()
        ai.subscription.dropSpare()
        toolServer.stop()
        if case .selftest = mode { UserDefaults.standard.removePersistentDomain(forName: Self.selfTestSuite) }
    }

    /// skil.li's MCP server, for Act commands and any agent (`Skilli mcp`).
    private func startToolServer() {
        guard let toolSocketPath else { return }
        toolServer.tools.performAction = { [weak self] action in self?.actions.perform(action, triggeredAt: .now) }
        toolServer.tools.appsChanged = { [weak self] in self?.launcher.reloadSources() }
        toolServer.tools.findApp = { [weak self] name in
            // The app's own name, give or take case, accents and a version
            // ("Affinity Designer" → "Affinity Designer 2"): never whatever
            // fuzzy search ranks first.
            let wanted = name.trimmingCharacters(in: .whitespaces).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            guard wanted.count >= 2 else { return nil }
            let entries = self?.appIndex.entries ?? []
            let folded = entries.map { ($0, $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)) }
            return (folded.first { $0.1 == wanted }
                ?? folded.first { $0.1.hasPrefix(wanted + " ") || ($0.1.count >= 4 && wanted.hasPrefix($0.1 + " ")) })?.0.url
        }
        toolServer.tools.similarApps = { [weak self] name in
            guard let self else { return [] }
            return self.appIndex.search(name, usage: self.usage, limit: 5).map(\.name)
        }
        toolServer.tools.installedApps = { [weak self] in
            self?.appIndex.entries.map { ($0.name, $0.url) } ?? []
        }
        toolServer.tools.doItHere = { [weak self] goal, pid, caller, run in
            guard let self else { return AIActionController.ControlReport(app: "", outcome: .cancelled, steps: [], took: .zero) }
            return await self.aiActions.doItHere(goal, pid: pid, caller: caller, run: run, saysStop: false)
        }
        aiActions.installedApps = { [weak self] in
            self?.appIndex.entries.map { ($0.name, $0.url) } ?? []
        }
        toolServer.settingTools = settingTools
        toolServer.judge = RuleJudge { [weak self] in self.map { AskRouter.keys($0.ai) } ?? [:] }
        toolServer.presenter = aiActions
        aiActions.tools = toolServer
        toolServer.tools.skillsFolder = skillsFolder
        aiActions.agentSkills = { [weak self] in self?.agentSkills() ?? [] }
        aiActions.scheduler = scheduler
        aiActions.launcherIsOpen = { [weak self] in self?.launcher.isVisible ?? false }
        scheduler.run = { [weak self] ask in
            await self?.aiActions.runScheduled(ask) ?? ("skil.li could not run it.", true)
        }
        toolServer.start(path: toolSocketPath)
        if case .benchmark = mode {} else {
            clipboard.start()
            clipboard.imageKey = { [weak self] in self?.ai.decisionKey(for: .typeSafe) }
            imageFolder.onImage = { [weak self] url, date in
                self?.clipboard.keepImageLater(at: url, made: date, from: FileManager.default.displayName(atPath: url.deletingLastPathComponent().path))
            }
            clipboard.onKeptLater = { [weak self] in self?.launcher.clipKept() }
            if case .normal = mode {
                clipboard.tagUntagged()
                watchImageFolder()
            }
            snippetExpander.start()
            timers.restore()
            scheduler.start()
            if case .benchmark = mode {} else {
                windowLearner.start()
                usualPlaces.start()
            }
            if case .normal = mode {
                systemCommands.restoreAwake()
                autoQuitter.start()
                // A recording never stopped (a crash, the Mac lost power):
                // offered once launched; one closed as skil.li quit: its
                // transcript made, nothing asked. The recorder made only
                // for one.
                if FileManager.default.fileExists(atPath: recordingsFolder.path) {
                    let root = recordingsFolder
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(4))
                        // The list for the launcher and the pane, then Delete
                        // after's first pass.
                        self?.recordingLibrary.reload()
                        let left = await RecorderCenter.left(in: root)
                        guard let self else { return }
                        if self.preferences.recorderRetention != .never {
                            try? await Task.sleep(for: .seconds(2))
                            self.pruneRecordings()
                        }
                        self.scheduleRecordingPrune()
                        guard !left.isEmpty else { return }
                        self.recorderCenter.pickUp(left)
                    }
                }
                preferences.onRecorderRetentionChange = { [weak self] in self?.scheduleRecordingPrune() }
            }
            refreshRadios()
        }
    }

    /// What an alias can name: the launcher's items it finds again by id
    /// (`LauncherController.takesAlias`).
    private func aliasTargets() -> [SettingTools.AliasTarget] {
        var items: [(item: LauncherItem, kind: String)] = []
        items += appIndex.entries.map { (.app($0), "App") }
        items += LauncherCommand.all.map { (.command($0), "Command") }
        items += PromptLibrary.shared.all.map { (.siCommand(LauncherSICommand(id: $0.id, title: $0.title)), "\(Brand.intelligence) Command") }
        items += scriptLibrary.all().map { (.script($0, inline: nil), "Skillie") }
        items += quicklinkStore.links.map { (.quicklink($0, query: ""), "Quicklink") }
        items += arranger.layouts().map { (.layout($0), "Window Layout") }
        items += snippetLibrary.all.map { (.snippet($0), "Snippet") }
        items += (launcher.systemCommands?() ?? []).map { (.system($0.0, title: $0.1), "Mac Command") }
        // The commands that read a value and have no row of their own
        // ("Timer"): their alias then a space opens their chip.
        let rows = Set(items.map(\.item.learningID))
        return items.map { SettingTools.AliasTarget(id: $0.item.learningID, title: $0.item.title, kind: $0.kind) }
            + LauncherArgument.all.filter { !rows.contains($0.id) }.map { SettingTools.AliasTarget(id: $0.id, title: $0.title, kind: "Command") }
    }

    /// What Settings → Keys → Add Shortcut offers, as its menu names it.
    private func shortcutActions() -> [(action: SkilliAction, title: String)] {
        let actions = ActionCatalog.general + ActionCatalog.ai + ActionCatalog.windows + ActionCatalog.mac + ActionCatalog.sound()
            + ActionCatalog.settingsPanes() + ActionCatalog.appLinks() + ActionCatalog.appleShortcuts()
            + editorProjects.all().prefix(12).map { SkilliAction.mac(.project($0)) }
            + scriptLibrary.all().filter { $0.arguments.allSatisfy(\.optional) }.map { SkilliAction.mac(.script($0)) }
            + ActionCatalog.launcherCommands.flatMap(\.actions)
            + snippetLibrary.all.map { SkilliAction.snippet($0.id) } + quicklinkStore.links.map { SkilliAction.quicklink($0.id) }
        // Clipboard History is in skil.li's own list and the launcher's.
        var seen = Set<String>()
        return actions.filter { seen.insert($0.id).inserted }.map { ($0, $0.title) }
            + arranger.layouts().map { (.windowLayout($0.id), "Window Layout · \($0.name)") }
    }

    /// A Mac command or a window place from the launcher or a shortcut: a
    /// card only for what is worth saying (Keep Awake, hidden files) and for
    /// what went wrong.
    private func runMac(_ action: MacAction) {
        aiActions.runMac(action)
    }

    /// Wi-Fi's state, the Bluetooth devices and the linked apps installed,
    /// read again off the main thread at launch and each time the launcher
    /// opens: its rows use what was read last, and are redrawn when it
    /// changed.
    private func refreshRadios() {
        let before = (wifi: WiFi.cachedIsOn, devices: BluetoothDevices.cached, apps: LinkedApps.summary, shortcuts: AppleShortcuts.summary)
        Task { [weak self] in
            await Task.detached(priority: .utility) {
                _ = WiFi.isOn()
                _ = BluetoothDevices.paired()
                // CleanShot X installed, updated or gone: its rows follow.
                LinkedApps.read()
                // A shortcut made, renamed or deleted in Shortcuts: its row too.
                AppleShortcuts.read()
            }.value
            guard WiFi.cachedIsOn != before.wifi || BluetoothDevices.cached != before.devices || LinkedApps.summary != before.apps
                    || AppleShortcuts.summary != before.shortcuts else { return }
            self?.launcher.reloadSources()
        }
    }

    /// One of the user's shortcuts (Apple's Shortcuts app), as a skillie
    /// runs: asked first when Ask was unsure; what it gave back in the card,
    /// one line for a moment, more for longer (scrolls); nothing given back,
    /// nothing said (the card goes). `input`: the selection read now, or
    /// text read already.
    private func runShortcut(_ shortcut: AppleShortcut, input: ShortcutInput, askFirst: Bool = false) {
        let name = AppleShortcuts.name(of: shortcut)
        Task {
            if askFirst {
                guard await systemCommands.confirm?("Run “\(name)”?", "One of your shortcuts, run by Apple's Shortcuts.", "Run") == true else { return }
            }
            var text: String?
            switch input {
            case .none: text = nil
            case .text(let given): text = given
            case .selection:
                guard let read = await selection.read()?.text else {
                    aiActions.notify("Nothing is selected: select the text “\(name)” works on, then run it again.", caller: name, run: nil)
                    return
                }
                text = read
            }
            aiActions.notify(caller: name, working: "Running “\(name)”…", seconds: 4, perLine: 16) {
                try await AppleShortcuts.run(shortcut, input: text) ?? ""
            }
        }
    }

    /// ⌘K → Edit in Shortcuts: its editor, through Shortcuts' own link.
    private func editShortcut(_ shortcut: AppleShortcut) {
        guard let url = AppleShortcuts.current(shortcut).editURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// A skillie, as Raycast runs a Script Command: asked first when it says so;
    /// silent leaves its last line a moment, compact its last line, full
    /// output all of it, in the card. `recording`: a skillie for recordings
    /// run on one (`SKILLI_RECORDING`), `ran` told how it went.
    private func runScript(_ command: ScriptCommand, arguments: [String], askFirst: Bool = false, recording: URL? = nil,
                           ran: (@MainActor @Sendable (ScriptLibrary.Run) -> Void)? = nil) {
        Task {
            if command.needsConfirmation || askFirst {
                let detail = command.needsConfirmation ? "It asks before it runs." : command.description.isEmpty ? "One of your skillies." : command.description
                guard await systemCommands.confirm?("Run “\(command.title)”?", detail, "Run") == true else { return }
            }
            let seconds: Double = command.mode == .fullOutput ? 20 : command.mode == .silent ? 2 : 4
            // Its own tool calls (`"$SKILLI_CLI" call do_in_app …`) borrow its card.
            let id = UUID().uuidString
            aiActions.notify(caller: command.title, working: "Running “\(command.title)”…", seconds: seconds, skillie: id,
                             showsWorking: command.showsRunning) { [scriptLibrary] in
                let run: ScriptLibrary.Run
                do {
                    run = try await scriptLibrary.run(command, arguments: arguments, id: id, recording: recording)
                } catch {
                    // A run that could not start or was stopped is a run too.
                    ran?(ScriptLibrary.Run(output: error.localizedDescription, status: -1))
                    throw error
                }
                ran?(run)
                let text = command.mode == .fullOutput ? run.output.trimmingCharacters(in: .whitespacesAndNewlines) : ScriptCommand.lastLine(run.output)
                guard run.succeeded else {
                    throw ScriptLibrary.Failure(message: text.isEmpty ? "“\(command.title)” failed (exit \(run.status))." : text)
                }
                // Nothing printed: done is said by nothing (the card goes).
                return text
            }
        }
    }

    /// Homebrew; the card says it is working (it can take minutes), then
    /// what brew printed last. A formula installs at once (a command-line
    /// tool, removed as easily); an app (a cask), an upgrade or an
    /// uninstall asks first.
    private func runBrew(_ action: Homebrew.Action, _ package: BrewPackage?) {
        Task {
            let what = package.map { "“\($0.name)”" } ?? "every outdated package"
            let detail = package?.description ?? (action == .uninstall ? "Homebrew removes it." : "Homebrew downloads and installs it.")
            let asks = !(action == .install && package?.isCask == false)
            if asks {
                let verb = action.rawValue.capitalized
                guard await systemCommands.confirm?("\(verb) \(what) with Homebrew?", detail, verb) == true else { return }
            }
            aiActions.notify(caller: "Homebrew", working: "\(action.working) \(package?.name ?? "everything")… it can take a few minutes.", seconds: 8) { [homebrew] in
                try await homebrew.run(action, package)
            }
        }
    }

    /// Starts a timer: the menu bar counting down is the answer.
    @discardableResult
    private func startTimer(_ request: TimerRequest) -> UUID {
        let timer = timers.start(request)
        Log.trace("Timer started: \(timer.title)")
        return timer.id
    }

    /// Displays just plugged in: the layouts saved on them asked in the
    /// middle of the biggest (one already asked takes a dock's second
    /// display in), then Arrange as Usual when what was learned places at
    /// least half of the windows open; the layout set to always, on a
    /// display surely the one saved, put back at once; displays no layout
    /// and nothing learned know, nothing.
    private func displaysPlugged(_ plugged: [DisplayFingerprint]) {
        var all = madeDisplayPrompt.map { $0.isVisible ? $0.plugged : [] } ?? []
        for display in plugged where !all.contains(where: { $0.isSameDisplay(as: display) }) { all.append(display) }
        let layouts = arranger.layouts()
        let connected = Displays.current()
        let candidates = LayoutTrigger.candidates(for: all, connected: connected.map(\.fingerprint), layouts: layouts,
                                                  ignoredMonitors: preferences.ignoredMonitors)
        if let id = LayoutTrigger.automatic(candidates, layouts: layouts), let layout = layouts.first(where: { $0.id == id }) {
            madeDisplayPrompt?.hide()
            Log.trace("Displays: “\(layout.name)” put back without asking")
            applyLayout(layout)
            return
        }
        var offers = candidates.compactMap { candidate in
            layouts.first { $0.id == candidate.layoutID }.map { DisplayPrompt.Offer(layout: $0, certainty: candidate.certainty, exact: candidate.exact) }
        }
        if let arrange = arrangeOffer(for: all, connected: connected) { offers.append(arrange) }
        let target = connected.filter { display in all.contains { $0.isSameDisplay(as: display.fingerprint) } }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        guard !offers.isEmpty, let target else { return }
        displayPrompt.show(offers, plugged: all, centeredIn: WindowManager.bottomLeft(target.visible))
    }

    /// Arrange as Usual, for displays just plugged in: learning on, one of
    /// them not ignored, these displays not refused, and at least half of
    /// the windows open with a learned place.
    private func arrangeOffer(for plugged: [DisplayFingerprint], connected: [LayoutDisplay]) -> DisplayPrompt.Offer? {
        let here = ArrangeOffer.displaySet(connected.map(\.fingerprint))
        guard preferences.windowLearning,
              plugged.contains(where: { display in !display.builtIn && !preferences.ignoredMonitors.contains { $0.isSameDisplay(as: display) } }),
              !ArrangeOffer.refused(here, in: preferences.neverArrangeDisplays) else { return nil }
        let coverage = windowArrange.coverage()
        guard ArrangeOffer.offered(placed: coverage.placed, of: coverage.total) else { return nil }
        return .arrange(placed: coverage.placed, of: coverage.total, on: here)
    }

    /// Never Arrange on These Displays: the displays the question was asked
    /// for no longer offer Arrange as Usual when one is plugged in.
    private func neverArrange(_ here: ArrangeOffer.DisplaySet) {
        if !ArrangeOffer.refused(here, in: preferences.neverArrangeDisplays) { preferences.neverArrangeDisplays.append(here) }
        aiActions.notify("Arrange as Usual is not offered any more with \(here.label) connected. Settings → Windows to change it.",
                         caller: "Arrange Windows", run: nil, seconds: 5)
    }

    /// A display asked about went away: asked again about those left, or
    /// not at all.
    private func displaysUnplugged(_ gone: [DisplayFingerprint]) {
        guard let prompt = madeDisplayPrompt, prompt.isVisible else { return }
        let left = prompt.plugged.filter { asked in !gone.contains { $0.isSameDisplay(as: asked) } }
        guard left.count != prompt.plugged.count else { return }
        prompt.hide()
        if !left.isEmpty { displaysPlugged(left) }
    }

    /// Always Apply Without Asking (put back now too) or Never Apply
    /// Automatically, from the question.
    private func setAutomatic(_ layout: SavedWindowLayout, _ automatic: SavedWindowLayout.Automatic) {
        guard var changed = arranger.layouts().first(where: { $0.id == layout.id }) else { return }
        changed.automatic = automatic
        do {
            try arranger.store(changed)
        } catch {
            aiActions.notify(error.localizedDescription, caller: "Window Layout", run: nil)
            return
        }
        Log.trace("Window layout “\(changed.name)”: \(automatic.rawValue) when its displays are plugged in")
        if automatic == .always {
            applyLayout(changed)
        } else {
            aiActions.notify("“\(changed.name)” is not offered any more when its displays are plugged in. Settings → Windows to change it.",
                             caller: "Window Layout", run: nil, seconds: 5)
        }
    }

    /// Ignore This Monitor: nothing offered when it is plugged in again.
    private func ignoreMonitors(_ monitors: [DisplayFingerprint]) {
        for monitor in monitors where !preferences.ignoredMonitors.contains(where: { $0.isSameDisplay(as: monitor) }) {
            preferences.ignoredMonitors.append(monitor)
        }
        aiActions.notify("\(monitors.map(\.name).joined(separator: " and ")) ignored: no layout offered when plugged in. Settings → Windows to change it.",
                         caller: "Window Layout", run: nil, seconds: 5)
    }

    /// ⌘K → Set Shortcut… on an app or a "?" entry: the card asks for the
    /// keys and the next ones pressed are its shortcut (the same recorder
    /// as Settings → Keys: conflicts refused, esc cancels); then it says
    /// them. A shortcut added for it and left without keys goes again.
    func recordShortcut(for action: SkilliAction, named name: String) {
        let existing = shortcuts.entryID(for: action)
        let id = existing ?? shortcuts.add(action)
        shortcuts.beginRecording(id)
        aiActions.notify(caller: "Shortcut", working: "Press the keys for \(name): ✦ (Caps Lock) and a key, or ⌘, ⌥ or ⌃ with one. esc cancels.",
                         seconds: 3) { [weak self] in
            guard let self else { return "" }
            // Until the keys are in, refused or cancelled; the card closed
            // or a minute gone: nothing goes on recording out of sight.
            let deadline = ContinuousClock.now + .seconds(60)
            while self.shortcuts.recordingID == id, self.aiActions.popover.isVisible, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if self.shortcuts.recordingID == id { self.shortcuts.cancelRecording() }
            let chords = self.shortcuts.config.shortcuts.first { $0.id == id }?.chords
            if existing == nil, chords == nil { self.shortcuts.remove(id) }
            if let error = self.shortcuts.lastError, error.id == id { return error.message }
            guard let chords else { return "" }
            let does = if case .openApp = action { "opens" } else { "runs" }
            return "\(chords.map { $0.keycaps.joined() }.joined(separator: " ")) \(does) \(name)."
        }
    }

    /// ⌘K → Delete Layout and Settings → Windows: deleted at once, its
    /// shortcuts with it; ⌘Z in the card for 10 s puts both back (the
    /// user's own data: no question first, an undo instead).
    private func deleteLayout(_ layout: SavedWindowLayout) {
        deletes.layout(layout, in: arranger, shortcuts: shortcuts)
    }

    /// Paste in Sequence (✦K V, again and again): the next older copy in
    /// the app in front, the newest first. Seen pasted: nothing said; why
    /// nothing was, in one line.
    private func pasteInSequence() {
        if let problem = clipboard.putNextInSequence() {
            aiActions.notify(problem, caller: "Paste in Sequence", run: nil, seconds: 2.5)
            return
        }
        // Files of the copy moved or deleted since: said, the others pasted.
        if let note = clipboard.sequenceNote { aiActions.notify(note, caller: "Paste in Sequence", run: nil, seconds: 4) }
        // From the launcher, the app that was in front gets its focus back first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [selection] in
            selection.press("v", flags: .maskCommand)
        }
    }

    /// Search GIFs: ↩ pastes it animated (Markdown in a terminal or an
    /// editor), ⌘↩ and ⌘K copy it. Seen pasted: nothing said; what failed,
    /// in one line.
    private func useGIF(_ gif: GIF, _ use: GIFUse, query: String) {
        let klipy: KlipyGIF? = if case .klipy(let found) = gif { found } else { nil }
        func counted() {
            gifLibrary.used(gif)
            if let klipy { gifLibrary.shared(klipy, query: query) }
        }
        switch use {
        case .open:
            switch gif {
            case .klipy(let found): NSWorkspace.shared.open(found.full)
            case .file(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .copyLink, .copyMarkdown:
            guard let klipy else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(use == .copyLink ? klipy.full.absoluteString : klipy.markdown, forType: .string)
            counted()
        case .paste where GIFPaste.style(for: gif, frontApp: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                         editors: launcher.gifEditors) == .markdown:
            guard let klipy else { return }
            counted()
            // Let the app that was in front get its focus back first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                Task { await self.selection.replace(with: klipy.markdown) }
            }
        case .paste, .copy:
            // The app ↩ was pressed for: ⌘V goes there only if it still is in front.
            let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
            Task {
                let start = ContinuousClock.now
                do {
                    try await gifLibrary.putOnClipboard(gif)
                } catch {
                    let line = switch (gif, error as? GIFLibrary.Failure) {
                    case (.file(let url), _): "“\(url.lastPathComponent)” could not be read: it may have moved."
                    case (_, .tooLarge?): "This GIF is over 15 MB: pick another one, or use Copy Link in ⌘K."
                    default: "Klipy did not send the GIF: try again, or use Copy Link in ⌘K."
                    }
                    aiActions.notify(line, caller: "Search GIFs", run: nil)
                    return
                }
                Log.trace("GIFs: \(use == .paste ? "pasted" : "copied") in \((ContinuousClock.now - start).compact)")
                counted()
                guard use == .paste else { return }
                // From the launcher, the app that was in front gets its focus back first.
                if ContinuousClock.now - start < .milliseconds(50) { try? await Task.sleep(for: .milliseconds(50)) }
                // A slow GIF, and the launcher open again or another app in
                // front meanwhile: ⌘V would land there. Left on the clipboard.
                guard !launcher.isVisible, NSWorkspace.shared.frontmostApplication?.processIdentifier == target else {
                    aiActions.notify("The GIF is on the clipboard: ⌘V pastes it.", caller: "Search GIFs", run: nil, seconds: 3)
                    return
                }
                selection.press("v", flags: .maskCommand)
            }
        }
    }

    /// The folder Settings → Clipboard names (screenshots by default), its
    /// 20 newest images taken the first time it is watched.
    private func watchImageFolder() {
        let folder = preferences.clipboardScreenshots && preferences.clipboardHistory ? preferences.imageFolder : nil
        let done = UserDefaults.standard.stringArray(forKey: "ImageFolder.backfilled") ?? []
        let first = folder.map { !done.contains($0.path) } ?? false
        if imageFolder.watch(folder, backfill: first ? 20 : 0), first, let folder {
            UserDefaults.standard.set(done + [folder.path], forKey: "ImageFolder.backfilled")
        }
    }

    /// Every window of `layout` back in place: the windows moving are the
    /// answer. A card only when one could not be put back (with what was
    /// adapted), left longer to read the list.
    private func applyLayout(_ layout: SavedWindowLayout) {
        Task { [arranger, aiActions] in
            let report = await arranger.apply(layout)
            guard report.hasFailures else { return }
            aiActions.notify(report.message, caller: "Window Layout", run: nil, seconds: 3 + 2.5 * Double(report.changes.count))
        }
    }

    /// Why the clipboard history shows nothing, when it is not just empty.
    private var clipboardStatus: String? {
        if clipboard.storageError != nil || clipboard.changingStorage { return clipboard.protectionStatus }
        if clipboard.store == nil { return "The clipboard history could not open its file" }
        if !preferences.clipboardHistory { return "Clipboard history is off: skil.li Settings → Clipboard" }
        if !clipboard.mayRead { return "Allow skil.li to keep what you copy: Settings → Clipboard" }
        return nil
    }

    #if SKILLI_SELFTEST
    /// Reopens handled (the Dock's icon clicked): the Dock makes skil.li
    /// active before it sends this, so the self-test waits on it, not on
    /// skil.li being in front.
    static var reopens = 0
    #endif

    /// A click on skil.li's Dock icon brings the window that keeps it there
    /// (a recording's, Settings), the one last in front, minimized or not.
    /// Opening skil.li again (Finder, Spotlight, `open -a`) while none is
    /// open shows Settings: the way back when the menu bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        #if SKILLI_SELFTEST
        Self.reopens += 1
        #endif
        if let window = DockPresence.windows.first {
            if window.isMiniaturized { window.deminiaturize(nil) }
            Foreground.bring(window)
        } else {
            settings.show()
        }
        return false
    }

    /// `skilli://commands/import?…` from a web page or a shared link:
    /// Settings → Commands shows what it would add, and nothing is added
    /// until the user says so; `skilli://apps/import?…` the same in
    /// Settings → Apps; `.skilli` files (Finder, the Dock, Open With) and
    /// `skilli://skillies/import?…` the same in Settings → Skillies
    /// (docs/skillie-files.md). Every other `skilli://` link runs what it
    /// names (`LinkRunner`: asked first when it must; one skil.li does not
    /// know says so). The self-test and benchmark ignore links.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard case .normal = mode else {
            // The self-test's skillie opens its `do` links through macOS.
            if case .selftest = mode, links.opensFromMacOS { urls.forEach(links.open) }
            return
        }
        // Skillie files, all in one sheet.
        let skillieFiles = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == SkillieFile.fileExtension }
        if !skillieFiles.isEmpty {
            settings.show(pane: .skillies)
            Task { await settings.skillies.receive(files: skillieFiles) }
        }
        for url in urls where !url.isFileURL {
            if let links = SkillieImportLink.parse(url) {
                settings.show(pane: .skillies)
                Task { await settings.skillies.receive(links: links) }
                continue
            }
            // An app's links (`skilli://apps/import`): Settings → Apps shows it whole first.
            if let request = AppFileLink.parse(url) {
                settings.apps.page = nil
                settings.show(pane: .apps)
                Task { await settings.apps.receive(request) }
                continue
            }
            guard let request = CommandLink.parse(url) else {
                Log.actions.notice("Link \(url.host() ?? "", privacy: .public)")
                links.open(url)
                continue
            }
            settings.show(pane: .commands)
            Task { await aiCommands.receive(request) }
        }
    }

    /// A quicklink's address: in a tab the browser has on that site when
    /// Settings → Catalog → Quicklinks → Reuse an open tab is on and it
    /// can (`BrowserTabReuse`), else as any link. The self-test records it.
    private func openQuicklinkAddress(_ url: URL) {
        guard preferences.quicklinkReuseTab, !actions.dryRunURLs else {
            actions.perform(.openURL(url.absoluteString), triggeredAt: .now)
            return
        }
        Task {
            if await BrowserTabReuse.open(url) { return }
            actions.perform(.openURL(url.absoluteString), triggeredAt: .now)
        }
    }

    // MARK: - Event tap

    private func startEventTap() {
        guard let router else { return }
        if !watchesPermissions {
            watchesPermissions = true
            Permissions.watchChanges { [weak self] in self?.permissionsChanged() }
            router.onAccessLost = { [weak self] in self?.accessibilityLost() }
        }
        if router.start() {
            if !preferences.accessibilityWorkedOnce, case .normal = mode { preferences.accessibilityWorkedOnce = true }
            Log.input.notice("Event tap running")
            rebuildStatusMenu()
            if case .selftest(let outputPath, let scope) = mode {
                runSelfTest(outputPath: outputPath, scope: scope)
            }
            return
        }

        if !didPromptForAccessibility {
            didPromptForAccessibility = true
            if Permissions.isAccessibilityTrusted {
                // Trusted but the tap still failed: Input Monitoring is the
                // remaining gate on some setups.
                Permissions.requestInputMonitoring()
            } else if case .normal = mode {
                // The setup window explains, then asks (its Allow button):
                // only before it was ever closed (D7: closed means later)...
                if SetupWindowController.showsByItself(closedOnce: preferences.didCompleteSetup) {
                    if !setup.isVisible { showWelcome() }
                } else if SetupWindowController.accessLost(workedOnce: preferences.accessibilityWorkedOnce, trusted: false) {
                    // ...or when it worked on this Mac and is gone: never
                    // a silent shortcut. Once per launch, on its step.
                    Log.input.error("Accessibility lost: it worked on this Mac before")
                    if !setup.isVisible { showWelcome(at: .accessibility, lost: true) }
                }
            } else {
                Permissions.requestAccessibility()
            }
        }

        // No polling: tccd's next change starts it (`permissionsChanged`).
        Log.input.notice("Event tap unavailable; waiting for permission")
        rebuildStatusMenu()
    }

    /// tccd wrote a change (any app, any service): the key tap follows
    /// Accessibility, asked to WindowServer (`EventTap.isPermitted`), not
    /// to `AXIsProcessTrusted`'s cache.
    private func permissionsChanged() {
        guard let router else { return }
        if EventTap.isPermitted() {
            guard !router.isRunning else { return }
            // A tap macOS disabled is made again, not reused.
            router.stop()
            startEventTap()
        } else if router.isInstalled {
            accessibilityLost()
        }
    }

    /// Accessibility taken back while the key tap ran: the tap goes at once
    /// (left in place, it can hang every app's keyboard and mouse), and the
    /// setup window says so, on its step. Never silent.
    private func accessibilityLost() {
        guard let router, router.isInstalled else { return }
        router.stop()
        Log.input.error("Accessibility lost while the key tap ran; tap stopped")
        rebuildStatusMenu()
        if case .normal = mode, !setup.isVisible { showWelcome(at: .accessibility, lost: true) }
    }

    // MARK: - Settings

    /// Responder-chain target for the Settings… menu items (⌘,).
    @objc private func checkForUpdates() {
        updates?.checkForUpdates()
    }

    /// The launcher's Check for Updates, a link's and update_app's on
    /// skil.li: Sparkle's own window, or why this build has none.
    private func checkSkilliForUpdates() -> String {
        guard let updates else { return SoftwareUpdate.unavailable }
        updates.checkForUpdates()
        return "Checking for a newer skil.li: its window says what it finds."
    }

    @objc func showSettings(_ sender: Any?) {
        settings.show()
    }

    /// The launcher's Import from Raycast or Alfred… and the welcome's:
    /// Settings → Backup, its file asked for at once.
    private func importFromApps() {
        // An editor open there keeps its edits: the window comes forward,
        // nothing else.
        guard !settings.sheetShown else {
            settings.show()
            return
        }
        settings.show(pane: .backup)
        // Once the window shows: the panel is modal.
        DispatchQueue.main.async { [importer] in importer.choose() }
    }

    private func run(_ command: LauncherCommand.ID) {
        switch command {
        case .openSettings:
            settings.show()
        case .quit:
            NSApp.terminate(nil)
        case .resetLauncherPosition:
            preferences.launcherPlace = nil
        case .backUpNow:
            // Out of sight: one line says where it went.
            guard backup.folder != nil else {
                settings.show(pane: .backup)
                return
            }
            aiActions.notify(caller: "Backup", working: "Backing up skil.li…", seconds: 3) { [backup] in
                let url = try await backup.backUpNow()
                return "Backed up to \(BackupPane.shown(url.deletingLastPathComponent()))."
            }
        case .importFromApps:
            importFromApps()
        case .checkForUpdates:
            // Sparkle's window says the rest; a build without one says so here.
            let said = checkSkilliForUpdates()
            if updates == nil { aiActions.notify(said, caller: "Updates", run: nil, seconds: 6) }
        case .newWindowLayout:
            layoutEditor.capture(name: "")
        case .newEmptyWindowLayout:
            layoutEditor.startEmpty()
        case .newSnippet:
            settings.showNew(.snippet)
        case .newQuicklink:
            settings.showNew(.quicklink)
        case .newCommand:
            settings.showNew(.command)
        case .pasteInSequence:
            pasteInSequence()
        case .copyAvailability:
            // From a shortcut: the launcher's row shows it itself.
            aiActions.showAgenda(.availability)
        case .recordMeeting:
            recorderCenter.showCard(title: nil)
        case .importRecording:
            recorderCenter.importRecording()
        case .killProcess, .clipboardHistory, .searchSnippets, .emoji, .searchGIFs, .switchWindow, .searchMenus, .searchTabs, .searchFiles, .searchProjects, .searchHistory, .searchRecordings,
             .homebrew, .searchContacts, .agenda, .reminders, .github, .catalog:
            // Handled in the launcher: it turns into that mode.
            break
        case .welcome:
            showWelcome()
        }
    }

    private func apply(_ preferences: Preferences) {
        statusItem?.isVisible = preferences.showMenuBarIcon
        // Hidden calendars were saved by name before: by identifier now (two
        // accounts may each have a "Calendar"), turned once they can be read.
        let hidden = calendarBook.calendarIdentifiers(for: preferences.agendaHiddenCalendars)
        if hidden != Set(preferences.agendaHiddenCalendars) { preferences.agendaHiddenCalendars = hidden.sorted() }
        calendarBook.hiddenCalendars = hidden
        calendarBook.launcherMinutes = preferences.agendaLauncherMinutes
        calendarBook.calendarApp = preferences.agendaApp
        calendarBook.meetBrowser = preferences.agendaMeetBrowser
        meetingWatch.refresh()
        reminderBook.defaultList = preferences.remindersDefaultList
        reminderBook.places = preferences.reminderPlaces
        // "en arrivant à la maison" with no place saved under that name:
        // the Home or Work address on the user's card, found once on Apple
        // Maps, as Apple's Reminders does.
        reminderBook.cardPlace = { [weak self] said in
            guard let self, let kind = SavedPlace.cardAddress(for: said), let address = await self.contactBook.myAddress(kind) else { return nil }
            if let known = self.cardPlaces[address] { return known }
            guard let point = await self.settingTools.geocode(address) else { return nil }
            let place = SavedPlace(name: kind == .home ? "Home" : "Work", address: address, latitude: point.latitude, longitude: point.longitude)
            self.cardPlaces[address] = place
            return place
        }
        reminderWatch.refresh()
        // Before the strip asks: its first read goes the chosen way.
        githubBook.serverSync = preferences.githubServerSync
        githubBook.relayPublicURL = preferences.relayPublicURL
        githubBook.keepsFresh = preferences.githubUnderSearch
        menuBarSkillies.apply()
        launcher.applyGlassStyle(preferences.glassStyle.effectStyle)
        overlay.applyGlassStyle(preferences.glassStyle.effectStyle)
        aiActions.popover.applyGlassStyle(preferences.glassStyle.effectStyle)
        router?.tapSendsEscape = preferences.hyperTapSendsEscape
        router?.watchSnippetReturn(preferences.snippetExpansion && preferences.snippetExpansionMode.waitsForDelimiter)
        ai.apply()
        if case .normal = mode {
            backup.refresh()
            // Once the history runs (it takes what the folder hands over).
            if imageFolder.onImage != nil { watchImageFolder() }
            autoQuitter.schedule()
        }
        // The setting, Never place, learning: which apps are watched for new windows.
        madeUsualPlaces?.refresh()
    }

    /// What the user made, for the Catalog: the launcher's "?" and
    /// Settings → Catalog read the same.
    private func catalogInput() -> FeatureCatalog.Input {
        FeatureCatalog.Input(
            commands: PromptLibrary.shared.all.filter { $0.id != PromptLibrary.askID }.map {
                FeatureCatalog.Command(id: $0.id, title: $0.title, oneLine: PromptLibrary.catalogLine(for: $0))
            },
            snippets: snippetLibrary.all, skillies: scriptLibrary.all(), quicklinks: quicklinkStore.links, layouts: arranger.layouts(),
            appLinks: MacAction.appLinks().compactMap { if case .appLink(let command, _) = $0 { command } else { nil } },
            shortcuts: AppleShortcuts.all(),
            intelligence: Brand.intelligence
        )
    }

    private func makeSettingsContext() -> SettingsContext {
        var context = makeBaseSettingsContext()
        context.catalogInput = { [weak self] in self?.catalogInput() ?? FeatureCatalog.Input() }
        context.showSetup = { [weak self] in self?.showWelcome(at: .accessibility) }
        context.recentProjects = { [editorProjects] in editorProjects.all() }
        context.skillies = { [scriptLibrary] in scriptLibrary.all() }
        context.calendarAccounts = { [calendarBook] in calendarBook.calendarAccounts() }
        context.reminderLists = { [reminderBook] in reminderBook.listNames() }
        context.myCard = { [contactBook] in await contactBook.me() }
        context.contactNamed = { [contactBook] words in await contactBook.person(named: words) }
        context.github = githubBook
        context.canCheckRules = { [weak self] in self?.toolServer.judge?.canJudge ?? false }
        context.scheduler = scheduler
        context.agentSkills = { [weak self] in self?.agentSkills() ?? [] }
        context.showScheduledAnswer = { [weak self] ask in
            guard let self, let answer = ask.lastAnswer else { return }
            let ran = ask.lastRun.map { " · " + ScheduledAsks.moment($0) } ?? ""
            Task { await self.aiActions.presentScheduled(ask, answer: answer, failed: ask.lastFailed, status: ask.schedule.spoken + ran, by: nil) }
        }
        // Every one takes a key: one that needs an argument opens the launcher on it.
        context.scriptCommands = { [scriptLibrary] in scriptLibrary.all() }
        context.arranger = arranger
        context.tryMeetingAlert = { [weak self] alert in
            self?.meetingCard.show(MeetingCardView.sample(startingIn: TimeInterval(alert.minutes * 60)), dark: alert.style == .dark)
        }
        context.backup = backup
        context.importer = importer
        context.emoji = emojiLibrary
        context.gifs = gifLibrary
        context.recordings = recordingLibrary
        context.openRecording = { [weak self] name in
            guard let self else { return }
            self.recorderCenter.open(self.recordingLibrary.folder(name))
        }
        context.moveRecordings = { [weak self] folder in await self?.moveRecordings(to: folder) }
        context.deleteRecording = { [weak self] summary in self?.deleteRecording(summary) }
        context.betterTranscription = { [weak self] in self?.betterTranscription }
        context.hasImageKey = { [ai] in ai.decisionKey(for: .typeSafe) != nil }
        context.reopen = { [weak self] in
            guard case .normal = self?.mode else { return }
            Relaunch.afterExit()
            // Leave the restore Task before AppKit enters its termination
            // loop. A pending clipboard conversion needs the main actor.
            let main = CFRunLoopGetMain()
            CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
            CFRunLoopWakeUp(main)
        }
        context.editLayout = { [layoutEditor] layout in
            if let layout { layoutEditor.edit(layout) } else { layoutEditor.capture(name: "") }
        }
        context.updateLayout = { [layoutEditor] layout in layoutEditor.update(layout) }
        context.newEmptyLayout = { [layoutEditor] in layoutEditor.startEmpty() }
        context.setLayoutAutomatic = { [arranger] layout, automatic in
            guard var changed = arranger.layouts().first(where: { $0.id == layout.id }) else { return }
            changed.automatic = automatic
            try? arranger.store(changed)
        }
        context.applyLayout = { [weak self] layout in self?.applyLayout(layout) }
        context.deleteLayout = { [weak self] layout in self?.deleteLayout(layout) }
        context.forgetPlacements = { [weak self] in
            guard let self else { return }
            deletes.placements(in: windowLearner)
        }
        context.deletes = deletes
        context.rightsHelpers = { [handoff] in handoff.targets }
        context.openRightsHelper = { [handoff, preferences] server in
            guard let target = handoff.preferred(preferences.handoffTarget) else {
                throw HandoffLauncher.Failure(message: "Install Claude Code or Codex first.")
            }
            try handoff.launchRights(target, in: preferences.handoffTerminal, server: server)
        }
        return context
    }

    private func makeBaseSettingsContext() -> SettingsContext {
        let trigger = remapper.triggerKeyCodes.first
        return SettingsContext(
            hyperStatus: { [remapper] in remapper.settingsSummary },
            hyperIsActive: { [remapper] in !remapper.triggerKeyCodes.isEmpty },
            receivesTrigger: { [weak self] in
                guard let trigger, let router = self?.router else { return false }
                return router.receivesTrigger(trigger)
            },
            accessibilityGranted: { Permissions.isAccessibilityTrusted },
            shortcutsActive: { [weak self] in self?.router?.isRunning ?? false },
            openAccessibilitySettings: { Permissions.openAccessibilitySettings() },
            shortcuts: shortcuts,
            chooseApp: { [weak self] in self?.chooseApp() },
            ai: ai,
            aiCommands: aiCommands,
            toolSettings: toolSettings,
            clipboard: clipboard,
            permissions: permissions,
            snippets: snippetLibrary,
            windowLayouts: { [arranger] in arranger.layouts() },
            quicklinks: quicklinkStore
        )
    }

    /// Native picker for "Add Shortcut → Open App…".
    private func chooseApp() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose an App"
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: - Self-test

    private func runSelfTest(outputPath: String?, scope: String) {
        guard !selfTestStarted else { return }
        selfTestStarted = true
        #if SKILLI_SELFTEST
        let scope = SelfTest.Scope(rawValue: scope) ?? .all
        Task {
            await appIndex.reload(usage: usage)
            guard let trigger = remapper.triggerKeyCodes.first, let router else {
                SelfTest.emit(.init(passed: 0, failed: 1, checks: [
                    .init(name: "Hyper trigger", passed: false, detail: "no trigger key (Caps Lock left alone)", latencyMs: nil)
                ]), to: outputPath)
                NSApp.terminate(nil)
                return
            }
            let test = SelfTest(context: .init(
                launcher: launcher,
                actions: actions,
                selection: selection,
                layout: layout,
                overlay: overlay,
                triggerKeyCode: trigger,
                receivesTrigger: { router.receivesTrigger(trigger) },
                settings: settings,
                preferences: preferences,
                shortcuts: shortcuts,
                router: router,
                performStatusMenuSettings: { self.performStatusMenuSettings() },
                ai: ai,
                aiActions: aiActions,
                aiCommands: aiCommands,
                tools: toolServer,
                clipboard: clipboard,
                snippets: snippetLibrary,
                snippetExpander: snippetExpander,
                arranger: arranger,
                layoutEditor: layoutEditor,
                displayPrompt: displayPrompt,
                offerDisplays: { [weak self] displays in self?.displaysPlugged(displays) },
                timers: timers,
                meetingWatch: meetingWatch,
                reminderWatch: reminderWatch,
                meetingCard: meetingCard,
                autoQuitter: autoQuitter,
                backup: backup,
                menuBarSkillies: menuBarSkillies,
                awakeIndicator: awakeIndicator,
                scheduler: scheduler,
                snapshotDirectory: outputPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() },
                links: links,
                englishTyping: englishTyping,
                deletes: deletes,
                statusMenu: { [weak self] in self?.statusItem?.menu },
                statusItemFrame: { [weak self] in
                    guard let item = self?.statusItem, item.isVisible else { return nil }
                    return item.button?.window?.frame
                },
                welcome: { [weak self] step in
                    self?.showWelcome(at: step)
                    return self?.setup
                },
                reportPath: outputPath,
                recorder: { [weak self] in self?.recorderCenter },
                recordings: { [weak self] in self?.recordingLibrary },
                moveRecordings: { [weak self] folder in await self?.moveRecordings(to: folder) },
                windowLearner: windowLearner,
                betterTranscription: { [weak self] in self?.betterTranscription },
                currencyRates: currencyRates
            ))
            SelfTest.emit(await test.run(scope: scope), to: outputPath)
            NSApp.terminate(nil)
        }
        #else
        FileHandle.standardError.write(Data("This build has no self-tests (a release build: they are compiled only for development).\n".utf8))
        NSApp.terminate(nil)
        #endif
    }

    /// `pkill` sends SIGTERM, which bypasses `applicationWillTerminate`.
    /// Route it through NSApp so a Caps Lock mapping we installed is removed.
    /// Heard off the main queue, which does not run while the main thread
    /// is held: by code that does not return (2026-10-22, a self-test's
    /// Accessibility walk: SIGTERM unheard for 9 hours), or by a menu's or a
    /// modal session's loop entered from a main-queue job.
    private func routeTerminationSignal() {
        signal(SIGTERM, SIG_IGN)
        signalSource = Self.terminationSource()
    }

    private nonisolated static func terminationSource() -> DispatchSourceSignal {
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            // Still there 10 s on, the main thread is not coming back:
            // ended as SIGTERM would.
            terminateFromAnyThread(grace: .seconds(10)) {
                signal(SIGTERM, SIG_DFL)
                raise(SIGTERM)
            }
        }
        source.resume()
        return source
    }

    /// From any thread: `NSApp.terminate` on the main run loop, in the mode
    /// it runs now and in the common ones. The run loop's own blocks run
    /// inside a menu's or a modal session's loop, where the main queue does
    /// not. Still running `grace` later, `otherwise` runs.
    nonisolated static func terminateFromAnyThread(grace: DispatchTimeInterval, otherwise: @escaping @Sendable () -> Void) {
        let main = CFRunLoopGetMain()
        let terminate = {
            MainActor.assumeIsolated {
                guard !terminationAsked else { return }
                terminationAsked = true
                NSApp.terminate(nil)
            }
        }
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue, terminate)
        if let mode = CFRunLoopCopyCurrentMode(main) { CFRunLoopPerformBlock(main, mode.rawValue, terminate) }
        CFRunLoopWakeUp(main)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace, execute: otherwise)
    }

    private static var terminationAsked = false

    // MARK: - Status item

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Brand kit: monochrome S, template so macOS tints it for the menu bar.
        item.button?.image = Theme.brandTemplate(size: 18)
            ?? NSImage(systemSymbolName: "command", accessibilityDescription: "skil.li")
        statusItem = item
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()

        // Its keys are the launcher's own, on the right (`showStatusMenuKeys`).
        let open = NSMenuItem(title: Self.openItemTitle, action: #selector(openLauncher), keyEquivalent: "")
        open.target = self
        open.identifier = StatusMenuKeys.open
        menu.addItem(open)
        menu.addItem(.separator())

        let tapRunning = router?.isRunning ?? false
        menu.addItem(Self.infoItem(tapRunning ? "Shortcuts active" : "Shortcuts inactive — needs Accessibility"))
        // Filled when the menu opens (`menuNeedsUpdate`).
        let secure = Self.infoItem("")
        secure.isHidden = true
        secureInputItem = secure
        menu.addItem(secure)
        permissions.refreshAttention()
        // Until Accessibility is on: every other permission is asked where
        // its feature needs it, not here (D7).
        if SetupWindowController.isOffered(tapRunning: tapRunning, ready: permissions.isReady) {
            let grant = NSMenuItem(title: "Set Up skil.li…", action: #selector(showSetup), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }
        menu.addItem(Self.infoItem(remapper.statusDescription))
        if systemCommands.isKeepingAwake {
            let until = systemCommands.awakeUntilText.map { " (\($0))" } ?? ""
            let awake = NSMenuItem(title: AwakeStatus.turnOff + until, action: #selector(allowSleep), keyEquivalent: "")
            awake.target = self
            menu.addItem(awake)
        }
        menu.addItem(.separator())

        // Always there: what skil.li may use, and where to turn it on.
        let permissionsItem = NSMenuItem(title: "Privacy…", action: #selector(showPermissions), keyEquivalent: "")
        permissionsItem.target = self
        menu.addItem(permissionsItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: "")
        settingsItem.target = self
        settingsItem.identifier = StatusMenuKeys.settings
        menu.addItem(settingsItem)
        menu.addItem(Self.hiddenKey(",", for: settingsItem))
        // The Developer ID build only: development builds have no feed.
        if updates != nil {
            let check = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
            check.target = self
            menu.addItem(check)
        }
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit skil.li", action: #selector(quit), keyEquivalent: "")
        quit.target = self
        quit.identifier = StatusMenuKeys.quit
        menu.addItem(quit)
        menu.addItem(Self.hiddenKey("q", for: quit))

        menu.delegate = self
        statusItem.menu = menu
        showStatusMenuKeys(menu)
    }

    static let openItemTitle = ShortcutStore.launcherTitle

    /// ⌘`key` for `item` while the menu is open, drawn by `item` itself
    /// (`showStatusMenuKeys`): a hidden twin holds the key equivalent.
    private static func hiddenKey(_ key: String, for item: NSMenuItem) -> NSMenuItem {
        let twin = NSMenuItem(title: item.title, action: item.action, keyEquivalent: key)
        twin.target = item.target
        twin.isHidden = true
        twin.allowsKeyEquivalentWhenHidden = true
        return twin
    }

    /// The keys on the right of Open skil.li, Settings… and Quit, lined up
    /// as macOS lines up key equivalents, in skil.li's words: ✦ for Hyper,
    /// a chain as its keys one after the other (macOS's own key equivalents
    /// can say neither). Open skil.li says the launcher's real keys, read
    /// again each time the menu opens; without keys, nothing.
    private func showStatusMenuKeys(_ menu: NSMenu) {
        let launcher = shortcuts.launcherEntry?.chords
        let keyed: [(id: NSUserInterfaceItemIdentifier, title: String, keys: String?)] = [
            (StatusMenuKeys.open, Self.openItemTitle, launcher.flatMap { $0.isEmpty ? nil : StatusMenuKeys.text($0) }),
            (StatusMenuKeys.settings, "Settings…", StatusMenuKeys.text([Chord(.character(","), .command)])),
            (StatusMenuKeys.quit, "Quit skil.li", StatusMenuKeys.text([Chord(.character("q"), .command)]))
        ]
        let ids = Set(keyed.map(\.id))
        let others = menu.items.filter { !$0.isHidden && !$0.isSeparatorItem && !ids.contains($0.identifier ?? .init("")) }.map(\.title)
        let titles = StatusMenuKeys.titles(keyed.map { ($0.title, $0.keys) }, besides: others, font: menu.font ?? .menuFont(ofSize: 0))
        for (row, title) in zip(keyed, titles) {
            menu.items.first { $0.identifier == row.id }?.attributedTitle = title
        }
    }

    /// Secure Input pauses the tap's remapping; the launcher's registered
    /// hotkeys still work. Say which app turned it on when macOS tells us.
    static func secureInputStatus() -> String? {
        secureInputHolder().map { "Key remapping paused: Secure Input is on" + ($0.isEmpty ? "" : " in \($0)") }
    }

    /// The app holding Secure Input ("" when macOS does not say); nil while
    /// it is off.
    static func secureInputHolder() -> String? {
        guard IsSecureEventInputEnabled() else { return nil }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let pid = (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
        return pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? ""
    }

    private static func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Self-test hook: triggers the status menu's Settings… item.
    func performStatusMenuSettings() -> Bool {
        guard let menu = statusItem?.menu,
              let index = menu.items.firstIndex(where: { $0.identifier == StatusMenuKeys.settings })
        else { return false }
        menu.performActionForItem(at: index)
        return true
    }

    @objc private func openLauncher() {
        launcher.show(triggeredAt: .now)
    }

    @objc private func allowSleep() {
        Task { try? await systemCommands.run(.keepAwake) }
    }

    @objc private func showPermissions() {
        settings.show(pane: .privacy)
    }

    @objc private func showSetup() {
        showWelcome(at: .accessibility)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu, let item = secureInputItem else { return }
        let status = Self.secureInputStatus()
        item.title = status ?? ""
        item.isHidden = status == nil
        showStatusMenuKeys(menu)
    }
}

/// Keys drawn on the right of a menu item's title: one right tab stop for
/// every keyed item of the menu, past its widest title, so they line up.
@MainActor
enum StatusMenuKeys {
    static let open = NSUserInterfaceItemIdentifier("skilli.status.open")
    static let settings = NSUserInterfaceItemIdentifier("skilli.status.settings")
    static let quit = NSUserInterfaceItemIdentifier("skilli.status.quit")

    /// "✦ Space", "⌘ Space › Space".
    static func text(_ chords: [Chord]) -> String {
        chords.map(\.description).joined(separator: " › ")
    }

    static func titles(_ rows: [(title: String, keys: String?)], besides others: [String], font: NSFont) -> [NSAttributedString] {
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let titles = (rows.map(\.title) + others).map(width).max() ?? 0
        let keys = rows.compactMap(\.keys).map(width).max() ?? 0
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: ceil(titles + 28 + keys))]
        return rows.map { row in
            let title = NSMutableAttributedString(string: row.title, attributes: [.font: font, .paragraphStyle: paragraph])
            if let keys = row.keys {
                // A system color: AppKit draws it light on the highlight.
                title.append(NSAttributedString(string: "\t" + keys, attributes: [
                    .font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.secondaryLabelColor
                ]))
            }
            return title
        }
    }
}
