import AppKit

/// Supplies a screenshot when another pasteboard client requests its image bytes.
enum ScreenshotClipboard {
    private static let readLock = NSLock()
    private static var internalReadDepth = 0
    static let ownerType = NSPasteboard.PasteboardType("local.makstton.SicGo.screenshot-owner")

    static func withInternalRead<Value>(_ read: () -> Value) -> Value {
        readLock.lock(); internalReadDepth += 1; readLock.unlock()
        defer {
            readLock.lock(); internalReadDepth -= 1; readLock.unlock()
        }
        return read()
    }
    private static var isInternalRead: Bool {
        readLock.lock(); defer { readLock.unlock() }
        return internalReadDepth > 0
    }
    static func owner(in pasteboard: NSPasteboard) -> UUID? {
        pasteboard.string(forType: ownerType).flatMap(UUID.init(uuidString:))
    }
    static func materialize(in pasteboard: NSPasteboard) {
        guard owner(in: pasteboard) != nil else { return }
        _ = pasteboard.data(forType: .png)
        _ = pasteboard.data(forType: .tiff)
    }
    static func write(png: Data, tiff: Data?, owner: UUID, to pasteboard: NSPasteboard,
                      onRead: @escaping () -> Void) -> Bool {
        var representations: [NSPasteboard.PasteboardType: Data] = [.png: png]
        if let tiff { representations[.tiff] = tiff }
        let item = NSPasteboardItem()
        let provider = ImageProvider(representations: representations, onRead: onRead)
        guard item.setDataProvider(provider, forTypes: Array(representations.keys)),
              item.setString(owner.uuidString, forType: ownerType) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    // AppKit retains a registered provider while its promised data is needed.
    private final class ImageProvider: NSObject, NSPasteboardItemDataProvider {
        private let representations: [NSPasteboard.PasteboardType: Data]
        private let onRead: () -> Void
        private let lock = NSLock()
        private var didRead = false

        init(representations: [NSPasteboard.PasteboardType: Data], onRead: @escaping () -> Void) {
            self.representations = representations; self.onRead = onRead
        }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                        provideDataForType type: NSPasteboard.PasteboardType) {
            guard representations[type] != nil else { return }
            // Materialize both formats before closing the editor so subsequent
            // pastes remain independent of the editor and provider lifetime.
            for (type, data) in representations { item.setData(data, forType: type) }
            lock.lock()
            let notify = !didRead
            didRead = true
            lock.unlock()
            if notify, !ScreenshotClipboard.isInternalRead { onRead() }
        }
    }
}
