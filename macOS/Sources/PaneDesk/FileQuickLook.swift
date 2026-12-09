import AppKit
import QuickLookUI
import SwiftUI

@MainActor
final class FileQuickLook: NSResponder, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    struct Item: Hashable {
        let pane: Int
        let url: URL
    }

    private weak var window: NSWindow?
    private var item: Item?
    private var origins: [Item: Origin] = [:]

    func attach(to window: NSWindow) {
        guard window.nextResponder !== self else { return }
        if self.window?.nextResponder === self { self.window?.nextResponder = nextResponder }
        self.window = window
        nextResponder = window.nextResponder
        window.nextResponder = self
    }

    func preparePanel() {
        guard let window, window.isMainWindow, let panel = QLPreviewPanel.shared() else { return }
        if panel.dataSource !== self { panel.updateController() }
    }

    func followSelection(_ next: Item) {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
              panel.isVisible, panel.dataSource === self, item != next else { return }
        item = next
        panel.reloadData()
    }

    func show(_ item: Item, toggling: Bool = false) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if toggling, self.item == item, panel.isVisible, panel.dataSource === self {
            panel.orderOut(nil)
            return
        }
        if let window = origins[item]?.view?.window ?? window { attach(to: window) }
        self.item = item
        if panel.dataSource !== self {
            panel.updateController()
        } else if panel.currentPreviewItem?.previewItemURL != item.url {
            panel.reloadData()
        }
        panel.orderFront(nil)
        Task { [weak panel] in
            if let panel, NSApp.isActive, panel.isVisible, !panel.isKeyWindow { panel.makeKey() }
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { window?.isMainWindow == true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
        if item != nil { panel.reloadData() }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { item == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0, let item else { return nil }
        return item.url as NSURL
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated {
            guard event.type == .keyDown, event.charactersIgnoringModifiers == " ",
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
            if !event.isARepeat { panel.orderOut(nil) }
            return true
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        MainActor.assumeIsolated {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  let view = origin(for: item), let window = view.window, window.isVisible, !window.isMiniaturized else {
                return .zero
            }
            let visible = view.visibleRect.intersection(view.bounds)
            guard !visible.isEmpty else { return .zero }
            return window.convertToScreen(view.convert(visible, to: nil))
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!,
                                  contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
        var image: NSImage?
        MainActor.assumeIsolated {
            image = origin(for: item)?.image
            if let image { contentRect?.pointee = NSRect(origin: .zero, size: image.size) }
        }
        return image
    }

    private func origin(for preview: (any QLPreviewItem)?) -> OriginView? {
        guard let item, preview?.previewItemURL == item.url, let view = origins[item]?.view,
              view.window === window else { return nil }
        return view
    }

    private struct Origin {
        weak var view: OriginView?
    }

    struct Anchor: NSViewRepresentable {
        let quickLook: FileQuickLook
        let item: Item
        let image: NSImage

        func makeNSView(context: Context) -> OriginView { OriginView(frame: .zero) }

        func updateNSView(_ view: OriginView, context: Context) {
            view.register(with: quickLook, item: item, image: image)
        }

        static func dismantleNSView(_ view: OriginView, coordinator: ()) { view.unregister() }
    }

    final class OriginView: NSView {
        private weak var quickLook: FileQuickLook?
        private var item: Item?
        private(set) var image: NSImage?

        func register(with quickLook: FileQuickLook, item: Item, image: NSImage) {
            if self.quickLook !== quickLook || self.item != item {
                unregister()
                self.quickLook = quickLook
                self.item = item
            }
            self.image = image
            quickLook.origins[item] = Origin(view: self)
        }

        func unregister() {
            guard let quickLook, let item, quickLook.origins[item]?.view === self else { return }
            quickLook.origins.removeValue(forKey: item)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
