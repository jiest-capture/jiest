import SwiftUI

struct PrivacyPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var keywordDraft = ""
    @State private var keywordResult: (applied: Int, removed: Int)?

    private var preferences: AppPreferences { viewModel.preferences }

    private func row<Content: View>(_ id: String, @ViewBuilder content: () -> Content) -> some View {
        content().preferenceSearchAnchor(id, isFocused: viewModel.focusedPreferenceID == id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            redactionCard
            rulesCard
            keywordsCard
        }
    }

    private var redactionCard: some View {
        sectionCard(
            id: "privacy.redaction",
            title: L10n.tr("preferences.redaction.section.title"),
            focusedID: viewModel.focusedPreferenceID
        ) {
            row("privacy.redaction.auto_on_capture") {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.tr("preferences.redaction.auto_on_capture"), isOn: Binding(
                        get: { preferences.autoRedactionConfig.autoRedactOnCapture },
                        set: { enabled in viewModel.mutate { $0.autoRedactionConfig.autoRedactOnCapture = enabled } }
                    ))
                    Text(L10n.tr("preferences.redaction.auto_on_capture_hint"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider().opacity(0.5)

            row("privacy.redaction.mode") {
                HStack {
                    Text(L10n.tr("preferences.redaction.conceal_mode"))
                    Spacer()
                    Picker(L10n.tr("preferences.redaction.conceal_mode"), selection: Binding(
                        get: { preferences.autoRedactionConfig.concealMode },
                        set: { mode in viewModel.mutate { $0.autoRedactionConfig.concealMode = mode } }
                    )) {
                        Text(L10n.tr("editor.sub.conceal.mosaic")).tag(ConcealMode.mosaic)
                        Text(L10n.tr("editor.sub.conceal.blur")).tag(ConcealMode.blur)
                        Text(L10n.tr("editor.sub.conceal.erase")).tag(ConcealMode.erase)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .id(localization.revision)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], alignment: .leading, spacing: 6) {
                ForEach(SensitiveEntityKind.allCases, id: \.self) { kind in
                    row("privacy.redaction.\(kind.rawValue)") {
                        Toggle(kind.displayName, isOn: Binding(
                            get: { preferences.autoRedactionConfig.enabledKinds.contains(kind) },
                            set: { enabled in
                                viewModel.mutate {
                                    if enabled {
                                        $0.autoRedactionConfig.enabledKinds.insert(kind)
                                    } else {
                                        $0.autoRedactionConfig.enabledKinds.remove(kind)
                                    }
                                }
                            }
                        ))
                    }
                }
            }
        }
    }

    private var rulesCard: some View {
        let rules = preferences.customRedactionRules
        let limit = PreferencesViewModel.maxCustomRedactionRules
        return sectionCard(
            id: "privacy.rules",
            title: L10n.tr("preferences.privacy.rules.section.title"),
            focusedID: viewModel.focusedPreferenceID
        ) {
            Text(L10n.tr("preferences.privacy.rules.hint"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(L10n.tr("preferences.privacy.rules.count", rules.count))
                Text(L10n.tr("preferences.privacy.rules.limit", limit))
                    .foregroundStyle(.secondary)
                Spacer()
                row("privacy.rules.add") {
                    Button {
                        viewModel.startCreatingCustomRedactionRule()
                    } label: {
                        Label(L10n.tr("preferences.privacy.rules.add"), systemImage: "plus")
                    }
                    .controlSize(.small)
                    .disabled(rules.count >= limit)
                }
            }
            .font(.system(size: 11.5))

            row("privacy.rules.list") {
                VStack(alignment: .leading, spacing: 6) {
                    if rules.isEmpty {
                        Text(L10n.tr("preferences.privacy.rules.empty"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(rules) { rule in
                            ruleRow(rule)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func ruleRow(_ rule: CustomRedactionRule) -> some View {
        HStack(spacing: 8) {
            Toggle(rule.name, isOn: Binding(
                get: { rule.isEnabled },
                set: { _ in viewModel.toggleCustomRedactionRule(id: rule.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            VStack(alignment: .leading, spacing: 2) {
                Text(rule.name)
                    .font(.system(size: 12, weight: .medium))
                Text(rule.pattern)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

            if rule.isCaseInsensitive {
                Text(verbatim: "Aa")
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    .help(L10n.tr("preferences.privacy.rules.case_insensitive"))
                    .accessibilityLabel(L10n.tr("preferences.privacy.rules.case_insensitive"))
            }

            Button {
                viewModel.startEditingCustomRedactionRule(rule)
            } label: {
                Label(L10n.tr("common.edit"), systemImage: "pencil")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .help(L10n.tr("common.edit"))
            Button(role: .destructive) {
                viewModel.deleteCustomRedactionRule(id: rule.id)
            } label: {
                Label(L10n.tr("common.delete"), systemImage: "trash")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .help(L10n.tr("common.delete"))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .padding(.vertical, 3)
    }

    private var keywordsCard: some View {
        sectionCard(
            id: "privacy.keywords",
            title: L10n.tr("preferences.privacy.keywords.section.title"),
            focusedID: viewModel.focusedPreferenceID
        ) {
            Text(L10n.tr("preferences.privacy.keywords.hint"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            row("privacy.keywords.editor") {
                TextEditor(text: Binding(
                    get: { keywordDraft },
                    set: {
                        keywordDraft = $0
                        keywordResult = nil
                    }
                ))
                .font(.system(size: 12, design: .monospaced))
                .autocorrectionDisabled()
                .frame(height: 120)
                .overlay(alignment: .topLeading) {
                    if keywordDraft.isEmpty {
                        Text(L10n.tr("preferences.privacy.keywords.placeholder"))
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                    }
                }
                .padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall))
                .overlay(RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall).stroke(.quaternary))
                .accessibilityLabel(L10n.tr("preferences.privacy.keywords.section.title"))
                .onSubmit { applyKeywords() }
            }
            HStack {
                Text(L10n.tr("preferences.privacy.keywords.count", preferences.customSensitiveKeywords.count))
                    .font(.system(size: 11.5))
                Spacer()
                Button(L10n.tr("common.clear"), role: .destructive) {
                    viewModel.clearCustomSensitiveKeywords()
                    keywordDraft = ""
                    keywordResult = nil
                }
                .disabled(keywordDraft.isEmpty && preferences.customSensitiveKeywords.isEmpty)
                row("privacy.keywords.apply") {
                    Button(L10n.tr("preferences.privacy.keywords.apply")) { applyKeywords() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .controlSize(.small)
            if let keywordResult {
                Text(L10n.tr("preferences.privacy.keywords.applied", keywordResult.applied, keywordResult.removed))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Text(L10n.tr(
                "preferences.privacy.keywords.limit",
                PreferencesViewModel.maxCustomSensitiveKeywords,
                PreferencesViewModel.maxCustomKeywordLength
            ))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            Divider().opacity(0.5)
            Label(L10n.tr("preferences.privacy.index_note"), systemImage: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { keywordDraft = preferences.customSensitiveKeywords.joined(separator: "\n") }
        .onChange(of: preferences.customSensitiveKeywords) { _, keywords in
            let text = keywords.joined(separator: "\n")
            guard keywordDraft != text else { return }
            keywordDraft = text
            keywordResult = nil
        }
    }

    private func applyKeywords() {
        keywordResult = viewModel.applyCustomSensitiveKeywords(keywordDraft)
        keywordDraft = preferences.customSensitiveKeywords.joined(separator: "\n")
    }
}

struct CustomRedactionRuleEditorSheet: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CustomRedactionRule
    @State private var sample = ""
    @State private var hits = 0

    init(viewModel: PreferencesViewModel, rule: CustomRedactionRule) {
        self.viewModel = viewModel
        _draft = State(initialValue: rule)
    }

    var body: some View {
        let rules = viewModel.preferences.customRedactionRules
        let editing = rules.contains { $0.id == draft.id }
        let atLimit = !editing && rules.count >= PreferencesViewModel.maxCustomRedactionRules
        let error = draft.patternValidationError
        let pattern = error == nil ? draft.effectivePattern : ""
        VStack(alignment: .leading, spacing: 14) {
            Text(editing ? L10n.tr("preferences.privacy.rules.edit") : L10n.tr("preferences.privacy.rules.add"))
                .font(.system(size: 15, weight: .semibold))
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.tr("preferences.privacy.rules.name"))
                TextField(L10n.tr("preferences.privacy.rules.name"), text: $draft.name)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.tr("preferences.privacy.rules.pattern"))
                TextField(L10n.tr("preferences.privacy.rules.pattern"), text: $draft.pattern)
                    .font(.system(size: 12, design: .monospaced))
                    .autocorrectionDisabled()
                if let error {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if atLimit {
                    Text(L10n.tr("preferences.privacy.rules.limit", PreferencesViewModel.maxCustomRedactionRules))
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            }
            HStack(spacing: 24) {
                Toggle(L10n.tr("preferences.privacy.rules.case_insensitive"), isOn: $draft.isCaseInsensitive)
                Toggle(L10n.tr("preferences.privacy.rules.enabled"), isOn: $draft.isEnabled)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(L10n.tr("preferences.privacy.rules.test_sample"))
                    Spacer()
                    Text(L10n.tr("preferences.privacy.rules.test_hits", hits))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                TextField(L10n.tr("preferences.privacy.rules.test_sample"), text: $sample)
                    .autocorrectionDisabled()
                    .task(id: [pattern, sample]) { [sample] in
                        hits = 0
                        guard !pattern.isEmpty, !sample.isEmpty else { return }
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled else { return }
                        let count = await Task.detached(priority: .userInitiated) {
                            SensitiveEntityScanner.matchTextEntities(
                                in: sample, enabledKinds: [], customRegexPatterns: [pattern], customKeywords: []
                            ).count
                        }.value
                        guard !Task.isCancelled else { return }
                        hits = count
                    }
            }
            Divider()
            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) {
                    viewModel.cancelEditingCustomRedactionRule()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.tr("common.save")) {
                    if viewModel.saveCustomRedactionRule(draft) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(error != nil || atLimit)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 460)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}
