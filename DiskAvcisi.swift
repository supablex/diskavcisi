import Cocoa
import Quartz
import CryptoKit
import UniformTypeIdentifiers

// MARK: - Yardımcılar

func formatBytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

let numberFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
}()

func formatCount(_ n: Int) -> String { numberFormatter.string(from: NSNumber(value: n)) ?? "\(n)" }

let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .none
    return f
}()

func abbreviate(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

final class CancelFlag {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
}

// MARK: - Model

enum Category: Int, CaseIterable {
    case video, image, audio, archive, app, document, developer, other

    var title: String {
        switch self {
        case .video: return "Video"
        case .image: return "Fotoğraf / Görsel"
        case .audio: return "Ses / Müzik"
        case .archive: return "Arşiv / Disk Görüntüsü"
        case .app: return "Uygulama"
        case .document: return "Belge"
        case .developer: return "Önbellek / Geliştirici / VM"
        case .other: return "Diğer"
        }
    }

    var color: NSColor {
        switch self {
        case .video: return .systemPurple
        case .image: return .systemGreen
        case .audio: return .systemPink
        case .archive: return .systemOrange
        case .app: return .systemBlue
        case .document: return .systemTeal
        case .developer: return .systemBrown
        case .other: return .systemGray
        }
    }

    private static let extensions: [(Category, Set<String>)] = [
        (.video, ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "mpg", "mpeg", "3gp", "mts", "m2ts", "ts", "vob", "fcpbundle", "braw", "prproj"]),
        (.image, ["jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "bmp", "raw", "cr2", "cr3", "nef", "arw", "dng", "raf", "orf", "psd", "psb", "webp", "svg", "photoslibrary", "photolibrary", "aplibrary"]),
        (.audio, ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus", "caf", "alac", "logicx", "band", "m4b"]),
        (.archive, ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "dmg", "iso", "pkg", "mpkg", "img", "sparseimage", "sparsebundle", "ipsw", "xip", "cab"]),
        (.document, ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "txt", "rtf", "epub", "odt", "ods", "odp", "csv", "md"]),
        (.developer, ["vmdk", "vdi", "qcow2", "hdd", "pvm", "utm", "vhd", "vhdx", "ipa", "xcarchive", "log", "raw", "o", "a", "dylib", "framework", "sqlite", "db", "pack"]),
    ]

    private static let developerMarkers = [
        "/Library/Caches/", "/DerivedData/", "/node_modules/", "/.npm/", "/.cache/", "/CoreSimulator/",
        "/Library/Developer/", "/.gradle/", "/.docker/", "/Containers/com.docker", "/.Trash/", "/Pods/",
        "/.cargo/", "/.rustup/", "/Homebrew/", "/.m2/", "/Parallels/", "/.vagrant.d/",
    ]

    static func detect(_ url: URL) -> Category {
        let ext = url.pathExtension.lowercased()
        if ext == "app" { return .app }
        let path = url.path
        if developerMarkers.contains(where: { path.contains($0) }) { return .developer }
        for (category, set) in extensions where set.contains(ext) { return category }
        return .other
    }
}

final class Entry {
    let url: URL
    let path: String
    let name: String
    let parentPath: String
    var size: Int64
    let byteCount: Int64
    let modified: Date?
    let isFolder: Bool
    let isPackage: Bool
    let category: Category
    var group = 0

    init(url: URL, size: Int64, byteCount: Int64, modified: Date?, isFolder: Bool, isPackage: Bool) {
        self.url = url
        self.path = url.path
        self.name = url.lastPathComponent
        self.parentPath = url.deletingLastPathComponent().path
        self.size = size
        self.byteCount = byteCount
        self.modified = modified
        self.isFolder = isFolder
        self.isPackage = isPackage
        self.category = isFolder ? .other : Category.detect(url)
    }
}

final class ScanResult {
    let root: URL
    let minSize: Int64
    var files: [Entry] = []
    var dirSizes: [String: Int64] = [:]
    var children: [String: [String]] = [:]
    var fileCount = 0
    var runningTotal: Int64 = 0
    var total: Int64 = 0
    var unreadable = 0
    var cancelled = false
    var duration: TimeInterval = 0

    init(root: URL, minSize: Int64) {
        self.root = root
        self.minSize = minSize
    }
}

// MARK: - Tarayıcı

final class Scanner {
    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isVolumeKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey,
    ]
    static let keySet = Set(keys)

    let root: URL
    let minSize: Int64
    let includeHidden: Bool
    let flag = CancelFlag()
    var onProgress: ((Int, Int64, String, [Entry]) -> Void)?

    private let fm = FileManager()
    private var lastReport = Date.distantPast
    private let skipped: Set<String>

    init(root: URL, minSize: Int64, includeHidden: Bool) {
        self.root = root
        self.minSize = minSize
        self.includeHidden = includeHidden
        // Tüm disk taranırken salt okunur sistem birimi ve diğer diskler atlanır
        skipped = root.path == "/" ? ["/System", "/dev", "/Volumes"] : []
    }

    func run() -> ScanResult {
        let start = Date()
        let r = ScanResult(root: root, minSize: minSize)
        r.total = scan(root, r)
        r.dirSizes[root.path] = r.total
        r.cancelled = flag.isCancelled
        r.duration = Date().timeIntervalSince(start)
        return r
    }

    private func allocated(_ v: URLResourceValues) -> Int64 {
        Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
    }

    private func report(_ dir: URL, _ r: ScanResult) {
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.3 else { return }
        lastReport = now
        let count = r.fileCount, bytes = r.runningTotal, path = dir.path, files = r.files
        let callback = onProgress
        DispatchQueue.main.async { callback?(count, bytes, path, files) }
    }

    private func scan(_ dir: URL, _ r: ScanResult) -> Int64 {
        if flag.isCancelled { return 0 }
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Scanner.keys,
                                                 options: includeHidden ? [] : [.skipsHiddenFiles])
        } catch {
            r.unreadable += 1
            return 0
        }
        var total: Int64 = 0
        var subdirs: [String] = []
        for url in entries {
            if flag.isCancelled { break }
            guard let v = try? url.resourceValues(forKeys: Scanner.keySet), v.isSymbolicLink != true else { continue }
            if v.isDirectory == true {
                let path = url.path
                if v.isVolume == true || skipped.contains(path) { continue }
                if v.isPackage == true {
                    let (size, bytes) = packageSize(url, r)
                    total += size
                    if size >= minSize {
                        r.files.append(Entry(url: url, size: size, byteCount: bytes, modified: v.contentModificationDate,
                                             isFolder: false, isPackage: true))
                    }
                } else {
                    let size = scan(url, r)
                    r.dirSizes[path] = size
                    subdirs.append(path)
                    total += size
                }
            } else {
                let size = allocated(v)
                total += size
                r.fileCount += 1
                r.runningTotal += size
                if size >= minSize {
                    r.files.append(Entry(url: url, size: size, byteCount: Int64(v.fileSize ?? 0),
                                         modified: v.contentModificationDate, isFolder: false, isPackage: false))
                }
                if r.fileCount & 511 == 0 { report(dir, r) }
            }
        }
        r.children[dir.path] = subdirs
        return total
    }

    private func packageSize(_ url: URL, _ r: ScanResult) -> (Int64, Int64) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        guard let e = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else {
            return (0, 0)
        }
        var size: Int64 = 0, bytes: Int64 = 0
        let keySet = Set(keys)
        for case let u as URL in e {
            if flag.isCancelled { break }
            guard let v = try? u.resourceValues(forKeys: keySet), v.isRegularFile == true else { continue }
            let s = allocated(v)
            size += s
            bytes += Int64(v.fileSize ?? 0)
            r.fileCount += 1
            r.runningTotal += s
            if r.fileCount & 511 == 0 { report(url, r) }
        }
        return (size, bytes)
    }
}

// MARK: - Kopya bulucu

enum DuplicateFinder {
    static func hash(_ url: URL, limit: Int?, flag: CancelFlag) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var read = 0
        while !flag.isCancelled {
            let count = limit.map { min(4 << 20, $0 - read) } ?? (4 << 20)
            if count <= 0 { break }
            let data: Data? = autoreleasepool { try? handle.read(upToCount: count) }
            guard let data, !data.isEmpty else { break }
            hasher.update(data: data)
            read += data.count
        }
        if flag.isCancelled { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func wasted(_ group: [Entry]) -> Int64 { (group.first?.size ?? 0) * Int64(group.count - 1) }

    static func find(_ files: [Entry], flag: CancelFlag, progress: @escaping (Int, Int) -> Void) -> [[Entry]] {
        let sameSize = Dictionary(grouping: files.filter { $0.byteCount > 0 }, by: \.byteCount).values.filter { $0.count > 1 }
        let total = sameSize.reduce(0) { $0 + $1.count }
        var done = 0
        var groups: [[Entry]] = []
        for candidates in sameSize {
            var quick: [String: [Entry]] = [:]
            for e in candidates {
                if flag.isCancelled { return [] }
                if let key = hash(e.url, limit: 1 << 20, flag: flag) { quick[key, default: []].append(e) }
            }
            for group in quick.values where group.count > 1 {
                if group[0].byteCount <= 1 << 20 {
                    groups.append(group)
                    continue
                }
                var full: [String: [Entry]] = [:]
                for e in group {
                    if flag.isCancelled { return [] }
                    if let key = hash(e.url, limit: nil, flag: flag) { full[key, default: []].append(e) }
                }
                groups += full.values.filter { $0.count > 1 }
            }
            done += candidates.count
            let d = done
            DispatchQueue.main.async { progress(d, total) }
        }
        return groups
            .map { $0.sorted { $0.path < $1.path } }
            .sorted { wasted($0) > wasted($1) }
    }
}

// MARK: - Görünümler

final class DiskBar: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var text = "" { didSet { needsDisplay = true; toolTip = text } }

    override var intrinsicContentSize: NSSize { NSSize(width: 250, height: 30) }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        (text as NSString).draw(at: NSPoint(x: 0, y: 12), withAttributes: attrs)
        let track = NSRect(x: 0, y: 2, width: bounds.width, height: 7)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: 3.5, yRadius: 3.5).fill()
        let color: NSColor = fraction > 0.9 ? .systemRed : fraction > 0.75 ? .systemOrange : .controlAccentColor
        color.setFill()
        let used = NSRect(x: 0, y: 2, width: track.width * CGFloat(min(1, max(0, fraction))), height: 7)
        NSBezierPath(roundedRect: used, xRadius: 3.5, yRadius: 3.5).fill()
    }
}

final class BarView: NSView {
    var fraction: Double = 0
    var color: NSColor = .controlAccentColor

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 4, y: (bounds.height - 8) / 2, width: bounds.width - 8, height: 8)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: 4, yRadius: 4).fill()
        guard fraction > 0 else { return }
        let width = max(4, track.width * CGFloat(min(1, fraction)))
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: width, height: 8), xRadius: 4, yRadius: 4).fill()
    }
}

final class ListTable: NSTableView {
    weak var controller: MainController?

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        if plain && event.charactersIgnoringModifiers == " " {
            controller?.toggleQuickLook(nil)
            return
        }
        if plain && (event.keyCode == 36 || event.keyCode == 76) {
            controller?.activateSelection()
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { controller?.copyPaths(sender) }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = controller
        panel.delegate = controller
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

// MARK: - Ana pencere

final class MainController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate,
    NSMenuItemValidation, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    let window: NSWindow
    let table = ListTable()
    let locationPopup = NSPopUpButton()
    let scanButton = NSButton(title: "Tara", target: nil, action: nil)
    let minPopup = NSPopUpButton()
    let hiddenCheck = NSButton(checkboxWithTitle: "Gizli klasörler (Library vb.)", target: nil, action: nil)
    let diskBar = DiskBar()
    let modeControl = NSSegmentedControl(labels: ["Büyük Dosyalar", "Klasörler", "Kopyalar"], trackingMode: .selectOne,
                                         target: nil, action: nil)
    let categoryPopup = NSPopUpButton()
    let agePopup = NSPopUpButton()
    let searchField = NSSearchField()
    let upButton = NSButton(title: "Üst Klasör", target: nil, action: nil)
    let pathLabel = NSTextField(labelWithString: "")
    let dupScanButton = NSButton(title: "Kopyaları Yeniden Ara", target: nil, action: nil)
    let dupSelectButton = NSButton(title: "Fazlalıkları Seç", target: nil, action: nil)
    let dupLabel = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let statusLabel = NSTextField(labelWithString: "")
    let accessButton = NSButton(title: "", target: nil, action: nil)
    let selectionLabel = NSTextField(labelWithString: "")
    let revealButton = NSButton(title: "Finder'da Göster", target: nil, action: nil)
    let quickLookButton = NSButton(title: "Hızlı Bakış", target: nil, action: nil)
    let trashButton = NSButton(title: "Çöp Sepetine Taşı", target: nil, action: nil)
    var folderBar: NSStackView!
    var dupBar: NSStackView!

    let home = FileManager.default.homeDirectoryForCurrentUser.path
    lazy var presets: [(String, String)] = [
        ("Ana Klasör (~)", home),
        ("İndirilenler", home + "/Downloads"),
        ("Masaüstü", home + "/Desktop"),
        ("Belgeler", home + "/Documents"),
        ("Kitaplık (uygulama verileri, önbellekler)", home + "/Library"),
        ("Uygulamalar", "/Applications"),
        ("Tüm Disk", "/"),
    ]

    var rootURL: URL
    var scanner: Scanner?
    var result: ScanResult?
    var liveFiles: [Entry] = []
    var filesByParent: [String: [Entry]] = [:]
    var rows: [Entry] = []
    var barBase: Int64 = 0
    var mode = 0
    var currentFolder = "/"
    var dupGroups: [[Entry]]?
    var dupFlag: CancelFlag?
    var sortKey = "size"
    var sortAscending = false
    var iconCache: [String: NSImage] = [:]
    let defaults = UserDefaults.standard

    override init() {
        let saved = UserDefaults.standard.string(forKey: "root")
        let path = saved.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        rootURL = URL(fileURLWithPath: path, isDirectory: true)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        currentFolder = rootURL.path
        buildWindow()
    }

    // MARK: Arayüz

    private func hstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = spacing
        s.alignment = .centerY
        s.detachesHiddenViews = true
        s.setHuggingPriority(.defaultHigh, for: .vertical)
        return s
    }

    private func spacer() -> NSView {
        let v = NSView()
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    private func wire(_ control: NSControl, _ action: Selector) {
        control.target = self
        control.action = action
    }

    private func buildWindow() {
        window.title = "Disk Avcısı"
        window.minSize = NSSize(width: 860, height: 460)
        window.setFrameAutosaveName("DiskAvcisiMain")
        if !window.setFrameUsingName("DiskAvcisiMain") { window.center() }

        rebuildLocations()
        wire(locationPopup, #selector(locationChanged(_:)))
        scanButton.bezelStyle = .rounded
        scanButton.keyEquivalent = "\r"
        wire(scanButton, #selector(scanOrStop(_:)))

        for mb in [1, 10, 50, 100, 250, 500, 1000, 5000] {
            minPopup.addItem(withTitle: mb >= 1000 ? "\(mb / 1000) GB" : "\(mb) MB")
            minPopup.lastItem?.tag = mb
        }
        let savedMin = defaults.integer(forKey: "minMB")
        minPopup.selectItem(withTag: savedMin > 0 ? savedMin : 100)
        wire(minPopup, #selector(minChanged(_:)))

        hiddenCheck.state = defaults.object(forKey: "hidden") as? Bool == false ? .off : .on
        wire(hiddenCheck, #selector(hiddenChanged(_:)))

        modeControl.selectedSegment = 0
        wire(modeControl, #selector(modeChanged(_:)))

        categoryPopup.addItem(withTitle: "Tüm Türler")
        categoryPopup.lastItem?.tag = -1
        for c in Category.allCases {
            categoryPopup.addItem(withTitle: c.title)
            categoryPopup.lastItem?.tag = c.rawValue
            categoryPopup.lastItem?.image = swatch(c.color)
        }
        wire(categoryPopup, #selector(filterChanged(_:)))

        for (title, months) in [("Her tarih", 0), ("3 aydan eski", 3), ("6 aydan eski", 6), ("1 yıldan eski", 12),
                                ("2 yıldan eski", 24), ("5 yıldan eski", 60)] {
            agePopup.addItem(withTitle: title)
            agePopup.lastItem?.tag = months
        }
        agePopup.toolTip = "Son değiştirilme tarihine göre"
        wire(agePopup, #selector(filterChanged(_:)))

        searchField.placeholderString = "Ad veya yolda ara"
        searchField.widthAnchor.constraint(equalToConstant: 230).isActive = true
        wire(searchField, #selector(filterChanged(_:)))

        upButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil)
        upButton.imagePosition = .imageLeading
        upButton.bezelStyle = .rounded
        wire(upButton, #selector(goUp(_:)))
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.init(10), for: .horizontal)

        wire(dupScanButton, #selector(findDuplicates(_:)))
        wire(dupSelectButton, #selector(selectExtras(_:)))
        dupSelectButton.toolTip = "Her gruptaki en eski dosya kalır, diğerleri seçilir"
        dupLabel.lineBreakMode = .byTruncatingTail
        dupLabel.setContentCompressionResistancePriority(.init(10), for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.init(10), for: .horizontal)
        accessButton.bezelStyle = .inline
        accessButton.isHidden = true
        wire(accessButton, #selector(openFullDiskAccess(_:)))
        selectionLabel.alignment = .right
        wire(revealButton, #selector(revealInFinder(_:)))
        wire(quickLookButton, #selector(toggleQuickLook(_:)))
        trashButton.hasDestructiveAction = true
        wire(trashButton, #selector(moveToTrash(_:)))

        buildTable()
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.setContentHuggingPriority(.init(1), for: .vertical)

        let top = hstack([locationPopup, scanButton, NSTextField(labelWithString: "En az:"), minPopup, hiddenCheck, spacer(), diskBar])
        let filters = hstack([modeControl, categoryPopup, agePopup, spacer(), searchField])
        folderBar = hstack([upButton, pathLabel])
        dupBar = hstack([dupScanButton, dupSelectButton, dupLabel])
        let bottom = hstack([spinner, statusLabel, accessButton, spacer(), selectionLabel, revealButton, quickLookButton, trashButton])

        let stack = NSStackView(views: [top, filters, folderBar, dupBar, scroll, bottom])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        for v in stack.arrangedSubviews {
            v.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 14).isActive = true
            v.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -14).isActive = true
        }
        diskBar.widthAnchor.constraint(equalToConstant: 250).isActive = true
        diskBar.heightAnchor.constraint(equalToConstant: 30).isActive = true

        statusLabel.stringValue = "Bir konum seçin ve Tara'ya basın (⌘R)."
        updateDisk()
        updateBars()
        updateSelectionInfo()
    }

    private func buildTable() {
        table.controller = self
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        table.style = .fullWidth
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.autosaveName = "DiskAvcisiTable"

        func column(_ id: String, _ title: String, _ width: CGFloat, sort: String?, ascending: Bool = true) {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            c.minWidth = 40
            if let sort { c.sortDescriptorPrototype = NSSortDescriptor(key: sort, ascending: ascending) }
            table.addTableColumn(c)
        }
        column("name", "Ad", 300, sort: "name")
        column("size", "Boyut", 85, sort: "size", ascending: false)
        column("bar", "Oran", 110, sort: nil)
        column("group", "Grup", 55, sort: nil)
        column("kind", "Tür", 150, sort: "kind")
        column("date", "Değiştirilme", 105, sort: "date", ascending: false)
        column("path", "Konum", 360, sort: "path")
        table.tableColumn(withIdentifier: .init("size"))?.headerCell.alignment = .right
        table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        // Bağlamadan önce sıralama ayarlanmalı; yoksa arayüz hazır olmadan reloadRows tetiklenir.
        table.dataSource = self
        table.delegate = self

        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
    }

    private func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
    }

    func rebuildLocations() {
        locationPopup.removeAllItems()
        let menu = locationPopup.menu!
        func add(_ title: String, _ path: String?) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = path
            if let path {
                let icon = NSWorkspace.shared.icon(forFile: path)
                icon.size = NSSize(width: 16, height: 16)
                item.image = icon
            }
            menu.addItem(item)
        }
        for (title, path) in presets { add(title, path) }
        if !presets.contains(where: { $0.1 == rootURL.path }) {
            menu.addItem(.separator())
            add(abbreviate(rootURL.path), rootURL.path)
        }
        menu.addItem(.separator())
        add("Başka Klasör Seç…", nil)
        if let item = menu.items.first(where: { $0.representedObject as? String == rootURL.path }) {
            locationPopup.select(item)
        }
    }

    func buildMenu() {
        let main = NSMenu()
        func item(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                  _ mods: NSEvent.ModifierFlags = .command, mine: Bool = true, tag: Int = 0) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.tag = tag
            if mine { i.target = self }
            menu.addItem(i)
        }
        func submenu(_ title: String) -> NSMenu {
            let m = NSMenu(title: title)
            let holder = NSMenuItem()
            holder.submenu = m
            main.addItem(holder)
            return m
        }

        let app = submenu("Disk Avcısı")
        item(app, "Disk Avcısı Hakkında", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), mine: false)
        app.addItem(.separator())
        item(app, "Disk Avcısı'nı Gizle", #selector(NSApplication.hide(_:)), "h", mine: false)
        item(app, "Diğerlerini Gizle", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], mine: false)
        app.addItem(.separator())
        item(app, "Disk Avcısı'ndan Çık", #selector(NSApplication.terminate(_:)), "q", mine: false)

        let file = submenu("Dosya")
        item(file, "Tara / Durdur", #selector(scanOrStop(_:)), "r")
        item(file, "Klasör Seç…", #selector(chooseFolder(_:)), "o")
        file.addItem(.separator())
        item(file, "Çöp Sepetini Boşalt…", #selector(emptyTrash(_:)), "\u{8}", [.command, .shift])
        item(file, "Tam Disk Erişimi Ayarları…", #selector(openFullDiskAccess(_:)))
        file.addItem(.separator())
        item(file, "Pencereyi Kapat", #selector(NSWindow.performClose(_:)), "w", mine: false)

        let edit = submenu("Düzen")
        item(edit, "Kes", #selector(NSText.cut(_:)), "x", mine: false)
        item(edit, "Kopyala", #selector(NSText.copy(_:)), "c", mine: false)
        item(edit, "Yapıştır", #selector(NSText.paste(_:)), "v", mine: false)
        item(edit, "Tümünü Seç", #selector(NSText.selectAll(_:)), "a", mine: false)
        edit.addItem(.separator())
        item(edit, "Ara", #selector(focusSearch(_:)), "f")

        let view = submenu("Görünüm")
        item(view, "Büyük Dosyalar", #selector(selectMode(_:)), "1", tag: 0)
        item(view, "Klasörler", #selector(selectMode(_:)), "2", tag: 1)
        item(view, "Kopyalar", #selector(selectMode(_:)), "3", tag: 2)
        view.addItem(.separator())
        item(view, "Üst Klasör", #selector(goUp(_:)), String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)))

        let items = submenu("Öğe")
        addItemActions(to: items, withShortcuts: true)

        let windowMenu = submenu("Pencere")
        item(windowMenu, "Küçült", #selector(NSWindow.performMiniaturize(_:)), "m", mine: false)
        item(windowMenu, "Yakınlaştır", #selector(NSWindow.performZoom(_:)), mine: false)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = main
    }

    private func addItemActions(to menu: NSMenu, withShortcuts: Bool) {
        func add(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: withShortcuts ? key : "")
            i.keyEquivalentModifierMask = mods
            i.target = self
            menu.addItem(i)
        }
        add("Aç", #selector(openItems(_:)), "o", [.command, .shift])
        add("Finder'da Göster", #selector(revealInFinder(_:)), "\r")
        add("Hızlı Bakış", #selector(toggleQuickLook(_:)), "y")
        add("Yolu Kopyala", #selector(copyPaths(_:)), "c", [.command, .option])
        menu.addItem(.separator())
        add("Bulunduğu Klasöre Git", #selector(goToContainingFolder(_:)), "g")
        add("Bu Klasörü Tara", #selector(scanSelectedFolder(_:)), "r", [.command, .shift])
        menu.addItem(.separator())
        add("Çöp Sepetine Taşı", #selector(moveToTrash(_:)), "\u{8}")
        add("Kalıcı Olarak Sil…", #selector(deletePermanently(_:)), "\u{8}", [.command, .option])
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(table)
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        startScan()
    }

    // MARK: Durum

    var selectedMinSize: Int64 { Int64(max(1, minPopup.selectedTag())) * 1_000_000 }
    var selectedCategory: Category? { Category(rawValue: categoryPopup.selectedTag()) }
    var ageCutoff: Date? {
        let months = agePopup.selectedTag()
        return months > 0 ? Calendar.current.date(byAdding: .month, value: -months, to: Date()) : nil
    }

    func selectedEntries() -> [Entry] {
        table.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0] : nil }
    }

    func updateDisk() {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let v = try? rootURL.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity, total > 0 else {
            diskBar.text = ""
            return
        }
        let free = v.volumeAvailableCapacityForImportantUsage.map { Int64($0) } ?? Int64(v.volumeAvailableCapacity ?? 0)
        diskBar.fraction = 1 - Double(free) / Double(total)
        diskBar.text = "\(v.volumeName ?? "Disk"): \(formatBytes(free)) boş / \(formatBytes(Int64(total)))"
    }

    func updateBars() {
        folderBar.isHidden = mode != 1
        dupBar.isHidden = mode != 2
        table.tableColumn(withIdentifier: .init("group"))?.isHidden = mode != 2
        upButton.isEnabled = result != nil && currentFolder != rootURL.path
        if let r = result {
            let size = r.dirSizes[currentFolder] ?? 0
            pathLabel.stringValue = "\(abbreviate(currentFolder))  —  \(formatBytes(size))   (çift tıklayarak içine girin)"
        } else {
            pathLabel.stringValue = "Klasör boyutları tarama bitince görünür."
        }
        dupSelectButton.isEnabled = !(dupGroups ?? []).isEmpty
        dupScanButton.isEnabled = result != nil && scanner == nil
        if dupFlag != nil { return }
        if result == nil {
            dupLabel.stringValue = scanner == nil ? "Önce bir tarama yapın." : "Tarama bitince kopyalar aranacak."
        } else if let groups = dupGroups {
            let wasted = groups.reduce(Int64(0)) { $0 + DuplicateFinder.wasted($1) }
            dupLabel.stringValue = groups.isEmpty
                ? "Kopya dosya bulunamadı (\(formatBytes(selectedMinSize)) ve üzeri)."
                : "\(formatCount(groups.count)) grup kopya  ·  \(formatBytes(wasted)) gereksiz yer kaplıyor"
        }
    }

    func updateSelectionInfo() {
        let selected = selectedEntries()
        let total = selected.reduce(Int64(0)) { $0 + $1.size }
        selectionLabel.stringValue = selected.isEmpty ? "\(formatCount(rows.count)) öğe"
            : "\(formatCount(selected.count)) seçili  ·  \(formatBytes(total))"
        revealButton.isEnabled = !selected.isEmpty
        quickLookButton.isEnabled = !selected.isEmpty
        trashButton.isEnabled = !selected.isEmpty && scanner == nil
    }

    func updateCategoryTitles() {
        let files = result?.files ?? liveFiles
        let min = selectedMinSize
        var totals: [Category: Int64] = [:]
        for e in files where e.size >= min { totals[e.category, default: 0] += e.size }
        for item in categoryPopup.itemArray {
            guard let c = Category(rawValue: item.tag) else { continue }
            let t = totals[c] ?? 0
            item.title = t > 0 ? "\(c.title)  —  \(formatBytes(t))" : c.title
        }
    }

    func reloadRows() {
        let selected = Set(selectedEntries().map(\.path))
        rows = computeRows()
        barBase = mode == 1 ? (result?.dirSizes[currentFolder] ?? 0) : (rows.map(\.size).max() ?? 0)
        table.reloadData()
        let indexes = IndexSet(rows.indices.filter { selected.contains(rows[$0].path) })
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        updateSelectionInfo()
        updateBars()
    }

    private func computeRows() -> [Entry] {
        var list: [Entry]
        switch mode {
        case 1:
            guard let r = result else { return [] }
            let dirs = (r.children[currentFolder] ?? []).map {
                Entry(url: URL(fileURLWithPath: $0, isDirectory: true), size: r.dirSizes[$0] ?? 0, byteCount: 0,
                      modified: nil, isFolder: true, isPackage: false)
            }
            list = dirs + (filesByParent[currentFolder] ?? [])
        case 2:
            list = (dupGroups ?? []).flatMap { $0 }
        default:
            list = result?.files ?? liveFiles
        }
        let min = selectedMinSize, category = selectedCategory, cutoff = ageCutoff
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        func matches(_ e: Entry) -> Bool {
            query.isEmpty || e.path.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        list = list.filter { e in
            if e.isFolder { return matches(e) }
            if e.size < min { return false }
            if let category, e.category != category { return false }
            if let cutoff, (e.modified ?? .distantFuture) > cutoff { return false }
            return matches(e)
        }
        if mode == 2 {
            return list.sorted { $0.group != $1.group ? $0.group < $1.group : $0.path < $1.path }
        }
        let asc = sortAscending
        func order(_ r: ComparisonResult) -> Bool { asc ? r == .orderedAscending : r == .orderedDescending }
        switch sortKey {
        case "name": list.sort { order($0.name.localizedStandardCompare($1.name)) }
        case "kind": list.sort { order(($0.isFolder ? "" : $0.category.title).compare($1.isFolder ? "" : $1.category.title)) }
        case "date": list.sort { asc ? ($0.modified ?? .distantPast) < ($1.modified ?? .distantPast)
                                     : ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        case "path": list.sort { order($0.path.localizedStandardCompare($1.path)) }
        default: list.sort { asc ? $0.size < $1.size : $0.size > $1.size }
        }
        return list
    }

    // MARK: Tarama

    @objc func scanOrStop(_ sender: Any?) {
        if let scanner {
            scanner.flag.cancel()
        } else {
            startScan()
        }
    }

    func startScan() {
        scanner?.flag.cancel()
        dupFlag?.cancel()
        dupFlag = nil
        rootURL = rootURL.resolvingSymlinksInPath()
        let s = Scanner(root: rootURL, minSize: selectedMinSize, includeHidden: hiddenCheck.state == .on)
        scanner = s
        result = nil
        liveFiles = []
        filesByParent = [:]
        dupGroups = nil
        currentFolder = rootURL.path
        accessButton.isHidden = true
        s.onProgress = { [weak self] count, bytes, dir, files in
            guard let self, self.scanner === s else { return }
            self.liveFiles = files
            self.statusLabel.stringValue = "Taranıyor… \(formatCount(count)) dosya · \(formatBytes(bytes))  —  \(abbreviate(dir))"
            if self.mode == 0 { self.reloadRows() }
        }
        spinner.startAnimation(nil)
        scanButton.title = "Durdur"
        statusLabel.stringValue = "Taranıyor… \(abbreviate(rootURL.path))"
        updateDisk()
        reloadRows()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = s.run()
            DispatchQueue.main.async { [weak self] in self?.scanFinished(s, r) }
        }
    }

    private func scanFinished(_ s: Scanner, _ r: ScanResult) {
        guard scanner === s else { return }
        scanner = nil
        result = r
        liveFiles = []
        rebuildIndex()
        spinner.stopAnimation(nil)
        scanButton.title = "Tara"
        let big = r.files.count
        statusLabel.stringValue = (r.cancelled ? "Durduruldu: " : "Bitti: ")
            + "\(formatCount(r.fileCount)) dosya · toplam \(formatBytes(r.total)) · "
            + "\(formatCount(big)) öğe ≥ \(formatBytes(r.minSize)) · \(String(format: "%.1f", r.duration)) sn"
        if r.unreadable > 0 {
            accessButton.title = "\(formatCount(r.unreadable)) klasöre erişilemedi — izin ver…"
            accessButton.isHidden = false
        }
        updateCategoryTitles()
        updateDisk()
        reloadRows()
        if mode == 2 { findDuplicates(nil) }
    }

    private func rebuildIndex() {
        filesByParent = Dictionary(grouping: result?.files ?? [], by: \.parentPath)
    }

    @objc func locationChanged(_ sender: Any?) {
        guard let path = locationPopup.selectedItem?.representedObject as? String else {
            chooseFolder(nil)
            return
        }
        setRoot(URL(fileURLWithPath: path, isDirectory: true))
    }

    func setRoot(_ url: URL) {
        rootURL = url
        defaults.set(url.path, forKey: "root")
        rebuildLocations()
        startScan()
    }

    @objc func chooseFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = rootURL
        panel.prompt = "Tara"
        panel.message = "Taranacak klasörü veya diski seçin"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .OK, let url = panel.url {
                self.setRoot(url)
            } else {
                self.rebuildLocations()
            }
        }
    }

    @objc func minChanged(_ sender: Any?) {
        defaults.set(minPopup.selectedTag(), forKey: "minMB")
        if let r = result, selectedMinSize < r.minSize {
            startScan()
            return
        }
        updateCategoryTitles()
        reloadRows()
    }

    @objc func hiddenChanged(_ sender: Any?) {
        defaults.set(hiddenCheck.state == .on, forKey: "hidden")
        startScan()
    }

    @objc func filterChanged(_ sender: Any?) { reloadRows() }

    @objc func modeChanged(_ sender: Any?) {
        mode = modeControl.selectedSegment
        if mode == 2 && dupGroups == nil && dupFlag == nil && result != nil { findDuplicates(nil) }
        reloadRows()
    }

    @objc func selectMode(_ sender: NSMenuItem) {
        modeControl.selectedSegment = sender.tag
        modeChanged(nil)
    }

    @objc func focusSearch(_ sender: Any?) { window.makeFirstResponder(searchField) }

    // MARK: Klasör gezintisi

    @objc func goUp(_ sender: Any?) {
        guard result != nil, currentFolder != rootURL.path else { return }
        let old = currentFolder
        currentFolder = (currentFolder as NSString).deletingLastPathComponent
        reloadRows()
        select(paths: [old])
    }

    func enter(folder path: String) {
        guard result?.dirSizes[path] != nil else { return }
        currentFolder = path
        if mode != 1 {
            mode = 1
            modeControl.selectedSegment = 1
        }
        reloadRows()
        table.scrollRowToVisible(0)
    }

    func select(paths: Set<String>) {
        let indexes = IndexSet(rows.indices.filter { paths.contains(rows[$0].path) })
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        if let first = indexes.first { table.scrollRowToVisible(first) }
    }

    @objc func doubleClicked(_ sender: Any?) {
        guard table.clickedRow >= 0 else { return }
        activateSelection()
    }

    func activateSelection() {
        let selected = selectedEntries()
        if selected.count == 1, selected[0].isFolder {
            enter(folder: selected[0].path)
        } else {
            revealInFinder(nil)
        }
    }

    @objc func goToContainingFolder(_ sender: Any?) {
        guard let e = selectedEntries().first else { return }
        enter(folder: e.parentPath)
        select(paths: [e.path])
    }

    @objc func scanSelectedFolder(_ sender: Any?) {
        guard let e = selectedEntries().first else { return }
        setRoot(e.isFolder ? e.url : URL(fileURLWithPath: e.parentPath, isDirectory: true))
    }

    // MARK: Kopyalar

    @objc func findDuplicates(_ sender: Any?) {
        guard let r = result else { return }
        dupFlag?.cancel()
        let flag = CancelFlag()
        dupFlag = flag
        dupGroups = nil
        let files = r.files.filter { !$0.isPackage && $0.size >= selectedMinSize }
        dupLabel.stringValue = "Kopyalar aranıyor…"
        spinner.startAnimation(nil)
        updateBars()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let groups = DuplicateFinder.find(files, flag: flag) { [weak self] done, total in
                guard let self, self.dupFlag === flag else { return }
                self.dupLabel.stringValue = "Kopyalar aranıyor… \(formatCount(done)) / \(formatCount(total)) aday dosya"
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.dupFlag === flag else { return }
                self.dupFlag = nil
                self.spinner.stopAnimation(nil)
                self.setDupGroups(groups)
            }
        }
    }

    private func setDupGroups(_ groups: [[Entry]]) {
        for e in result?.files ?? [] { e.group = 0 }
        for (i, g) in groups.enumerated() { for e in g { e.group = i + 1 } }
        dupGroups = groups
        reloadRows()
    }

    @objc func selectExtras(_ sender: Any?) {
        var extras = Set<String>()
        for g in dupGroups ?? [] {
            let keep = g.min { ($0.modified ?? .distantFuture) < ($1.modified ?? .distantFuture) }
            for e in g where e !== keep { extras.insert(e.path) }
        }
        select(paths: extras)
        window.makeFirstResponder(table)
    }

    // MARK: Öğe işlemleri

    @objc func openItems(_ sender: Any?) {
        for e in selectedEntries() { NSWorkspace.shared.open(e.url) }
    }

    @objc func revealInFinder(_ sender: Any?) {
        let urls = selectedEntries().map(\.url)
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    @objc func copyPaths(_ sender: Any?) {
        let paths = selectedEntries().map(\.path)
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func moveToTrash(_ sender: Any?) { remove(permanently: false) }

    @objc func deletePermanently(_ sender: Any?) { remove(permanently: true) }

    private func isProtected(_ path: String) -> Bool {
        let exact: Set<String> = ["/", home, rootURL.path, "/Applications", "/Users", "/Library", "/System", "/private",
                                  home + "/Library", home + "/Desktop", home + "/Documents", home + "/Downloads"]
        if exact.contains(path) { return true }
        let prefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/private/var/db/", "/Library/Apple/"]
        return prefixes.contains { path.hasPrefix($0) }
    }

    private func remove(permanently: Bool) {
        guard scanner == nil else { return }
        var items = selectedEntries()
        let folders = items.filter(\.isFolder).map { $0.path + "/" }
        items = items.filter { e in !folders.contains { e.path.hasPrefix($0) } }
        guard !items.isEmpty else { return }

        let blocked = items.filter { isProtected($0.path) }
        if !blocked.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Bu öğeler korunuyor ve silinemez"
            alert.informativeText = blocked.prefix(8).map { abbreviate($0.path) }.joined(separator: "\n")
            alert.runModal()
            return
        }

        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let alert = NSAlert()
        alert.alertStyle = permanently ? .critical : .warning
        let what = items.count == 1 ? "“\(items[0].name)”" : "\(formatCount(items.count)) öğe"
        alert.messageText = permanently
            ? "\(what) (\(formatBytes(total))) kalıcı olarak silinsin mi?"
            : "\(what) (\(formatBytes(total))) Çöp Sepetine taşınsın mı?"
        var info = items.prefix(8).map { "• " + abbreviate($0.path) }.joined(separator: "\n")
        if items.count > 8 { info += "\n… ve \(formatCount(items.count - 8)) öğe daha" }
        info += permanently ? "\n\nBu işlem GERİ ALINAMAZ." : "\n\nYer açmak için sonra Çöp Sepetini boşaltın (⇧⌘⌫)."
        alert.informativeText = info
        alert.addButton(withTitle: permanently ? "Kalıcı Olarak Sil" : "Çöp Sepetine Taşı")
        alert.addButton(withTitle: "Vazgeç")
        alert.buttons[0].hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var removed: [Entry] = []
        var failures: [String] = []
        for e in items {
            do {
                if permanently {
                    try FileManager.default.removeItem(at: e.url)
                } else {
                    try FileManager.default.trashItem(at: e.url, resultingItemURL: nil)
                }
                removed.append(e)
            } catch {
                failures.append("\(e.name): \(error.localizedDescription)")
            }
        }
        applyRemoval(removed)
        let freed = removed.reduce(Int64(0)) { $0 + $1.size }
        if !removed.isEmpty {
            statusLabel.stringValue = permanently
                ? "\(formatCount(removed.count)) öğe silindi, \(formatBytes(freed)) yer açıldı."
                : "\(formatCount(removed.count)) öğe (\(formatBytes(freed))) Çöp Sepetine taşındı. Yer açmak için Dosya > Çöp Sepetini Boşalt."
        }
        updateDisk()
        if !failures.isEmpty {
            let a = NSAlert()
            a.messageText = "\(failures.count) öğe silinemedi"
            a.informativeText = failures.prefix(8).joined(separator: "\n")
            a.runModal()
        }
    }

    private func applyRemoval(_ removed: [Entry]) {
        guard let r = result, !removed.isEmpty else { return }
        let rootPath = r.root.path
        var removedPaths = Set<String>()
        var removedPrefixes: [String] = []
        for e in removed {
            removedPaths.insert(e.path)
            if e.isFolder { removedPrefixes.append(e.path + "/") }
            var parent = e.parentPath
            while true {
                if let s = r.dirSizes[parent] { r.dirSizes[parent] = max(0, s - e.size) }
                if parent == rootPath || parent == "/" || !parent.hasPrefix(rootPath) { break }
                parent = (parent as NSString).deletingLastPathComponent
            }
            r.total -= e.size
            if e.isFolder { r.children[e.parentPath]?.removeAll { $0 == e.path } }
        }
        func gone(_ path: String) -> Bool {
            removedPaths.contains(path) || removedPrefixes.contains { path.hasPrefix($0) }
        }
        r.files.removeAll { gone($0.path) }
        if !removedPrefixes.isEmpty {
            r.dirSizes = r.dirSizes.filter { !gone($0.key) }
            r.children = r.children.filter { !gone($0.key) }
        }
        rebuildIndex()
        if let groups = dupGroups {
            setDupGroups(groups.map { $0.filter { !gone($0.path) } }.filter { $0.count > 1 })
        }
        updateCategoryTitles()
        reloadRows()
    }

    @objc func emptyTrash(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Çöp Sepeti boşaltılsın mı?"
        alert.informativeText = "Çöp Sepetindeki tüm öğeler kalıcı olarak silinir. Bu işlem geri alınamaz."
        alert.addButton(withTitle: "Boşalt")
        alert.addButton(withTitle: "Vazgeç")
        alert.buttons[0].hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var error: NSDictionary?
        NSAppleScript(source: "tell application \"Finder\" to empty trash")?.executeAndReturnError(&error)
        if let error {
            let a = NSAlert()
            a.messageText = "Çöp Sepeti boşaltılamadı"
            a.informativeText = (error[NSAppleScript.errorMessage] as? String) ?? "\(error)"
                + "\n\nSistem Ayarları > Gizlilik ve Güvenlik > Otomasyon bölümünden Finder iznini verin."
            a.runModal()
        } else {
            statusLabel.stringValue = "Çöp Sepeti boşaltıldı."
        }
        updateDisk()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.updateDisk() }
    }

    @objc func openFullDiskAccess(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Tam Disk Erişimi"
        alert.informativeText = "Bazı klasörler (Mail, Mesajlar, diğer uygulamaların verileri vb.) izin olmadan okunamaz. "
            + "Açılan pencerede listeye Disk Avcısı'nı ekleyip açın, sonra uygulamayı yeniden başlatıp tekrar tarayın."
        alert.addButton(withTitle: "Ayarları Aç")
        alert.addButton(withTitle: "Vazgeç")
        guard alert.runModal() == .alertFirstButtonReturn,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Hızlı Bakış

    @objc func toggleQuickLook(_ sender: Any?) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else if !selectedEntries().isEmpty {
            window.makeFirstResponder(table)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selectedEntries().count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let items = selectedEntries()
        return index < items.count ? items[index].url as NSURL : nil
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        if event.type == .keyDown {
            table.keyDown(with: event)
            return true
        }
        return false
    }

    // MARK: Menü doğrulama ve bağlam menüsü

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let selected = selectedEntries()
        switch item.action {
        case #selector(goUp(_:)): return mode == 1 && result != nil && currentFolder != rootURL.path
        case #selector(moveToTrash(_:)), #selector(deletePermanently(_:)): return !selected.isEmpty && scanner == nil
        case #selector(goToContainingFolder(_:)): return selected.count == 1 && result?.dirSizes[selected[0].parentPath] != nil
        case #selector(scanSelectedFolder(_:)): return selected.count == 1
        case #selector(openItems(_:)), #selector(revealInFinder(_:)), #selector(toggleQuickLook(_:)), #selector(copyPaths(_:)):
            return !selected.isEmpty
        case #selector(selectMode(_:)):
            item.state = item.tag == mode ? .on : .off
            return true
        default: return true
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let clicked = table.clickedRow
        guard clicked >= 0 else { return }
        if !table.selectedRowIndexes.contains(clicked) {
            table.selectRowIndexes([clicked], byExtendingSelection: false)
        }
        if selectedEntries().count == 1, selectedEntries()[0].isFolder {
            let i = NSMenuItem(title: "Klasöre Gir", action: #selector(enterSelected(_:)), keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        addItemActions(to: menu, withShortcuts: false)
    }

    @objc func enterSelected(_ sender: Any?) {
        if let e = selectedEntries().first, e.isFolder { enter(folder: e.path) }
    }

    // MARK: Tablo

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateSelectionInfo()
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.reloadData()
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let key = d.key else { return }
        sortKey = key
        sortAscending = d.ascending
        reloadRows()
    }

    private func textCell(_ tableView: NSTableView, _ id: String, image: Bool = false, right: Bool = false) -> NSTableCellView {
        let ident = NSUserInterfaceItemIdentifier(id)
        if let cell = tableView.makeView(withIdentifier: ident, owner: nil) as? NSTableCellView { return cell }
        let cell = NSTableCellView()
        cell.identifier = ident
        let tf = NSTextField(labelWithString: "")
        tf.lineBreakMode = .byTruncatingMiddle
        tf.alignment = right ? .right : .left
        tf.font = right ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 12)
        if id == "path" || id == "date" || id == "kind" || id == "group" { tf.textColor = .secondaryLabelColor }
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.setContentCompressionResistancePriority(.init(10), for: .horizontal)
        cell.addSubview(tf)
        cell.textField = tf
        var constraints = [
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ]
        if image {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv)
            cell.imageView = iv
            constraints += [
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            ]
        } else {
            constraints.append(tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    private func icon(for e: Entry) -> NSImage {
        let key = e.isFolder ? "/folder" : e.isPackage ? e.path : "." + e.url.pathExtension.lowercased()
        if let cached = iconCache[key] { return cached }
        let image: NSImage
        if e.isFolder {
            image = NSWorkspace.shared.icon(for: .folder)
        } else if e.isPackage {
            image = NSWorkspace.shared.icon(forFile: e.path)
        } else {
            image = NSWorkspace.shared.icon(for: UTType(filenameExtension: e.url.pathExtension) ?? .data)
        }
        image.size = NSSize(width: 16, height: 16)
        iconCache[key] = image
        return image
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, row < rows.count else { return nil }
        let e = rows[row]
        switch id {
        case "name":
            let cell = textCell(tableView, id, image: true)
            cell.textField?.stringValue = e.name
            cell.imageView?.image = icon(for: e)
            cell.toolTip = e.path
            return cell
        case "size":
            let cell = textCell(tableView, id, right: true)
            cell.textField?.stringValue = formatBytes(e.size)
            return cell
        case "bar":
            let bar = tableView.makeView(withIdentifier: .init(id), owner: nil) as? BarView ?? {
                let b = BarView()
                b.identifier = .init(id)
                return b
            }()
            bar.fraction = barBase > 0 ? Double(e.size) / Double(barBase) : 0
            bar.color = e.isFolder ? .controlAccentColor : e.category.color
            bar.toolTip = mode == 1 && barBase > 0 ? String(format: "%%%.1f", bar.fraction * 100) : nil
            bar.needsDisplay = true
            return bar
        case "group":
            let cell = textCell(tableView, id)
            cell.textField?.stringValue = e.group > 0 ? "#\(e.group)" : ""
            return cell
        case "kind":
            let cell = textCell(tableView, id)
            cell.textField?.stringValue = e.isFolder ? "Klasör" : e.category.title
            return cell
        case "date":
            let cell = textCell(tableView, id)
            cell.textField?.stringValue = e.modified.map { dateFormatter.string(from: $0) } ?? "—"
            return cell
        default:
            let cell = textCell(tableView, id)
            cell.textField?.stringValue = abbreviate(e.parentPath)
            cell.toolTip = e.parentPath
            return cell
        }
    }
}

// MARK: - Uygulama

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: MainController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = MainController()
        controller.buildMenu()
        controller.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
