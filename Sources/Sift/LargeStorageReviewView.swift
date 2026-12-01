import SwiftUI

struct LargeStorageReviewView: View {
    @ObservedObject var model: LargeStorageReviewModel
    let projectRoots: [URL]
    @State private var showsAll = false
    @State private var expanded = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(SiftChartStyle.rule).frame(height: 1).padding(.bottom, 8)
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("WORTH REVIEWING").font(.caption2.weight(.semibold)).tracking(0.7)
                    Text("Large storage · not cleanup savings").font(.caption2).foregroundStyle(SiftChartStyle.secondaryText)
                }
                Spacer()
                if model.isScanning {
                    ProgressView().controlSize(.small)
                    Button("Stop") { model.stop() }.font(.caption).buttonStyle(.plain)
                } else {
                    Button { model.refresh(projectRoots: projectRoots) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).help("Refresh known large-storage locations").accessibilityLabel("Refresh large storage")
                }
            }
            if !model.items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider().padding(.leading, 40) }
                        row(item)
                    }
                }.siftStorageSurface()
                if model.items.count > 4 {
                    Button(showsAll ? "Show less" : "Show all \(model.items.count) locations") { showsAll.toggle() }
                        .font(.caption).buttonStyle(.plain).foregroundStyle(SiftChartStyle.accent)
                }
            } else {
                Text(model.isScanning ? "Checking known locations…" : "No measured locations over 1 GB in the checked sources.")
                    .font(.caption).foregroundStyle(SiftChartStyle.secondaryText)
            }
            HStack(alignment: .firstTextBaseline) {
                if model.isScanning {
                    Text(model.discovered > 0 ? "Checked \(model.checked) of \(model.discovered) locations · results appear as they finish" : "Finding SDKs, VM disks, models, and installed apps…")
                } else if let date = model.lastMeasured {
                    Text("\(model.limited ? "Partial · checked \(model.checked) of \(model.discovered)" : "Checked \(model.checked) locations") · \(date.formatted(date: .omitted, time: .shortened))")
                }
                Spacer(minLength: 4)
                Button("Add folder…") { model.addFolder(projectRoots: projectRoots) }
                    .buttonStyle(.plain).foregroundStyle(SiftChartStyle.accent).disabled(model.isScanning)
            }.font(.caption2).foregroundStyle(SiftChartStyle.mutedText)
            if let notice = model.notice { Text(notice).font(.caption2).foregroundStyle(.orange) }
            if model.discoveryLimited {
                Text("Project discovery reached its limit. Add a specific folder to include deeper SDK or VM locations.")
                    .font(.caption2).foregroundStyle(SiftChartStyle.mutedText)
            }
            Text("Read-only · known locations and configured projects, not the whole disk. Sizes are allocated file bytes; shared APFS storage can overlap. Persistent data may be in use. Nothing here is selected or deleted by cleanup.")
                .font(.caption2).foregroundStyle(SiftChartStyle.mutedText).fixedSize(horizontal: false, vertical: true)
        }.padding(.top, 22)
    }

    private var visibleItems: [LargeStorageItem] { showsAll ? model.items : Array(model.items.prefix(4)) }

    private func row(_ item: LargeStorageItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Image(systemName: item.location.kind.symbol).foregroundStyle(SiftChartStyle.secondaryText).frame(width: 19)
                Button {
                    if expanded.contains(item.id) { expanded.remove(item.id) } else { expanded.insert(item.id) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(item.location.name).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            Image(systemName: expanded.contains(item.id) ? "chevron.down" : "chevron.right").font(.system(size: 8))
                        }
                        Text(item.location.kind.rawValue).font(.caption2).foregroundStyle(SiftChartStyle.secondaryText)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(item.location.url.path)
                HStack(spacing: 4) {
                    if item.isPartial { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).help(item.warnings.joined(separator: "\n")) }
                    Text(item.sizeLabel).monospacedDigit()
                }.font(.caption2).foregroundStyle(SiftChartStyle.secondaryText).fixedSize()
                Button("Reveal") { model.reveal(item) }.buttonStyle(SiftQuietButtonStyle())
                    .help("Reveal in Finder").accessibilityLabel("Reveal \(item.location.name) in Finder")
            }
            if expanded.contains(item.id) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.location.url.path).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text("Measured \(item.date.formatted(date: .abbreviated, time: .shortened)) · not guaranteed removable space")
                    ForEach(item.warnings, id: \.self) { Text($0).foregroundStyle(.orange).textSelection(.enabled) }
                    if item.location.alwaysShow {
                        Button("Remove from review list") { model.removeFolder(item, projectRoots: projectRoots) }
                            .buttonStyle(.plain).disabled(model.isScanning)
                    }
                }.font(.caption2).foregroundStyle(SiftChartStyle.secondaryText).padding(.leading, 28)
            }
        }.padding(.horizontal, 12).padding(.vertical, 11)
    }
}
