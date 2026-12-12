import SwiftUI

struct RunnerGroupPicker: View {
    let groups: [RunnerTaskGroup]
    @Binding var selection: UUID?

    var body: some View {
        Picker("分组", selection: $selection) {
            Text(RunnerTaskGroup.ungroupedName).tag(UUID?.none)
            ForEach(groups) { group in Text(group.name).tag(Optional(group.id)) }
        }.labelsHidden()
    }
}

struct RunnerGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: RunnerGroupDraft
    let tasks: [RunnerTask]
    let groups: [RunnerTaskGroup]
    let onSave: (RunnerGroupDraft) throws -> Void
    @State private var errorMessage: String?

    var body: some View {
        AppEditorSheet(draft.groupID == nil ? "新建分组" : "编辑分组", width: AppTokens.sheetCompact, tool: .runner) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                TextField("分组名称", text: $draft.name, prompt: Text("分组名称，例如：开发环境"))
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: draft.name) { errorMessage = nil }
                if let errorMessage { AppBanner(errorMessage, severity: .error) }
                if !tasks.isEmpty {
                    HStack {
                        Text("分组任务").font(.headline)
                        Spacer()
                        Text("已选 \(draft.taskIDs.count) 项").foregroundStyle(.secondary).monospacedDigit()
                    }
                    List(tasks) { task in
                        Toggle(isOn: membership(for: task.id)) {
                            HStack(spacing: AppTokens.inlineGap) {
                                WorkspaceTaskIcon(task: task, size: 24)
                                Text(task.name).lineLimit(1).truncationMode(.middle).help(task.name)
                                Spacer()
                                if let group = groups.first(where: { $0.id == task.groupID }) {
                                    Text(group.name).font(.callout).foregroundStyle(.secondary)
                                        .lineLimit(1).frame(maxWidth: 140, alignment: .trailing).help(group.name)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                    .listStyle(.inset).scrollContentBackground(.hidden)
                    .frame(height: min(CGFloat(tasks.count) * 32 + 20, 212))
                    .appSurface(cornerRadius: AppTokens.radiusControl)
                    Text(draft.groupID == nil ? "勾选的任务会从原分组移到这里，也可以先创建空分组。" : "勾选的任务会移到这里。取消勾选的本组任务会移到“未分组”。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.cardPadding)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("保存", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func membership(for id: UUID) -> Binding<Bool> {
        Binding(get: { draft.taskIDs.contains(id) }, set: { selected in
            if selected { draft.taskIDs.insert(id) } else { draft.taskIDs.remove(id) }
        })
    }

    private func save() {
        do {
            try onSave(draft)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
