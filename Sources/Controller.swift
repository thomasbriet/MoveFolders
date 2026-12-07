import Cocoa
import Darwin
import NetFS
import ServiceManagement

class Controller: NSObject, NSWindowDelegate, NSApplicationDelegate, NSMenuDelegate {
    let defaultServer = "/Volumes/Archief/Artikelen-werkbestanden"
    let defaultLocal = "/Volumes/999 Games/01_Games"
    let updateGitHubOwner = "thomasbriet"
    let updateGitHubRepo = "MoveFolders"
    struct RSyncConfig {
        let path: String
        let supportsProtectArgs: Bool
        let supportsInfo: Bool
        let supportsOutFormat: Bool
        let supportsCrtimes: Bool
        let supportsXattrs: Bool
        let supportsExtendedAttributes: Bool
        let supportsNoOwner: Bool
        let supportsNoGroup: Bool
        let supportsIconv: Bool
        var supportsPerishableFilter = false
    }

    lazy var rsyncConfig: RSyncConfig = detectRsyncConfig()
    let rsyncOutFormatMarker = "__MF_CUR__:"
    let syncItemOutFormatMarker = "__MF_SYNC_ITEM__:"

    var rsyncPath: String { rsyncConfig.path }

    var window: NSWindow!
    var settingsWindow: NSPanel?
    var launchAtLoginCheckbox: NSButton?
    var launchAtLoginStatusLabel: NSTextField?
    var openLoginItemsSettingsButton: NSButton?
    var startHiddenCheckbox: NSButton?
    var statusItem: NSStatusItem?
    var tabView: NSTabView!
    var moveTabContent: NSView!
    var syncTabContent: NSView!
    var srcTable: NSTableView!
    var dstTable: NSTableView!
    var srcAdapter = TableAdapter()
    var dstAdapter = TableAdapter()
    var srcLabel: NSTextField!
    var dstLabel: NSTextField!
    var srcField: NSTextField!
    var dstField: NSTextField!
    var recentSourcePopup: NSPopUpButton!
    var recentDestinationPopup: NSPopUpButton!
    var favoritePopup: NSPopUpButton!
    var srcSort: NSPopUpButton!
    var dstSort: NSPopUpButton!
    var preScanCheckbox: NSButton!
    var skipEmptyFoldersCheckbox: NSButton!
    var deleteSourceCheckbox: NSButton!
    var xattrsCheckbox: NSButton!
    var startCopyButton: NSButton!
    var debugButton: NSButton!
    var transferLogButton: NSButton!
    var updatesButton: NSButton!
    var updateCheckInProgress = false
    var resumeButton: NSButton!
    var saveFavoriteButton: NSButton!
    var syncProfilePopup: NSPopUpButton!
    var newSyncProfileButton: NSButton!
    var saveSyncProfileButton: NSButton!
    var toggleSyncProfileButton: NSButton!
    var runSyncProfileButton: NSButton!
    var stopSyncProfileButton: NSButton!
    var syncTransferLogButton: NSButton!
    var syncStatusLabel: NSTextField!
    var syncNameLabel: NSTextField!
    var syncSrcLabel: NSTextField!
    var syncDstLabel: NSTextField!
    var syncIntervalLabel: NSTextField!
    var syncNameField: NSTextField!
    var syncSrcField: NSTextField!
    var syncDstField: NSTextField!
    var syncIntervalField: NSTextField!
    var syncEnabledCheckbox: NSButton!
    var syncDeleteExtraCheckbox: NSButton!
    var syncXattrsCheckbox: NSButton!
    var syncAutoReconnectCheckbox: NSButton!
    var chooseSyncSrcButton: NSButton!
    var chooseSyncDstButton: NSButton!
    var syncProgressTitleLabel: NSTextField!
    var syncProgressDetailLabel: NSTextField!
    var syncProgressSpeedLabel: NSTextField!
    var syncProgressBar: NSProgressIndicator!
    var chooseSrcButton: NSButton!
    var swapPathsButton: NSButton!
    var chooseDstButton: NSButton!
    var applySrcButton: NSButton!
    var backSrcButton: NSButton!
    var applyDstButton: NSButton!
    var backDstButton: NSButton!
    var preScanEnabled = false
    var skipEmptyFoldersEnabled = true
    var deleteSourceEnabled = true
    var copyXattrsEnabled = false
    var xattrsDisabledForJob = false
    var xattrsDisabledMaps: Set<String> = []
    var progressWindow: NSWindow?
    var progressIndicator: NSProgressIndicator?
    var progressLabel: NSTextField?
    var progressDetail: NSTextField?
    var progressSpeed: NSTextField?
    var progressEta: NSTextField?
    var progressPhase: NSTextField?
    var progressBarTop: NSProgressIndicator?
    var progressBarMid: NSProgressIndicator?
    var progressBarBottom: NSProgressIndicator?
    var progressCancelButton: NSButton?
    var progressPostVerifyBusy: Bool = false
    var progressFallbackMessage: String = ""
    var progressFallbackDetail: String = ""
    var progressPct: Int = 0
    var progressTaskIndex: Int = 0
    var progressTaskTotal: Int = 0
    var progressTaskName: String = ""
    var progressFileDone: Int?
    var progressFileTotal: Int?
    var progressCurrentFile: String = ""
    var progressCurrentPath: String = ""
    var progressCurrentSourcePath: String = ""
    var progressCurrentDestinationPath: String = ""
    var progressEtaText: String = ""
    var progressSpeedText: String = ""
    var progressCurrentFilePercent: Int?
    var progressTransferStartDate: Date?
    var progressTaskStartDate: Date?
    var isCopying: Bool = false
    var progressTaskOrder: [String] = []
    var progressTaskFileTotals: [String: Int] = [:]
    var progressOverallFileTotal: Int?
    var srcHistory: [String] = []
    var dstHistory: [String] = []
    var recentSourcePaths: [String] = []
    var recentDestinationPaths: [String] = []
    var favoritePresets: [FavoriteTransferPreset] = []
    var lastResumeJob: ResumableTransferJob?
    var pendingTransferQueue: [QueuedTransferRequest] = []
    // Automatische syncs pauzeren zolang een handmatige overdracht loopt. Het hervatten wacht één
    // runloop-ronde, zodat een volgende wachtrij-opdracht direct aansluit zonder dat syncs tussendoor starten.
    var transferInProgress = false {
        didSet {
            guard transferInProgress != oldValue else { return }
            if transferInProgress {
                pauseSyncsForTransfer()
            } else {
                DispatchQueue.main.async {
                    if !self.transferInProgress { self.resumeSyncsAfterTransfer() }
                }
            }
        }
    }
    // Resultaten van opeenvolgende wachtrij-opdrachten; de samenvatting volgt pas na de laatste.
    var queueRunSummaries: [TransferSummary] = []
    var queueRunResumeJobs: [ResumableTransferJob] = []
    var queueRunJobCount = 0
    var pendingSourceCleanups: [PendingSourceCleanup] = []
    let pendingCleanupCollectQueue = DispatchQueue(label: "MoveFolders.pendingCleanup.collect")
    // Een lopende overdracht gebruikt de opties van het moment waarop die is gestart of in de wachtrij gezet,
    // zodat het wijzigen van een checkbox voor een volgende opdracht de lopende overdracht niet verandert.
    var activeTransferOptions: TransferOptions?
    var queueWindow: NSWindow?
    var queueTable: NSTableView?
    var queueHeaderLabel: NSTextField?
    var queueBlockedReason: String?
    var queueStartButton: NSButton?
    var queueRemoveButton: NSButton?
    var queueClearButton: NSButton?
    let queueAdapter = TransferQueueAdapter()
    var queueButton: NSButton!
    var syncProfiles: [SyncProfile] = []
    var syncRunningProfileIds: Set<String> = []
    var syncActiveProcesses: [String: Process] = [:]
    var syncCancellationRequestedProfileIds: Set<String> = []
    var syncReconnectLastAttempt: [String: Date] = [:]
    var syncReconnectFailureCounts: [String: Int] = [:]
    var syncReconnectInProgressKeys: Set<String> = []
    var syncSFMPathsByProfile: [String: Set<String>] = [:]
    var syncSFMScannedProfileIds: Set<String> = []
    var automaticSyncsPaused = false
    var syncsPausedForTransfer = false
    // Syncs die voor een overdracht zijn gestopt; die starten direct na de overdracht opnieuw.
    var syncProfileIdsInterruptedByTransfer: Set<String> = []
    var startHiddenInMenuBar = false
    var mainFolderListsLoaded = false
    var syncTimer: DispatchSourceTimer?
    var selectedSyncProfileId: String?
    var syncProgressStates: [String: SyncProgressState] = [:]
    var srcListToken: Int = 0
    var dstListToken: Int = 0
    let recentSourceDefaults = UserDefaults(suiteName: "com.thomasbriet.MoveFolders") ?? UserDefaults.standard
    let recentSourceDefaultsKey = "recentSourcePaths"
    let recentDestinationDefaultsKey = "recentDestinationPaths"
    let favoritePresetsDefaultsKey = "favoriteTransferPresets"
    let resumeJobDefaultsKey = "lastResumeJob"
    let pendingQueueDefaultsKey = "pendingTransferQueue"
    let syncProfilesDefaultsKey = "syncProfiles"
    let syncSFMCompatibilityDefaultsKey = "syncSFMCompatibility"
    let automaticSyncsPausedDefaultsKey = "automaticSyncsPaused"
    let startHiddenInMenuBarDefaultsKey = "startHiddenInMenuBar"
    let recentSourceLimit = 5
    let favoritePresetLimit = 20
    let resumeStateQueue = DispatchQueue(label: "MoveFolders.resumeState")
    let syncStateQueue = DispatchQueue(label: "MoveFolders.syncState")
    let pendingCleanupStateQueue = DispatchQueue(label: "MoveFolders.pendingCleanup.state")
    var pendingCleanupPaths: Set<String> = []
    let transferControlQueue = DispatchQueue(label: "MoveFolders.transferControl")
    var transferCancelRequested = false
    var activeTransferProcess: Process?
    let timeTolerance: TimeInterval = 2.0
    let preScanTimeout: TimeInterval = 120
    let localPreScanTimeout: TimeInterval = 300
    let commandKillGrace: TimeInterval = 5
    let streamingOutputCaptureLimit = 4 * 1024 * 1024
    // Abort rsync only after a long period without output, not by total runtime.
    let copyTimeout: TimeInterval = 1800
    var debugWindow: NSWindow?
    var debugTextView: NSTextView?
    var debugLogRecentLines: [String] = []
    var debugLogPendingWindowLines: [String] = []
    var debugLogFlushRequested = false
    let debugLogQueue = DispatchQueue(label: "MoveFolders.debugLog")
    let debugLogRecentLineLimit = 2_500
    let debugLogWindowRefreshInterval: TimeInterval = 0.25
    var transferLogWindow: NSWindow?
    var transferLogTextView: NSTextView?
    var transferLogFileHandle: FileHandle?
    // Het log wordt bij deze grootte weggezet als overdrachten.1.log; de oudste versies vervallen.
    var transferLogBytes: UInt64 = 0
    let transferLogMaxBytes: UInt64 = 50 * 1024 * 1024
    let transferLogArchiveCount = 4
    var transferLogPendingWindowText = ""
    var transferLogWindowFlushScheduled = false
    let transferLogQueue = DispatchQueue(label: "MoveFolders.transferLog")
    let transferLogWindowRefreshInterval: TimeInterval = 0.25
    lazy var transferLogURL: URL = {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return library
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("MoveFolders", isDirectory: true)
            .appendingPathComponent("overdrachten.log")
    }()
    let logFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
    let logFormatterQueue = DispatchQueue(label: "MoveFolders.logFormatter")
    let transferLogFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()
    let transferLogFormatterQueue = DispatchQueue(label: "MoveFolders.transferLogFormatter")
    let fileInfoFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()
    let fileInfoFormatterQueue = DispatchQueue(label: "MoveFolders.fileInfoFormatter")
    let touchFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMddHHmm.ss"
        return df
    }()
    let touchFormatterQueue = DispatchQueue(label: "MoveFolders.touchFormatter")

    enum XattrChoice {
        case disableMap
        case disableJob
        case continueWithXattrs
        case cancelTransfer
    }

    struct TransferOptions: Codable {
        let preScanEnabled: Bool
        let skipEmptyFoldersEnabled: Bool
        let deleteSourceEnabled: Bool
        let copyXattrsEnabled: Bool
    }

    struct ResumableTransferJob: Codable {
        let srcPath: String
        let dstPath: String
        let items: [String]
        let options: TransferOptions
        let reason: String
        let createdAt: Date
    }

    // Bronmap die na een geslaagde overdracht niet kon worden opgeruimd doordat submappen
    // alleen-lezen zijn. Het herstellen daarvan wordt pas bij de samenvatting aangeboden.
    struct PendingSourceCleanup {
        let itemName: String
        let srcBase: String
        let dstBase: String
        let readOnlyDirectories: [String]
        let reason: String
    }

    struct QueuedTransferRequest: Codable {
        let id: String
        let srcPath: String
        let dstPath: String
        let items: [String]
        let options: TransferOptions
        let resumed: Bool
        let queuedAt: Date
    }

    struct FavoriteTransferPreset: Codable {
        let id: String
        var name: String
        var srcPath: String
        var dstPath: String
        var options: TransferOptions
        var updatedAt: Date
    }

    struct SyncProfile: Codable {
        let id: String
        var name: String
        var srcPath: String
        var dstPath: String
        var intervalMinutes: Int
        var enabled: Bool
        var deleteExtra: Bool
        var copyXattrs: Bool
        var autoReconnect: Bool?
        var srcRemountURL: String?
        var srcRelativePathOnVolume: String?
        var dstRemountURL: String?
        var dstRelativePathOnVolume: String?
        var lastRunAt: Date?
        var lastStatus: String
        var consecutiveFailures: Int
        var updatedAt: Date
    }

    struct SyncSFMCompatibilityState: Codable {
        var pathsByProfile: [String: [String]]
        var scannedProfileIds: [String]
    }

    struct SyncSFMPreparationResult {
        var paths: Set<String>
        var roots: Set<String>
        var cancelled: Bool
    }

    struct SyncSFMTransferResult {
        var copied: Int
        var skipped: Int
        var deleted: Int
        var failures: [String]
        var cancelled: Bool
        var affectedDirectories: Set<String>
    }

    struct NetworkMountInfo {
        let remountURL: String
        let relativePath: String
    }

    struct SyncProgressState {
        var percent: Int
        var speed: String
        var eta: String
        var detail: String
        var status: String
        var isRunning: Bool
        var succeeded: Bool?
    }

    struct SyncTimestampRepairResult {
        var repaired: Int
        var failed: Int
        var cancelled: Bool
    }

    struct DirectoryTimestampRepairFailure {
        let path: String
        let reason: String
    }

    struct DirectoryTimestampRepairResult {
        var repaired: Int
        var failures: [DirectoryTimestampRepairFailure]
        var cancelled: Bool
    }

    enum SyncTimestampRepairOutcome {
        case repaired
        case skipped
        case failed(String)
    }

    func alert(_ msg: String) {
        log("Alert: \(msg)")
        let alert = NSAlert()
        alert.messageText = msg
        alert.runModal()
    }
}
