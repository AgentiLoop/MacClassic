import AppKit
import MacClassicCore

/// The machine window's menus and what they do: which Macintosh it is and its ROM, the two
/// floppy drives, CD-ROM images and discs, the two hard disks, restart. Floppy menu items
/// carry their drive (0 or 1) in `tag`, model items their place in `MachineModel.allCases`.
/// Host shortcuts use Control-Command, because a plain Command key belongs to Mac OS in
/// the window.
extension MachineDisplay: NSMenuDelegate, NSMenuItemValidation {
    func buildMenu() {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(), menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.control, .command]
            item.target = self
            return item
        }
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add("Classic", [quit])

        let discs = item("Insert CD-ROM Disc", nil)
        discMenu.delegate = self
        discs.submenu = discMenu
        func recent(_ key: String, drive: Int = 0) -> NSMenuItem {
            let menu = recentMenus.first { $0.key == key && $0.drive == drive }!.menu
            menu.delegate = self
            let item = item(menu.title, nil)
            item.submenu = menu
            return item
        }
        /// Drive 1 inserts with Control-Command-F, drive 2 with Shift as well.
        func floppyDrive(_ drive: Int) -> NSMenuItem {
            let menu = NSMenu(title: "Floppy Drive \(drive + 1)")
            for entry in [item("New Disk…", #selector(newFloppy(_:))), item("Insert Disk…", #selector(chooseFloppy(_:)), drive == 0 ? "f" : "F"),
                          recent("RecentFloppyDisks", drive: drive), item("Eject", #selector(ejectFloppy(_:)))] {
                entry.tag = drive
                menu.addItem(entry)
            }
            let parent = item(menu.title, nil)
            parent.submenu = menu
            return parent
        }
        turboItem.keyEquivalentModifierMask = [.control, .command]
        turboItem.target = self
        turboItem.state = engine.isTurbo ? .on : .off
        upgradeItem.target = self
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let parent = item(title, nil)
            parent.submenu = menu
            return parent
        }
        let models = MachineModel.allCases.enumerated().map { index, model -> NSMenuItem in
            let entry = item(model.name, #selector(chooseModel(_:)))
            entry.tag = index
            return entry
        }
        add("Machine", [
            submenu("Model", models),
            submenu("ROM", [romItem, .separator(), item("Choose ROM…", #selector(chooseROM)), recent("RecentROMs")]),
            .separator(),
            floppyDrive(0),
            floppyDrive(1),
            .separator(),
            item("Insert CD-ROM Image…", #selector(chooseCDImage), "d"),
            recent("RecentCDImages"),
            discs,
            item("Eject CD-ROM", #selector(ejectCD)),
            .separator(),
            item("New Hard Disk…", #selector(newHardDisk)),
            item("Startup Hard Disk…", #selector(chooseStartupDisk)),
            item("Second Hard Disk…", #selector(chooseSecondDisk)),
            recent("RecentHardDisks"),
            item("Remove Second Hard Disk", #selector(removeSecondDisk)),
            .separator(),
            item("Restart Macintosh", #selector(restartMachine), "r"),
            turboItem,
            upgradeItem,
        ])
        speedItem.target = self
        speedItem.state = UserDefaults.standard.bool(forKey: "ShowSpeed") ? .on : .off
        let sizes = ["512x342", "640x480", "800x600", "1024x768"].map { size -> NSMenuItem in
            let entry = item(size, #selector(chooseResolution(_:)))
            entry.representedObject = size
            return entry
        }
        add("View", [submenu("Screen Size", sizes), speedItem, item("Show Log in Finder", #selector(showLog))])
        NSApplication.shared.mainMenu = main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(chooseFloppy(_:)), #selector(newFloppy(_:)), #selector(insertRecentFloppy(_:)): return drives.hasFloppyDrive
        case #selector(ejectFloppy(_:)): return media.floppies[menuItem.tag] != nil
        case #selector(ejectCD): return media.cd != nil
        case #selector(removeSecondDisk): return media.second != nil
        case #selector(chooseResolution(_:)):
            guard let size = menuItem.representedObject as? String else { return false }
            menuItem.state = size == (setup.resolution ?? setup.model.resolutions[0]) ? .on : .off
            return setup.model.resolutions.contains(size)
        case #selector(chooseModel(_:)):
            menuItem.state = MachineModel.allCases[menuItem.tag] == setup.model ? .on : .off
            return true
        case #selector(toggleCPUUpgrade):
            menuItem.title = setup.model.cpuUpgrade?.name ?? "CPU Upgrade"
            menuItem.state = setup.cpuUpgrade ? .on : .off
            return setup.model.cpuUpgrade != nil
        default: return true
        }
    }

    /// Remembers an image at the head of its list of eight.
    func remember(_ url: URL, in key: String) {
        var paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        paths.removeAll { $0 == url.path }
        paths.insert(url.path, at: 0)
        UserDefaults.standard.set(Array(paths.prefix(8)), forKey: key)
    }

    @objc func insertRecentFloppy(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { insertFloppy(url, drive: sender.tag) }
    }
    @objc func insertRecentCD(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { insertCD(url, name: url.lastPathComponent) } }
    @objc func startUpFromRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { changeDisk(id: 0, to: url, what: "Start up from \(url.lastPathComponent)") }
    }
    @objc func attachRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { changeDisk(id: 1, to: url, what: "Attach \(url.lastPathComponent)") }
    }

    /// Insert CD-ROM Disc lists the discs in this Mac's optical drives when it opens; the
    /// Recent menus list the images used before that still exist.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let (key, drive, _) = recentMenus.first(where: { $0.menu === menu }) {
            menu.removeAllItems()
            var urls = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { FileManager.default.fileExists(atPath: $0) }
                .map { URL(fileURLWithPath: $0) }
            if key == "RecentROMs" {
                // Only the ROMs of the machine in the window; the other model has its own.
                urls = urls.filter { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) == setup.model.romSize }
            }
            for url in urls {
                let entry = menu.addItem(withTitle: url.lastPathComponent, action: nil, keyEquivalent: "")
                entry.toolTip = url.path
                if key == "RecentROMs" {
                    entry.action = #selector(useRecentROM(_:))
                    entry.target = self
                    entry.representedObject = url
                    entry.state = url.path == setup.rom.path ? .on : .off
                } else if key == "RecentHardDisks" {
                    // A hard disk can go in either place.
                    let places = NSMenu()
                    for (title, action) in [("Start Up from This Disk", #selector(startUpFromRecent(_:))), ("Attach as Second Hard Disk", #selector(attachRecent(_:)))] {
                        let place = places.addItem(withTitle: title, action: action, keyEquivalent: "")
                        place.target = self
                        place.representedObject = url
                    }
                    entry.submenu = places
                } else {
                    entry.action = key == "RecentFloppyDisks" ? #selector(insertRecentFloppy(_:)) : #selector(insertRecentCD(_:))
                    entry.tag = drive
                    entry.target = self
                    entry.representedObject = url
                }
            }
            if urls.isEmpty { menu.addItem(withTitle: "None", action: nil, keyEquivalent: "") }
            return
        }
        guard menu === discMenu else { return }
        menu.removeAllItems()
        let discs = OpticalDiscs.list()
        for disc in discs {
            let item = menu.addItem(withTitle: "\(disc.name) (\(disc.device.lastPathComponent.dropFirst()))",
                                    action: #selector(insertDisc(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = disc
        }
        if discs.isEmpty { menu.addItem(withTitle: "No Disc in a Drive", action: nil, keyEquivalent: "") }
    }

    // MARK: Helpers

    func alert(_ message: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }

    /// True when the user chose `button` rather than Cancel.
    private func confirm(_ message: String, _ text: String, button: String) -> Bool {
        imageView.releaseInput()
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return runAlert(alert) == .alertFirstButtonReturn
    }

    private func choose(_ title: String, _ message: String) -> URL? {
        imageView.releaseInput()
        return chooseFile(title, message)
    }

    // MARK: ROM and model

    @objc func chooseROM() {
        if let url = choose("Choose a \(setup.model.name) ROM", "A \(setup.model.name) ROM image, \(setup.model.romSize / 1024) KiB. The ROM is read when the Macintosh is switched on, so changing it restarts the Macintosh.") {
            changeROM(to: url)
        }
    }

    @objc func useRecentROM(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL, url.path != setup.rom.path { changeROM(to: url) }
    }

    /// The ROM is a chip on the logic board, read at power-on: the machine is built again
    /// around the new ROM and the disks are moved over to it.
    @objc func chooseResolution(_ sender: NSMenuItem) {
        guard let size = sender.representedObject as? String,
              setup.model.resolutions.contains(size), size != (setup.resolution ?? setup.model.resolutions[0]) else { return }
        changeROM(to: setup.rom, resolution: size)
    }

    /// A processor is changed with the Macintosh switched off, like its ROM.
    @objc func toggleCPUUpgrade() {
        if setup.model.cpuUpgrade != nil { changeROM(to: setup.rom, cpuUpgrade: !setup.cpuUpgrade) }
    }

    func changeROM(to url: URL, resolution: String? = nil, cpuUpgrade: Bool? = nil) {
        var new = setup
        new.rom = url
        if let resolution { new.resolution = resolution }
        if let cpuUpgrade { new.cpuUpgrade = cpuUpgrade }
        let machine: any MachineEngine
        // A file that is no ROM for this machine is refused before anything stops.
        do { machine = try new.engine(limit: limit, turbo: engine.isTurbo) } catch {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let other = MachineModel(romSize: size).flatMap { $0 == setup.model ? nil : " To use it, choose Machine > Model > \($0.name)." } ?? ""
            return alert("\(url.lastPathComponent) cannot be used", error.localizedDescription + other)
        }
        let unsaved = stopped == nil && !(drives.disksClean && !drives.floppyHeld.contains(true))
        let upgrade = new.model.cpuUpgrade?.short ?? ""
        let question = cpuUpgrade == nil ? "Use \(url.lastPathComponent) and restart the Macintosh?"
            : "\(new.cpuUpgrade ? "Fit" : "Take out") the \(upgrade) and restart the Macintosh?"
        let reason = cpuUpgrade == nil ? "The ROM is read when the Macintosh is switched on."
            : "The processor is changed with the Macintosh switched off."
        guard confirm(question,
                      "\(reason) The disks stay in their drives.\(unsaved ? " Mac OS has not shut down: changes it has not written to its disks will be lost." : "")",
                      button: "Restart") else { return }
        guard reopenClosedDisks() else { return }
        guard engine.stopAndWait() else {
            return alert("The Macintosh has not stopped yet", "It is waiting for disk I/O to finish. Try again in a moment.")
        }
        machine.takeMedia(from: engine.media)
        install(machine, setup: new)
        new.model.remember(rom: url)
        if let cpuUpgrade {
            log.write("\(upgrade) \(cpuUpgrade ? "fitted" : "taken out"). Macintosh restarted.")
        } else {
            log.write("ROM changed: \(setup.romDescription), \(url.path). Macintosh restarted.")
        }
    }

    /// Switches the window to the other Macintosh, with the ROM and the startup disk it
    /// last used. The disks in the drives now are this machine's and are taken out.
    @objc func chooseModel(_ sender: NSMenuItem) {
        let model = MachineModel.allCases[sender.tag]
        guard model != setup.model else { return }
        guard let rom = model.rememberedROM ?? choose("Choose a \(model.name) ROM", "A \(model.name) ROM image, \(model.romSize / 1024) KiB. It is remembered for the next time.") else { return }
        let savedSize = UserDefaults.standard.string(forKey: "Resolution.\(model.rawValue)")
        let new = MachineSetup(model: model, rom: rom, resolution: savedSize.flatMap { model.resolutions.contains($0) ? $0 : nil },
                               maximumColors: setup.maximumColors,
                               cpuUpgrade: model.cpuUpgrade != nil && UserDefaults.standard.bool(forKey: "CPUUpgrade.\(model.rawValue)"))
        let machine: any MachineEngine
        do { machine = try new.engine(limit: limit, turbo: UserDefaults.standard.bool(forKey: "Turbo.\(model.rawValue)")) } catch {
            return alert("The \(model.name) cannot start from \(rom.lastPathComponent)", error.localizedDescription)
        }
        // With disks mounted, closeMachine asks, and more sternly.
        let mounted = !drives.disksClean || drives.floppyHeld.contains(true)
        let last = model.rememberedStartupDisk
        let start = last.map { "starts up from \($0.url.lastPathComponent), its last startup disk" } ?? "starts with empty drives"
        guard stopped != nil || mounted || confirm("Switch to the \(model.name)?",
                                                    "The \(setup.model.name) is switched off and its disks are taken out of the drives. The \(model.name) \(start).",
                                                    button: "Switch") else { return }
        guard let forced = closeMachine(verb: "Switch") else { return }
        let old = setup.model.name
        log.write("Switched to the \(model.name)\(forced ? " without a guest shutdown" : "").")
        media = Media()
        floppySeen = floppySeen.map { _ in true }
        cdSeen = true
        var failures = [String]()
        if let last {
            do {
                // The new machine is not running yet, so the disk is attached at once.
                machine.apply(.attachHardDisk(try last.open(), id: 0))
                media.boot = last.url
            } catch {
                let failure = last.failure(error)
                failures.append("\(failure.0). \(failure.1)")
            }
        }
        failures += Self.restoreAuxiliaryMedia(for: model, on: machine, media: &media)
        install(machine, setup: new)
        model.remember(rom: rom)
        log.write("Switched from the \(old). ROM: \(rom.path). Startup disk: \(media.boot?.path ?? "none").")
        if !failures.isEmpty { alert("Some remembered media could not be opened", failures.joined(separator: "\n\n")) }
    }

    /// Restores each drive independently before the new machine starts running.
    static func restoreAuxiliaryMedia(for model: MachineModel, on machine: any MachineEngine,
                                      media: inout Media, defaults: UserDefaults = .standard) -> [String] {
        var failures = [String]()
        func restore(_ key: String, _ attach: (URL) throws -> Void) {
            guard let path = defaults.string(forKey: "\(key).\(model.rawValue)"),
                  FileManager.default.fileExists(atPath: path) else { return }
            let url = URL(fileURLWithPath: path)
            do { try attach(url) } catch {
                failures.append("\(key): \(url.lastPathComponent) could not be opened. \(error.localizedDescription)")
            }
        }
        restore("SecondDisk") { url in
            let disk = try StartupDisk(url: url, writable: FileManager.default.isWritableFile(atPath: url.path)).open()
            machine.apply(.attachHardDisk(disk, id: 1))
            media.second = url
        }
        restore("CDImage") { url in
            machine.apply(.insertCD(try MediaFile(url: url)))
            media.cd = url.lastPathComponent
        }
        if machine.media.hasFloppyDrive {
            for drive in media.floppies.indices {
                restore("Floppy\(drive)") { url in
                    machine.apply(.insertFloppy(try FloppyDisk(url: url), drive: drive))
                    media.floppies[drive] = url
                }
            }
        }
        return failures
    }

    // MARK: New disks

    /// Include read-only CD images: creating a new image replaces their host file too.
    func newDiskWouldReplaceMountedImage(at url: URL) -> Bool {
        let cd = drives.cdImagePath.map { URL(fileURLWithPath: $0) }
        let inUse = ([media.boot, media.second, cd] + media.floppies).compactMap { $0 }
        let destination = url.resolvingSymlinksInPath().standardizedFileURL
        let identity = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        return inUse.contains { mounted in
            let resolved = mounted.resolvingSymlinksInPath().standardizedFileURL
            if resolved == destination { return true }
            guard let identity = identity as? NSObject,
                  let other = try? resolved.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else { return false }
            return identity.isEqual(other)
        }
    }

    /// Asks where to save a new image, what Mac OS should call the volume and how big it
    /// is. The panel starts beside the startup disk's image with a name that is free, so
    /// that Save alone gives a usable disk. Nil when cancelled or refused.
    func askForNewDisk(title: String, message: String, file: String, volume: String,
                       sizes: [(title: String, value: Int)], selected: Int,
                       runPanel: (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }) -> (url: URL, name: String, size: Int)? {
        imageView.releaseInput()
        let panel = NSSavePanel()
        panel.title = title
        panel.message = message
        panel.canCreateDirectories = true
        let directory = (media.boot ?? media.second)?.deletingLastPathComponent()
        panel.directoryURL = directory
        var fileName = "\(file).img", number = 2
        while let directory, FileManager.default.fileExists(atPath: directory.appendingPathComponent(fileName).path) {
            fileName = "\(file) \(number).img"
            number += 1
        }
        panel.nameFieldStringValue = fileName
        let name = NSTextField(string: volume)
        name.setAccessibilityLabel("Name in Mac OS")
        name.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let size = NSPopUpButton()
        size.setAccessibilityLabel("Size")
        sizes.forEach { size.addItem(withTitle: $0.title) }
        size.selectItem(at: selected)
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Name in Mac OS:"), name], [NSTextField(labelWithString: "Size:"), size]])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 76))
        box.addSubview(grid)
        NSLayoutConstraint.activate([grid.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                                     grid.centerYAnchor.constraint(equalTo: box.centerYAnchor)])
        panel.accessoryView = box
        guard var url = runPanel(panel) else { return nil }
        if url.pathExtension.isEmpty {
            url.appendPathExtension("img")
            // The panel only asked about replacing the name as typed.
            guard !FileManager.default.fileExists(atPath: url.path) else {
                alert("\(url.lastPathComponent) already exists", "Choose another name.")
                return nil
            }
        }
        guard !newDiskWouldReplaceMountedImage(at: url) else {
            alert("\(url.lastPathComponent) is in a drive", "A new disk cannot replace an image the Macintosh is using.")
            return nil
        }
        guard HFSFormat.nameBytes(name.stringValue) != nil else {
            alert("Mac OS cannot use the name “\(name.stringValue)”", HFSFormat.FormatError.invalidName.localizedDescription)
            return nil
        }
        return (url, name.stringValue, sizes[size.indexOfSelectedItem].value)
    }

    /// Creates a formatted floppy disk image and puts it in the sender's drive.
    @objc func newFloppy(_ sender: NSMenuItem) {
        let drive = sender.tag
        // Asked first, so that no image is left behind by a change of mind.
        guard mayReplaceFloppy(drive), let new = askForNewDisk(title: "New Floppy Disk",
                                      message: "Creates an empty floppy disk image, formatted for Mac OS, and inserts it in floppy drive \(drive + 1).",
                                      file: "New Floppy", volume: "New Floppy",
                                      sizes: [("1.4 MB (high density)", 2880), ("800K (double-sided)", 1600)], selected: 0) else { return }
        do {
            try Data(HFSFormat.emptyVolume(named: new.name, sectors: new.size)).write(to: new.url, options: .atomic)
            log.write("New floppy disk “\(new.name)”, \(new.size / 2) K: \(new.url.path)")
            insertFloppy(new.url, drive: drive, confirmed: true)
        } catch {
            alert("The floppy disk image could not be created", error.localizedDescription)
        }
    }

    /// Creates a formatted hard disk image and attaches it as the second hard disk. The
    /// disk driver every SCSI disk carries is copied from a disk that is attached now.
    @objc func newHardDisk() {
        guard let source = media.boot ?? media.second else {
            return alert("A new hard disk needs a hard disk to copy from",
                         "Every SCSI hard disk carries Apple's disk driver, which is copied from a disk that is attached. Choose Machine > Startup Hard Disk first.")
        }
        guard let new = askForNewDisk(title: "New Hard Disk",
                                      message: "Creates an empty hard disk image, formatted for Mac OS, and attaches it as the second hard disk. The Macintosh restarts to find it.",
                                      file: "New Hard Disk", volume: "New Disk",
                                      sizes: [20, 40, 80, 160, 320].map { ("\($0) MB", $0) }, selected: 1) else { return }
        do {
            let driver = try HardDiskImage.driver(from: MediaFile(url: source))
            try Data(HardDiskImage.make(volumeName: new.name, megabytes: new.size, driver: driver)).write(to: new.url, options: .atomic)
            log.write("New hard disk “\(new.name)”, \(new.size) MB, driver from \(source.lastPathComponent): \(new.url.path)")
            remember(new.url, in: "RecentHardDisks")
            changeDisk(id: 1, to: new.url, what: "Attach \(new.url.lastPathComponent)\(media.second == nil ? "" : " in place of \(media.second!.lastPathComponent)")")
        } catch HFSFormat.FormatError.noDriver {
            alert("\(source.lastPathComponent) has no disk driver to copy",
                  "A new hard disk needs the driver partition of a partitioned SCSI disk image. Attach one as the startup disk and try again.")
        } catch {
            alert("The hard disk image could not be created", error.localizedDescription)
        }
    }

    // MARK: Floppy

    @objc func chooseFloppy(_ sender: NSMenuItem) {
        if let url = choose("Insert Floppy Disk in Drive \(sender.tag + 1)",
                            "A floppy disk image: 400K, 800K, 720K or 1.4 MB of sectors (.img, .dsk, .image), or a Disk Copy 4.2 file.") {
            insertFloppy(url, drive: sender.tag)
        }
    }

    /// The user agrees to lose the floppy disk Mac OS has mounted in that drive, or there is none.
    private func mayReplaceFloppy(_ drive: Int) -> Bool {
        !drives.floppyHeld[drive] || confirm("Mac OS is using the floppy disk in drive \(drive + 1)",
                                            "Replacing it now is like pulling a disk out of the drive: Mac OS may ask for it back, and changes it has not written are lost. Drag the disk to the Trash in Mac OS first.",
                                            button: "Replace Anyway")
    }

    func insertFloppy(_ url: URL, drive: Int, confirmed: Bool = false) {
        // One image cannot be two disks.
        if let other = media.floppies.indices.first(where: {
            $0 != drive && media.floppies[$0]?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
        }) {
            return alert("\(url.lastPathComponent) is in floppy drive \(other + 1)", "Eject it there first.")
        }
        guard confirmed || mayReplaceFloppy(drive) else { return }
        do {
            let disk = try FloppyDisk(url: url)
            guard disk.blockCount <= 5760 else {
                disk.close()
                return alert("This image is too large for a floppy disk",
                             "\(url.lastPathComponent) holds \(disk.blockCount / 2) K. Attach a hard disk image with Machine > Second Hard Disk, or a CD-ROM image with Machine > Insert CD-ROM Image.")
            }
            engine.apply(.insertFloppy(disk, drive: drive))
            media.floppies[drive] = url
            floppySeen[drive] = false
            remember(url, in: "RecentFloppyDisks")
            log.write("Floppy disk inserted in drive \(drive + 1): \(url.path), \(disk.blockCount / 2) K\(disk.isDiskCopy ? ", Disk Copy 4.2" : "")\(disk.locked ? ", locked" : "")")
            updateTitle()
        } catch {
            alert("The floppy disk image could not be inserted", error.localizedDescription)
        }
    }

    @objc func ejectFloppy(_ sender: NSMenuItem) {
        let drive = sender.tag
        guard !drives.floppyHeld[drive] || confirm("Mac OS is using the floppy disk in drive \(drive + 1)",
                                            "Ejecting it here is like pulling the disk out of the drive: changes Mac OS has not written are lost. Drag the disk to the Trash in Mac OS instead.",
                                            button: "Eject Anyway") else { return }
        engine.apply(.ejectFloppy(drive: drive))
        if let floppy = media.floppies[drive] { log.write("Floppy disk ejected from drive \(drive + 1): \(floppy.path)") }
        media.floppies[drive] = nil
        updateTitle()
    }

    // MARK: CD-ROM

    @objc func chooseCDImage() {
        if let url = choose("Insert CD-ROM Image", "An image of a whole disc (.iso, .toast, .cdr, .img): HFS, HFS Plus or ISO 9660. Mac OS reads what its own extensions understand.") {
            insertCD(url, name: url.lastPathComponent)
        }
    }

    @objc func insertDisc(_ sender: NSMenuItem) {
        guard let disc = sender.representedObject as? OpticalDiscs.Disc else { return }
        insertCD(disc.device, name: disc.name)
    }

    func insertCD(_ url: URL, name: String) {
        guard !drives.cdHeld || confirm("Mac OS is using the disc in the CD-ROM drive",
                                        "Replacing it now is like forcing the tray open. Drag the disc to the Trash in Mac OS first.",
                                        button: "Replace Anyway") else { return }
        do {
            let disc = try MediaFile(url: url)
            if let block = disc.deviceBlockSize, SCSICDROM.sectorSize % block != 0 {
                disc.close()
                return alert("This disc cannot be used",
                             "It has \(block)-byte sectors, not the 2048 of a data disc. Audio CDs are not supported.")
            }
            engine.apply(.insertCD(disc))
            media.cd = name
            cdSeen = false
            if disc.deviceBlockSize == nil { remember(url, in: "RecentCDImages") }
            UserDefaults.standard.set(disc.deviceBlockSize == nil ? url.path : nil, forKey: "CDImage.\(setup.model.rawValue)")
            log.write("CD-ROM inserted: \(url.path), \(disc.size / 1_048_576) MB")
            updateTitle()
        } catch MediaFile.MediaError.cannotOpen(let path, let code) where path.hasPrefix("/dev/") {
            alert("The disc could not be opened",
                  "macOS refused access to \(path) (\(String(cString: strerror(code)))). Reading a disc directly may need permission for removable volumes; an image of the disc made with Disk Utility works the same way.")
        } catch {
            alert("The CD-ROM could not be inserted", error.localizedDescription)
        }
    }

    @objc func ejectCD() {
        guard !drives.cdHeld || confirm("Mac OS is using this disc",
                                        "Drag the disc to the Trash in Mac OS to eject it properly.", button: "Eject Anyway") else { return }
        engine.apply(.ejectCD)
        if let cd = media.cd { log.write("CD-ROM ejected: \(cd)") }
        media.cd = nil
        UserDefaults.standard.removeObject(forKey: "CDImage.\(setup.model.rawValue)")
        updateTitle()
    }

    // MARK: Hard disks

    /// Opens a hard disk image in place when the file can be written, else read-only from memory.
    private func openDisk(_ url: URL) throws -> SCSIDisk {
        if FileManager.default.isWritableFile(atPath: url.path) { return try SCSIDisk(writableImageAt: url) }
        return try SCSIDisk(image: Array(try Data(contentsOf: url)))
    }

    /// Hard disks are found when Mac OS starts, so changing one restarts the Macintosh.
    func changeDisk(id: Int, to url: URL?, what: String) {
        let warning = drives.disksClean ? "" : " Mac OS has not shut down: changes it has not written to the disks now attached will be lost."
        guard confirm("\(what) and restart the Macintosh?",
                      "Mac OS looks for hard disks when it starts up.\(url == nil ? "" : " Changes are written to the image file as Mac OS makes them.")\(warning)",
                      button: "Restart") else { return }
        do {
            let disk = try url.map(openDisk)
            if let disk, let url, let head = try? FileHandle(forReadingFrom: url).read(upToCount: 2), head != Data("ER".utf8) {
                guard confirm("\(url.lastPathComponent) has no partition map",
                              "A SCSI hard disk image starts with an Apple partition map and a driver; without them Mac OS will not mount it. Tools/prepare_scsi_disk.py wraps a bare volume.",
                              button: "Attach Anyway") else {
                    try? disk.eject(force: true)
                    return
                }
            }
            guard reopenClosedDisks(excluding: id) else { return }
            engine.apply(.changeHardDisk(disk, id: id))
            if id == 0 {
                media.boot = url
                imageView.desktopTransfer = disk?.desktopTransfer
            } else {
                media.second = url
            }
            if let url { remember(url, in: "RecentHardDisks") }
            if id == 0, let url, let disk { setup.model.remember(startupDisk: StartupDisk(url: url, writable: disk.writable)) }
            log.write("SCSI ID \(id): \(url?.path ?? "removed"). Macintosh restarted.")
            resumeIfStopped()
            updateTitle()
        } catch SCSIDisk.ImageError.imageInUse {
            alert("The image is in use", "\(url?.lastPathComponent ?? "It") is open in another emulator or tool.")
        } catch {
            alert("The hard disk image could not be attached", "\(error)")
        }
    }

    @objc func chooseStartupDisk() {
        if let url = choose("Startup Hard Disk", "A SCSI hard disk image with a System Folder. It becomes SCSI ID 0.") {
            changeDisk(id: 0, to: url, what: "Start up from \(url.lastPathComponent)")
        }
    }

    @objc func chooseSecondDisk() {
        if let url = choose("Second Hard Disk", "A SCSI hard disk image. It becomes SCSI ID 1.") {
            changeDisk(id: 1, to: url, what: "Attach \(url.lastPathComponent)")
        }
    }

    @objc func removeSecondDisk() { changeDisk(id: 1, to: nil, what: "Remove the second hard disk") }

    @objc func restartMachine() {
        guard drives.disksClean && !drives.floppyHeld.contains(true) || stopped != nil
                || confirm("Restart without shutting down?",
                           "Mac OS has disks mounted. Special > Restart inside Mac OS is the safe way; restarting here is like the reset switch.",
                           button: "Restart") else { return }
        guard reopenClosedDisks() else { return }
        engine.apply(.reset)
        log.write("Macintosh restarted from the Machine menu.")
        resumeIfStopped()
    }

    /// Shut Down closed the hard disk images; a restart opens them again. False, after an
    /// alert, when one cannot be opened.
    private func reopenClosedDisks(excluding excludedID: Int? = nil) -> Bool {
        guard !engine.isActive else { return true }
        do {
            try Self.reopenClosedDisks(on: engine, media: media, excluding: excludedID)
            imageView.desktopTransfer = engine.media.hardDisk(id: 0)?.desktopTransfer
            return true
        } catch {
            alert("A disk image could not be opened again", "\(error)")
            return false
        }
    }

    /// The replaced drive must stay closed: its old image may no longer exist.
    static func reopenClosedDisks(on engine: any MachineEngine, media: Media, excluding excludedID: Int? = nil) throws {
        guard !engine.isActive else { return }
        for (id, url) in [(0, media.boot), (1, media.second)] where id != excludedID {
            guard let url, engine.media.hardDisk(id: id)?.isEjected == true else { continue }
            engine.apply(.attachHardDisk(try SCSIDisk(writableImageAt: url), id: id))
        }
    }
}
