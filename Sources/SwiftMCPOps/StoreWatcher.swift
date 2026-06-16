import Foundation
import Darwin
import SwiftMCP  // mcpLog — diagnostics must go to stderr, never stdout

/// A native file watcher for hot-reloading configurations using macOS DispatchSourceFS
public final class StoreWatcher: @unchecked Sendable {
    private let fileURL: URL
    private let onChange: @Sendable () -> Void
    private let queue: DispatchQueue
    
    private var dirDescriptor: Int32 = -1
    private var dispatchSource: DispatchSourceFileSystemObject?
    private var debounceWorkItem: DispatchWorkItem?
    private var lastModificationDate: Date?
    
    public init(fileURL: URL, onChange: @escaping @Sendable () -> Void) {
        self.fileURL = fileURL
        self.onChange = onChange
        self.queue = DispatchQueue(label: "com.antigravity.swift-mcp-router.watcher", qos: .utility)
        self.lastModificationDate = self.getFileModificationDate()
    }
    
    deinit {
        stop()
    }
    
    /// Start watching the parent directory for write events to catch atomic swaps
    public func start() {
        let parentDirURL = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDirURL.path) {
            try? fm.createDirectory(at: parentDirURL, withIntermediateDirectories: true)
        }
        
        let fd = open(parentDirURL.path, O_EVTONLY)
        guard fd >= 0 else {
            mcpLog("[Watcher] Failed to open parent directory: \(parentDirURL.path)")
            return
        }
        
        self.dirDescriptor = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write],
            queue: queue
        )
        
        source.setEventHandler { [weak self] in
            self?.handleDirectoryEvent()
        }
        
        source.setCancelHandler { [fd] in
            close(fd)
        }
        
        self.dispatchSource = source
        source.resume()
        
        mcpLog("[Watcher] Started watching: \(fileURL.lastPathComponent) (via parent: \(parentDirURL.path))")
    }
    
    public func stop() {
        dispatchSource?.cancel()
        dispatchSource = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
    }
    
    private func handleDirectoryEvent() {
        debounceWorkItem?.cancel()
        
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let currentDate = self.getFileModificationDate()
            if currentDate != self.lastModificationDate {
                self.lastModificationDate = currentDate
                mcpLog("[Watcher] Configuration change detected for \(self.fileURL.lastPathComponent)")
                self.onChange()
            }
        }
        
        self.debounceWorkItem = workItem
        // Debounce by 250ms
        queue.asyncAfter(deadline: .now() + 0.25, execute: workItem)
    }
    
    private func getFileModificationDate() -> Date? {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            return attrs[.modificationDate] as? Date
        } catch {
            return nil
        }
    }
}
