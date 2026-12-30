import SwiftUI

struct PaneGrid: View {
    @ObservedObject var model: WorkspaceController
    let quickLook: FileQuickLook
    @AppStorage("PaneDesk.split.columns") private var columns = 0.5
    @AppStorage("PaneDesk.split.rows") private var rows = 0.5
    @AppStorage("PaneDesk.split.gridTop") private var top = 0.5
    @AppStorage("PaneDesk.split.gridBottom") private var bottom = 0.5
    @AppStorage("PaneDesk.split.gridRows") private var gridRows = 0.5
    @AppStorage("PaneDesk.split.first") private var first = 1.0 / 3
    @AppStorage("PaneDesk.split.second") private var second = 2.0 / 3
    private var layout: PaneLayout { model.workspace.layout }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let width = size.width
            let height = size.height
            let minX = min(243, width / CGFloat(layout == .three ? 3 : 2))
            let minY = min(213, height / 2)
            let y = min(max(height * (layout == .grid ? gridRows : rows), minY), height - minY)
            let x = min(max(width * (layout == .three ? first : layout == .grid ? top : columns), minX),
                        width - minX * (layout == .three ? 2 : 1))
            let right = min(max(width * second, x + minX), width - minX)
            let lower = min(max(width * bottom, minX), width - minX)
            let bounds = CGRect(origin: .zero, size: size)
            let panels = rectangles(bounds, x: x, y: y, right: right, lower: lower)
            ZStack(alignment: .topLeading) {
                ForEach(0..<layout.count, id: \.self) { index in
                    let zoomed = model.zoomedPane == index
                    let hidden = model.zoomedPane != nil && !zoomed
                    let rect = zoomed ? bounds : panels[index]
                    FolderPane(model: model, quickLook: quickLook, index: index)
                        .frame(width: rect.width, height: rect.height)
                        .clipped().offset(x: rect.minX, y: rect.minY)
                        .opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).accessibilityHidden(hidden)
                }
                if model.zoomedPane == nil {
                    if layout == .columns || layout == .three || layout == .grid {
                        divider(layout == .three ? $first : layout == .grid ? $top : $columns,
                                extent: width, start: x, length: layout == .grid ? y : height,
                                minimum: minX, maximum: layout == .three ? right - minX : width - minX)
                    }
                    if layout == .three {
                        divider($second, extent: width, start: right, length: height, minimum: x + minX, maximum: width - minX)
                    }
                    if layout == .grid {
                        divider($bottom, extent: width, start: lower, length: height - y, minimum: minX, maximum: width - minX)
                            .offset(y: y)
                    }
                    if layout == .rows || layout == .grid {
                        divider(layout == .grid ? $gridRows : $rows, extent: height, start: y, length: width,
                                minimum: minY, maximum: height - minY, horizontal: true)
                    }
                }
            }
            .coordinateSpace(name: "PaneGrid")
        }
    }

    private func rectangles(_ bounds: CGRect, x: CGFloat, y: CGFloat, right: CGFloat, lower: CGFloat) -> [CGRect] {
        let w = bounds.width, h = bounds.height
        func panel(_ left: CGFloat, _ top: CGFloat, _ end: CGFloat, _ bottom: CGFloat) -> CGRect {
            CGRect(x: left, y: top, width: max(0, end-left), height: max(0, bottom-top))
        }
        switch layout {
        case .single: return [bounds]
        case .columns: return [panel(0,0,x-2,h), panel(x+2,0,w,h)]
        case .rows: return [panel(0,0,w,y-2), panel(0,y+2,w,h)]
        case .three: return [panel(0,0,x-2,h), panel(x+2,0,right-2,h), panel(right+2,0,w,h)]
        case .grid: return [panel(0,0,x-2,y-2), panel(x+2,0,w,y-2),
                            panel(0,y+2,lower-2,h), panel(lower+2,y+2,w,h)]
        }
    }

    private func divider(_ fraction: Binding<Double>, extent: CGFloat, start: CGFloat, length: CGFloat,
                         minimum: CGFloat, maximum: CGFloat, horizontal: Bool = false) -> some View {
        Rectangle().fill(Color(nsColor: .separatorColor))
            .frame(width: horizontal ? length : 1, height: horizontal ? 1 : length)
            .frame(width: horizontal ? length : 7, height: horizontal ? 7 : length)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { (horizontal ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() }
                else { NSCursor.pop() }
            }
            .onTapGesture(count: 2) {
                if layout == .three { first = 1.0/3; second = 2.0/3 }
                else { fraction.wrappedValue = 0.5 }
            }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("PaneGrid")).onChanged { event in
                guard extent > 0 else { return }
                let position = horizontal ? event.location.y : event.location.x
                fraction.wrappedValue = min(max(position, minimum), maximum) / extent
            })
            .offset(x: horizontal ? 0 : start - 3.5, y: horizontal ? start - 3.5 : 0)
    }
}
