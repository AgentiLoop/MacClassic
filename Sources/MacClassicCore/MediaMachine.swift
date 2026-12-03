/// The drives every emulated Macintosh here has, for code that handles media without
/// caring which machine it is: two floppy drives, a CD-ROM drive, and hard disks by SCSI ID.
public protocol MediaMachine {
    var floppyDrives: [FloppyPort] { get set }
    /// False when the ROM had no .Sony driver to replace: the drives exist but nothing uses them.
    var hasFloppyDrive: Bool { get }
    var cdromDrive: SCSICDROM? { get set }
    func hardDisk(id: Int) -> SCSIDisk?
    mutating func attachHardDisk(_ disk: SCSIDisk, id: Int)
    @discardableResult mutating func detachHardDisk(id: Int) -> SCSIDisk?
    /// Restarts the machine as its reset switch would, leaving media where it is.
    mutating func reset() throws
}

/// A change to a machine's media, made between instructions.
public enum MediaCommand: Sendable {
    case insertFloppy(FloppyDisk, drive: Int)
    case ejectFloppy(drive: Int)
    case insertCD(MediaFile)
    case ejectCD
    /// Replaces the hard disk at `id` (nil removes it), closing the old image, and restarts
    /// the machine, which looks for hard disks only when it starts up.
    case changeHardDisk(SCSIDisk?, id: Int)
    /// Attaches a disk without a restart, for a machine that is about to be restarted.
    case attachHardDisk(SCSIDisk, id: Int)
    case reset
    /// Closes the floppy and CD-ROM images, when the emulator quits.
    case closeRemovableMedia
}

public extension MediaMachine {
    /// The hard disks attached, in SCSI ID order.
    var hardDisks: [SCSIDisk] { (0..<7).compactMap { hardDisk(id: $0) } }

    mutating func apply(_ command: MediaCommand) {
        switch command {
        case .insertFloppy(let disk, let drive): floppyDrives[drive].insert(disk)
        case .ejectFloppy(let drive): floppyDrives[drive].eject()
        case .insertCD(let disc): cdromDrive?.insert(disc)
        case .ejectCD: cdromDrive?.eject()
        case .changeHardDisk(let disk, let id):
            // Closing the old image releases its lock; the guest is about to restart.
            if let old = detachHardDisk(id: id) { try? old.eject(force: true) }
            if let disk { attachHardDisk(disk, id: id) }
            try? reset()
        case .attachHardDisk(let disk, let id): attachHardDisk(disk, id: id)
        case .reset: try? reset()
        case .closeRemovableMedia:
            for drive in floppyDrives.indices { floppyDrives[drive].eject() }
            cdromDrive?.eject()
        }
    }

    /// Moves another machine's disks into this one, which has not started up: hard disks
    /// to the same SCSI IDs, the disc in the CD-ROM drive, floppy disks to the same drives.
    /// It is how a machine is rebuilt around another ROM. `other` must not run again, or
    /// both would write the same images. A machine whose ROM gave it no floppy drives
    /// cannot hold floppy disks: their images are closed.
    mutating func takeMedia(from other: any MediaMachine) {
        for id in 0..<7 {
            guard var disk = other.hardDisk(id: id) else { continue }
            disk.reset()
            attachHardDisk(disk, id: id)
        }
        if var drive = other.cdromDrive {
            drive.reset()
            cdromDrive = drive
        }
        var drives = other.floppyDrives
        for drive in drives.indices {
            if hasFloppyDrive { drives[drive].reset() } else { drives[drive].eject() }
        }
        floppyDrives = drives
    }
}

extension Quadra700: MediaMachine {
    public var floppyDrives: [FloppyPort] {
        get { bus.floppies }
        set { bus.floppies = newValue }
    }
    public var hasFloppyDrive: Bool { bus.hasFloppyDrive }
    public var cdromDrive: SCSICDROM? {
        get { bus.scsi.cdrom }
        set { bus.scsi.cdrom = newValue }
    }
    public func hardDisk(id: Int) -> SCSIDisk? { bus.scsi.targets[id] }
    public mutating func attachHardDisk(_ disk: SCSIDisk, id: Int) {
        var disk = disk
        disk.configuredCPUClockHz = 25_000_000 * UInt32(processor.speedMultiplier)
        bus.scsi.attach(disk, id: id)
    }
    public mutating func detachHardDisk(id: Int) -> SCSIDisk? { bus.scsi.detach(id: id) }
}

extension MacintoshClassic: MediaMachine {
    public var floppyDrives: [FloppyPort] {
        get { bus.floppies }
        set { bus.floppies = newValue }
    }
    public var hasFloppyDrive: Bool { bus.hasFloppyDrive }
    public var cdromDrive: SCSICDROM? {
        get { bus.scsi.cdrom }
        set { bus.scsi.cdrom = newValue }
    }
    public func hardDisk(id: Int) -> SCSIDisk? { bus.scsi.targets[id] }
    public mutating func attachHardDisk(_ disk: SCSIDisk, id: Int) {
        var disk = disk
        disk.configuredCPUClockHz = 7_833_600
        bus.scsi.attach(disk, id: id)
    }
    public mutating func detachHardDisk(id: Int) -> SCSIDisk? { bus.scsi.detach(id: id) }
}
