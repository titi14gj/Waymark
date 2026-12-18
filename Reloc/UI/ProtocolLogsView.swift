import SwiftUI
import UIKit

struct ProtocolLogsView: View {
    @ObservedObject var viewModel: RelocViewModel
    @ObservedObject private var monitor: LiveCoreLocationMonitor
    @State private var filterText = ""
    @State private var categoryFilter: LogCategory = .all
    @State private var copiedBanner = false
    @State private var confirmClear = false

    enum LogCategory: String, CaseIterable, Identifiable {
        case all
        case nmea
        case errors
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L10n.tr("logs.category.all")
            case .nmea: return L10n.tr("logs.category.nmea")
            case .errors: return L10n.tr("logs.category.errors")
            }
        }
    }

    init(viewModel: RelocViewModel) {
        self.viewModel = viewModel
        self._monitor = ObservedObject(wrappedValue: viewModel.coreLocation)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var filteredEvents: [ProtocolEvent] {
        let base: [ProtocolEvent]
        switch categoryFilter {
        case .all:
            base = viewModel.events
        case .nmea:
            base = viewModel.events.filter {
                $0.name.localizedCaseInsensitiveContains("location") || $0.name.hasPrefix("dvt_")
            }
        case .errors:
            base = viewModel.events.filter(\.isError)
        }

        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.name.lowercased().contains(q) || $0.detail.lowercased().contains(q)
        }
    }

    var body: some View {
        let events = filteredEvents
        NavigationStack {
            List {
                Section {
                    monitorRow
                    if let t = monitor.latest {
                        LabeledContent(L10n.tr("logs.telemetry.coords")) {
                            Text(String(format: "%.5f, %.5f", t.latitude, t.longitude))
                                .monospacedDigit().textSelection(.enabled)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                        LabeledContent(L10n.tr("logs.telemetry.acc_alt"), value: String(format: "±%.1f m · %.0f m", t.horizontalAccuracy,t.altitude))
                        sourceRow("logs.telemetry.simulated", t.isSimulatedBySoftware)
                        sourceRow("logs.telemetry.accessory", t.isProducedByAccessory)
                        Text(t.timestamp, style: .time).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker(L10n.tr("logs.title"),selection:$categoryFilter) {
                        ForEach(LogCategory.allCases) { cat in Text(cat.title).tag(cat) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top:0,leading:0,bottom:6,trailing:0))
                    .listRowSeparator(.hidden)
                    if events.isEmpty {
                        ContentUnavailableView(
                            L10n.tr(viewModel.events.isEmpty ? "logs.empty.title" : "ui.noResult"),
                            systemImage: viewModel.events.isEmpty ? "waveform.path.ecg" : "magnifyingglass",
                            description: viewModel.events.isEmpty ? Text(L10n.tr("logs.empty.subtitle")) : nil
                        ).listRowBackground(Color.clear)
                    } else {
                        ForEach(events.reversed()) { event in
                            DisclosureGroup {
                                Text(event.detail)
                                    .font(.footnote.monospaced()).textSelection(.enabled)
                                    .environment(\.layoutDirection,.leftToRight)
                                    .frame(maxWidth:.infinity,alignment:.leading)
                                    .padding(.vertical,6)
                            } label: {
                                Label {
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(event.name).font(.subheadline.weight(.medium))
                                        Text(Self.timeFormatter.string(from:event.timestamp))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName:event.isError ? "exclamationmark.triangle.fill" : "waveform")
                                        .foregroundStyle(event.isError ? Color.orange : Color.accentColor)
                                }
                            }
                        }
                    }
                } header: { Text(L10n.format("logs.events_count",events.count)) }
            }
            .navigationTitle(L10n.tr("logs.title"))
            .searchable(text:$filterText,prompt:L10n.tr("logs.search.prompt"))
            .toolbar {
                ToolbarItem(placement:.topBarTrailing) {
                    Menu {
                        Button {
                            UIPasteboard.general.string = viewModel.exportedLogsText()
                            copiedBanner = true
                            DispatchQueue.main.asyncAfter(deadline:.now()+1.5) { copiedBanner = false }
                        } label: { Label(L10n.tr("ui.copyLogs"),systemImage:"doc.on.doc") }
                        Button(role:.destructive) { confirmClear = true } label: {
                            Label(L10n.tr("ui.clearLogs"),systemImage:"trash")
                        }
                    } label: {
                        Label(L10n.tr("ui.more"),systemImage:copiedBanner ? "checkmark" : "ellipsis")
                    }
                    .disabled(viewModel.events.isEmpty)
                    .confirmationDialog(L10n.tr("ui.clearLogs"),isPresented:$confirmClear,titleVisibility:.visible) {
                        Button(L10n.tr("common.clear"),role:.destructive) {viewModel.clearLogs()}
                    }
                }
            }
        }
    }

    private func sourceRow(_ key:String,_ value:Bool?) -> some View {
        LabeledContent(L10n.tr(key),value:value.map {L10n.tr($0 ? "ui.flagYes":"ui.flagNo")} ?? "—")
    }

    private var monitorRow: some View {
        HStack {
            Label {
                VStack(alignment:.leading,spacing:4) {
                    Text(L10n.tr("logs.telemetry.title")).font(.headline)
                    Text(L10n.tr(monitor.isMonitoring ? "logs.telemetry.monitoring" : "logs.telemetry.idle"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName:monitor.isMonitoring ? "location.fill":"location")
                    .font(.title2).foregroundStyle(Color.accentColor)
            }
            Spacer()
            if viewModel.snapshot.isRunning {
                Text(L10n.tr("places.active_badge")).foregroundStyle(.secondary)
            } else {
                Button(L10n.tr(monitor.isMonitoring ? "common.stop" : "logs.telemetry.start")) {
                    if monitor.isMonitoring { monitor.stop() } else { monitor.requestAndStart() }
                }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                 .tint(monitor.isMonitoring ? Color.red : Color.accentColor)
            }
        }.padding(.vertical,6)
    }
}
