import SwiftUI

/// Queues and scheduler: like IDM's Scheduler window.
struct QueuesView: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                VStack(spacing: 0) {
                    List(selection: $selectedID) {
                        ForEach(manager.queues) { queue in
                            HStack {
                                Text(queue.name)
                                Spacer()
                                if manager.isRunning(queue) && !queue.isMain {
                                    Image(systemName: "play.fill").foregroundStyle(.green).font(.caption)
                                }
                            }
                            .tag(queue.id)
                        }
                    }
                    HStack(spacing: 0) {
                        Button {
                            let queue = DownloadQueue(name: "Queue \(manager.queues.count)")
                            manager.queues.append(queue)
                            selectedID = queue.id
                        } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                        Button {
                            guard let id = selectedID,
                                  let queue = manager.queues.first(where: { $0.id == id }), !queue.isMain else { return }
                            manager.stopQueue(queue)
                            for item in manager.items where item.record.queueID == id {
                                item.record.queueID = manager.mainQueue.id
                            }
                            manager.queues.removeAll { $0.id == id }
                            selectedID = manager.queues.first?.id
                        } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                        .disabled(selectedQueue?.isMain ?? true)
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    .padding(6)
                }
                .frame(minWidth: 170, idealWidth: 190, maxWidth: 240)

                Group {
                    if let id = selectedID, let current = manager.queues.first(where: { $0.id == id }) {
                        QueueEditor(queue: Binding(
                            get: { manager.queues.first(where: { $0.id == id }) ?? current },
                            set: { newValue in
                                if let i = manager.queues.firstIndex(where: { $0.id == id }) { manager.queues[i] = newValue }
                            }
                        ))
                        .id(id)
                    } else {
                        Text("Select a queue").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 380)
            }
            Divider()
            HStack {
                if let queue = selectedQueue, !queue.isMain {
                    if manager.isRunning(queue) {
                        Button("Stop Queue Now") { manager.stopQueue(queue) }
                    } else {
                        Button("Start Queue Now") { manager.startQueue(queue) }
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 640, height: 500)
        .onAppear { selectedID = selectedID ?? manager.queues.first?.id }
    }

    private var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return manager.queues.firstIndex { $0.id == selectedID }
    }

    private var selectedQueue: DownloadQueue? {
        selectedIndex.map { manager.queues[$0] }
    }
}

struct QueueEditor: View {
    @Binding var queue: DownloadQueue
    private let weekdaySymbols = Calendar.current.shortWeekdaySymbols // index 0 = Sunday

    var body: some View {
        Form {
            Section("Queue") {
                TextField("Name", text: $queue.name)
                Stepper(value: $queue.maxConcurrent, in: 1...16) {
                    LabeledContent("Downloads at the same time", value: "\(queue.maxConcurrent)")
                }
                if queue.isMain {
                    Text("Downloads in the main queue start as soon as they're added.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if !queue.isMain {
                Section("Schedule") {
                    Toggle("Start this queue automatically", isOn: $queue.schedule.enabled)
                    DatePicker("Start at", selection: minuteBinding(\.startMinute), displayedComponents: .hourAndMinute)
                        .disabled(!queue.schedule.enabled)
                    Toggle("Stop at", isOn: $queue.schedule.stopEnabled)
                        .disabled(!queue.schedule.enabled)
                    if queue.schedule.stopEnabled {
                        DatePicker("Stop time", selection: minuteBinding(\.stopMinute), displayedComponents: .hourAndMinute)
                            .disabled(!queue.schedule.enabled)
                    }
                    LabeledContent("Days") {
                        HStack(spacing: 4) {
                            ForEach(1...7, id: \.self) { day in
                                Toggle(weekdaySymbols[day - 1], isOn: dayBinding(day))
                                    .toggleStyle(.button)
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(!queue.schedule.enabled)
                    Text(queue.schedule.weekdays.isEmpty ? "No days selected means every day." : " ")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("When the queue finishes") {
                    Picker("Then", selection: $queue.afterAction) {
                        ForEach(AfterQueueAction.available) { action in
                            Text(action.label).tag(action)
                        }
                    }
                    if queue.afterAction == .shutDown {
                        Text("macOS asks once for permission to let Cascade control System Events.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func minuteBinding(_ keyPath: WritableKeyPath<QueueSchedule, Int>) -> Binding<Date> {
        Binding(
            get: {
                let minute = queue.schedule[keyPath: keyPath]
                return Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                queue.schedule[keyPath: keyPath] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            }
        )
    }

    private func dayBinding(_ day: Int) -> Binding<Bool> {
        Binding(
            get: { queue.schedule.weekdays.contains(day) },
            set: { on in
                if on { queue.schedule.weekdays.insert(day) } else { queue.schedule.weekdays.remove(day) }
            }
        )
    }
}
