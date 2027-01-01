import SwiftUI
// MARK: - Skill 管理页（内置 + 用户自定义）

struct AgentSkillSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var userSkills: [AgentSkill] = AgentSkillStore.loadUserSkills()
    @State private var editing: AgentSkill?
    @State private var showingNew = false

    private var allSkills: [AgentSkill] {
        AgentSkillEngine.merged(userSkills: userSkills)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(allSkills) { skill in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(skill.name).font(.subheadline.weight(.medium))
                                Text(skill.isBuiltin ? "内置" : "自定义")
                                    .font(.caption2)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { skill.enabled },
                                    set: { setEnabled(skill, $0) }))
                                    .labelsHidden()
                            }
                            Text(skill.trigger)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .mengyuEntrance()
                        .onTapGesture { if !skill.isBuiltin { editing = skill } }
                        .swipeActions(edge: .trailing) {
                            if !skill.isBuiltin {
                                Button(role: .destructive) { delete(skill) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    Button {
                        showingNew = true
                    } label: {
                        Label("新增 Skill", systemImage: "plus.circle")
                    }
                } header: {
                    Text("Agent Skill")
                } footer: {
                    Text("上下文只注入已启用 skill 的名称与触发说明，正文按任务自动选用或 load_skill 加载。skill 只指导流程，不得绕过受控写确认与密钥打码；手册不要写真实凭据。点自定义 skill 可编辑，内置可停用不可删。")
                }
            }
            .mengyuAnimated(allSkills.count)
            .navigationTitle("Skill")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $editing) { skill in
                AgentSkillEditorView(skill: skill) { saved in
                    AgentSkillEngine.upsert(into: &userSkills, skill: saved)
                    AgentSkillStore.saveUserSkills(userSkills)
                }
            }
            .sheet(isPresented: $showingNew) {
                AgentSkillEditorView(skill: nil) { saved in
                    var item = saved
                    item.id = AgentSkillEngine.makeUserSkillID(
                        name: saved.name, existing: allSkills)
                    AgentSkillEngine.upsert(into: &userSkills, skill: item)
                    AgentSkillStore.saveUserSkills(userSkills)
                }
            }
        }
    }

    private func setEnabled(_ skill: AgentSkill, _ enabled: Bool) {
        var item = skill
        item.enabled = enabled
        AgentSkillEngine.upsert(into: &userSkills, skill: item)
        AgentSkillStore.saveUserSkills(userSkills)
    }

    private func delete(_ skill: AgentSkill) {
        AgentSkillEngine.remove(from: &userSkills, id: skill.id)
        AgentSkillStore.saveUserSkills(userSkills)
    }
}

struct AgentSkillEditorView: View {
    let skill: AgentSkill?
    let onSave: (AgentSkill) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var trigger = ""
    @State private var bodyText = ""
    @State private var enabled = true

    var body: some View {
        NavigationStack {
            Form {
                Section("名称与触发说明") {
                    TextField("名称", text: $name)
                    TextField("触发说明（什么任务该用它）", text: $trigger, axis: .vertical)
                        .lineLimit(2...4)
                    Toggle("启用", isOn: $enabled)
                }
                Section("手册正文（不要写真实凭据）") {
                    TextEditor(text: $bodyText)
                        .frame(minHeight: 220)
                        .font(.footnote)
                }
            }
            .navigationTitle(skill == nil ? "新增 Skill" : "编辑 Skill")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(AgentSkill(
                            id: skill?.id ?? "user-skill",
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            trigger: trigger.trimmingCharacters(in: .whitespacesAndNewlines),
                            body: bodyText, enabled: enabled,
                            isBuiltin: skill?.isBuiltin ?? false))
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                        || trigger.trimmingCharacters(in: .whitespaces).isEmpty
                        || bodyText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                if let skill {
                    name = skill.name
                    trigger = skill.trigger
                    bodyText = skill.body
                    enabled = skill.enabled
                }
            }
        }
    }
}

// MARK: - 人格档案页（可查看/切换/关闭）

struct AgentPersonaSheet: View {
    @Binding var selectedID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("人格", selection: $selectedID) {
                        Text("夭夭（内置人格包）").tag(AgentPersonaEngine.yaoyao.id)
                        Text("普通助手（关闭人格）").tag(AgentPersonaEngine.plainID)
                    }
                    .pickerStyle(.inline)
                    .onChange(of: selectedID) { _, value in
                        AgentPersonaStore.selectedID = value
                    }
                } footer: {
                    Text(AgentPersonaEngine.yaoyao.disclaimer)
                }
                Section("人格提示词（可查看）") {
                    Text(AgentPersonaEngine.yaoyao.systemPrompt)
                        .font(.footnote)
                }
                Section("初始记忆种子（可查看）") {
                    ForEach(AgentPersonaEngine.yaoyao.memorySeeds, id: \.self) { seed in
                        Text(seed).font(.footnote)
                    }
                }
            }
            .navigationTitle("人格档案")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
