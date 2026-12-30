import SwiftUI

// Resolve the native table under this list only, including after a layout change.
struct ListState: NSViewRepresentable {
    let key: String
    let ready: Bool
    let up: () -> Void
    let hover: (Int) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {
        view.up = up
        view.hover = hover
        view.configure(key: key, ready: ready)
    }
    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: NSView {
        weak var table: NSTableView?
        var up: (() -> Void)?
        var hover: ((Int) -> Void)?
        private var monitor: Any?
        private var timer: Timer?
        private var dragCount = NSPasteboard(name: .drag).changeCount
        private var tracking = false
        private var hoverRow = -1
        private var since = Date()
        private var lastPoint = NSPoint.zero
        private var current = ""
        private var restored = false
        private var scheduled = false
        private var ready = false
        private var pendingSave: DispatchWorkItem?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(key: String, ready: Bool) {
            if current != key {
                flush()
                restored = false
                current = key
                hoverRow = -1
            }
            self.ready = ready
            schedule()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() } else { schedule() }
        }

        override func layout() {
            super.layout()
            schedule()
        }

        private func schedule() {
            guard window != nil, !scheduled, !restored || table == nil else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.attach()
            }
        }

        private func locate(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, let scroll = table.enclosingScrollView,
               bounds.contains(convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), from: scroll)) {
                return table
            }
            for child in view.subviews {
                if let found = locate(child) { return found }
            }
            return nil
        }

        private func attach() {
            guard let content = window?.contentView, bounds.width > 0 else { return }
            if table == nil, let found = locate(content), let scroll = found.enclosingScrollView {
                table = found
                let center = NotificationCenter.default
                scroll.contentView.postsBoundsChangedNotifications = true
                center.addObserver(self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                center.addObserver(self, selector: #selector(changed), name: NSTableView.columnDidResizeNotification, object: found)
                center.addObserver(self, selector: #selector(flush), name: NSWindow.willCloseNotification, object: window)
                monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                    guard event.clickCount == 2, let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor,
                          let table = self.table, self.window?.attachedSheet == nil else { return event }
                    let point = table.convert(event.locationInWindow, from: nil)
                    guard let scroll = table.enclosingScrollView else { return event }
                    let clip = scroll.contentView
                    let local = clip.convert(event.locationInWindow, from: nil)
                    guard clip.bounds.contains(local), point.y >= 0, table.row(at: point) == -1 else { return event }
                    self.up?()
                    return nil
                }
                let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.trackDrag() }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
            guard ready, !restored, let table, let scroll = table.enclosingScrollView else { return }
            table.layoutSubtreeIfNeeded()
            let saved = UserDefaults.standard.dictionary(forKey: current)
            if let widths = saved?["widths"] as? [Double], widths.count == table.tableColumns.count {
                for (column, width) in zip(table.tableColumns, widths) {
                    column.width = min(column.maxWidth, max(column.minWidth, width))
                }
            }
            let y = saved?["y"] as? Double ?? -scroll.contentInsets.top
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(y, max(0, table.bounds.height - scroll.contentSize.height))))
            scroll.reflectScrolledClipView(scroll.contentView)
            restored = true
        }

        private func trackDrag() {
            let board = NSPasteboard(name: .drag)
            guard NSEvent.pressedMouseButtons & 1 != 0 else {
                if tracking { dragCount = board.changeCount }
                tracking = false
                hoverRow = -1
                return
            }
            if dragCount != board.changeCount {
                dragCount = board.changeCount
                tracking = board.types?.contains(.fileURL) == true
            }
            guard tracking, let table, let window, window.isVisible,
                  window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor, alphaValue > 0,
                  NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else {
                hoverRow = -1
                return
            }
            let point = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let row = table.visibleRect.contains(point) ? table.row(at: point) : -1
            if row != hoverRow || hypot(lastPoint.x-point.x, lastPoint.y-point.y) > 6 {
                hoverRow = row
                lastPoint = point
                since = Date()
            } else if row >= 0, Date().timeIntervalSince(since) > 0.75 {
                since = .distantFuture
                hover?(row)
            }
        }

        @objc private func changed() {
            guard restored, let table, let clip = table.enclosingScrollView?.contentView else { return }
            let key = current
            let widths = table.tableColumns.map(\.width)
            let y = clip.bounds.minY
            pendingSave?.cancel()
            let work = DispatchWorkItem { UserDefaults.standard.set(["widths": widths, "y": y], forKey: key) }
            pendingSave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        }
        @objc private func flush() {
            pendingSave?.perform()
            pendingSave = nil
        }
        func stop() {
            flush()
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            timer?.invalidate()
            timer = nil
            table = nil
            restored = false
        }
    }
}
