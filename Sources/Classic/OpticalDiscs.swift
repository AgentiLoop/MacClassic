import Foundation
import IOKit
import IOKit.storage
import DiskArbitration

/// Optical discs in drives connected to this Mac, for use as CD-ROM media.
enum OpticalDiscs {
    struct Disc: Equatable {
        /// The whole-disc raw device, such as /dev/rdisk4.
        var device: URL
        /// The mounted volume's name where the host knows one, otherwise the kind of media.
        var name: String
    }

    /// Every CD, DVD or Blu-ray disc the I/O Registry lists as whole media.
    static func list() -> [Disc] {
        var discs: [Disc] = []
        let session = DASessionCreate(kCFAllocatorDefault)
        for (mediaClass, kind) in [(kIOCDMediaClass, "CD"), (kIODVDMediaClass, "DVD"), (kIOBDMediaClass, "Blu-ray Disc")] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(mediaClass), &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                func property(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                guard property(kIOMediaWholeKey) as? Bool == true, let bsd = property(kIOBSDNameKey) as? String else { continue }
                var name = kind
                // The volume, if the host mounted one, is on the whole disc or its first slices.
                if let session {
                    for candidate in [bsd, bsd + "s1", bsd + "s2", bsd + "s3"] {
                        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, candidate),
                              let description = DADiskCopyDescription(disk) as? [CFString: Any],
                              let volume = description[kDADiskDescriptionVolumeNameKey] as? String, !volume.isEmpty else { continue }
                        name = volume
                        break
                    }
                }
                let disc = Disc(device: URL(fileURLWithPath: "/dev/r" + bsd), name: name)
                if !discs.contains(disc) { discs.append(disc) }
            }
        }
        return discs
    }
}
