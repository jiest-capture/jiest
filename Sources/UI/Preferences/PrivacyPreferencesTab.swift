import SwiftUI

struct PrivacyPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var keywordDraft = ""
    @State private var lastSyncedKeywords: [String] = []
    @State private var keywordResult: (applied: Int, removed: Int)?

    private var preferences: AppPreferences { viewModel.preferences }

    private func row<Content: View>(_ id: String, @ViewBuilder content: () -> Content) -> some View {
        content().preferenceSearchAnchor(id, isFocused: viewModel.focusedPreferenceID == id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            redactionCard
            vaultStatusCard
            rulesCard
            keywordsCard
        }
        .onDisappear {
            keywordDraft = ""
            lastSyncedKeywords = []
            keywordResult = nil
            viewModel.lockPrivacyVault()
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

            row("privacy.redaction.use_rust_presidio") {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.tr("preferences.redaction.use_rust_presidio"), isOn: Binding(
                        get: { preferences.autoRedactionConfig.useRustPresidioKernel },
                        set: { enabled in viewModel.mutate { $0.autoRedactionConfig.useRustPresidioKernel = enabled } }
                    ))
                    Text(L10n.tr("preferences.redaction.use_rust_presidio_hint"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.5)

            chineseAIOptions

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

            Divider().opacity(0.5)

            HStack(alignment: .center, spacing: 8) {
                Text(L10n.tr("preferences.redaction.opt_in_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L10n.tr("preferences.redaction.action.defaults")) {
                    viewModel.mutate { $0.autoRedactionConfig.enabledKinds = AutoRedactionConfig.defaultEnabledKinds }
                }
                .controlSize(.small)
                Button(L10n.tr("preferences.redaction.action.select_all")) {
                    viewModel.mutate { $0.autoRedactionConfig.enabledKinds = Set(SensitiveEntityKind.ruleKinds) }
                }
                .controlSize(.small)
                Button(L10n.tr("preferences.redaction.action.clear")) {
                    viewModel.mutate { $0.autoRedactionConfig.enabledKinds = [] }
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(SensitiveEntityGroup.allCases.filter { $0 != .chineseAI }, id: \.self) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.displayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 8)], alignment: .leading, spacing: 6) {
                            ForEach(group.kinds, id: \.self) { kind in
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
            }
        }
    }

    private var chineseAIOptions: some View {
        let bundled = Bundle.main.url(forResource: "model", withExtension: "onnx", subdirectory: "HanLP") != nil
        let config = Binding(
            get: { preferences.autoRedactionConfig },
            set: { value in viewModel.mutate { $0.autoRedactionConfig = value } }
        )
        return VStack(alignment: .leading, spacing: 6) {
            row("privacy.redaction.chinese_ai") {
                Toggle(isOn: config.useChineseAI) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(SensitiveEntityGroup.chineseAI.displayName)
                        Text(L10n.tr(bundled ? "preferences.redaction.chinese_ai_hint" : "preferences.redaction.chinese_ai_missing"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                chineseAIOption(.chinesePerson, isOn: config.chineseAIPerson)
                chineseAIOption(.chineseOrganization, isOn: config.chineseAIOrganization)
                chineseAIOption(.chineseAddress, isOn: config.chineseAIAddress)
            }
            .controlSize(.small)
            .padding(.leading, 20)
            .disabled(!preferences.autoRedactionConfig.useChineseAI)
        }
        .toggleStyle(.switch)
        .disabled(!bundled)
    }

    private func chineseAIOption(_ kind: SensitiveEntityKind, isOn: Binding<Bool>) -> some View {
        row("privacy.redaction.\(kind.rawValue)") {
            Toggle(isOn: isOn) {
                Text(kind.displayName).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var vaultStatusCard: some View {
        sectionCard(
            id: "privacy.vault",
            title: L10n.tr("preferences.privacy.vault.section.title"),
            focusedID: viewModel.focusedPreferenceID
        ) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: vaultStatusIcon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(vaultStatusColor)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(vaultStatusTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(vaultStatusSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if viewModel.isPrivacyVaultBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    switch viewModel.privacyVaultEditorState {
                    case .unlocked:
                        Button {
                            keywordDraft = ""
                            lastSyncedKeywords = []
                            keywordResult = nil
                            viewModel.lockPrivacyVault()
                        } label: {
                            Label(L10n.tr("preferences.privacy.vault.lock_now"), systemImage: "lock.fill")
                        }
                        .controlSize(.small)
                    case .locked, .error:
                        Button {
                            Task { await viewModel.unlockPrivacyVaultForViewing() }
                        } label: {
                            Label(L10n.tr("preferences.privacy.vault.unlock_button"), systemImage: "touchid")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    case .empty, .authenticating:
                        EmptyView()
                    }
                }
            }

            if let backend = viewModel.activeVaultBackend {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(backend.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage = viewModel.privacyVaultErrorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if case .error(let vaultError) = viewModel.privacyVaultEditorState,
               vaultError.isRecoverableByReset {
                Divider().opacity(0.5)
                if viewModel.isConfirmingVaultReset {
                    HStack(spacing: 8) {
                        Text(L10n.tr("preferences.privacy.vault.reset_confirm_hint"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.tr("common.cancel")) {
                            viewModel.isConfirmingVaultReset = false
                        }
                        .controlSize(.small)
                        Button(L10n.tr("preferences.privacy.vault.reset_confirm_action"), role: .destructive) {
                            Task {
                                if await viewModel.resetUnreadablePrivacyVault() {
                                    keywordDraft = ""
                                    keywordResult = nil
                                }
                            }
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isPrivacyVaultBusy)
                    }
                } else {
                    HStack {
                        Text(L10n.tr("preferences.privacy.vault.reset_hint"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.tr("preferences.privacy.vault.reset_button"), role: .destructive) {
                            viewModel.isConfirmingVaultReset = true
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var vaultStatusIcon: String {
        switch viewModel.privacyVaultEditorState {
        case .unlocked: return "lock.open.fill"
        case .empty: return "lock.shield"
        case .locked, .authenticating: return "lock.shield.fill"
        case .error: return "exclamationmark.shield.fill"
        }
    }

    private var vaultStatusColor: Color {
        switch viewModel.privacyVaultEditorState {
        case .unlocked: return .green
        case .empty: return .accentColor
        case .locked, .authenticating: return .orange
        case .error: return .red
        }
    }

    private var vaultStatusTitle: String {
        switch viewModel.privacyVaultEditorState {
        case .unlocked:
            return L10n.tr("preferences.privacy.vault.status.unlocked_title")
        case .empty:
            return L10n.tr("preferences.privacy.vault.status.empty_title")
        case .locked:
            return L10n.tr("preferences.privacy.vault.status.locked_title")
        case .authenticating:
            return L10n.tr("preferences.privacy.vault.status.authenticating_title")
        case .error:
            return L10n.tr("preferences.privacy.vault.status.error_title")
        }
    }

    private var vaultStatusSubtitle: String {
        switch viewModel.privacyVaultEditorState {
        case .unlocked:
            return L10n.tr("preferences.privacy.vault.status.unlocked_subtitle")
        case .empty:
            return L10n.tr("preferences.privacy.vault.status.empty_subtitle")
        case .locked:
            return L10n.tr("preferences.privacy.vault.status.locked_subtitle")
        case .authenticating:
            return L10n.tr("preferences.privacy.vault.status.authenticating_subtitle")
        case .error:
            return L10n.tr("preferences.privacy.vault.status.error_subtitle")
        }
    }

    private var rulesCard: some View {
        let rules = viewModel.unlockedCustomRedactionRules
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
                if viewModel.canEditPrivacyVault {
                    Text(L10n.tr("preferences.privacy.rules.count", rules.count))
                } else {
                    Text(L10n.tr("preferences.privacy.vault.locked_badge"))
                        .foregroundStyle(.secondary)
                }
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
                    .disabled(!viewModel.canEditPrivacyVault || viewModel.isPrivacyVaultBusy || rules.count >= limit)
                }
            }
            .font(.system(size: 11.5))

            row("privacy.rules.list") {
                VStack(alignment: .leading, spacing: 6) {
                    if !viewModel.canEditPrivacyVault {
                        lockedPlaceholderView(message: L10n.tr("preferences.privacy.vault.locked_rules_placeholder"))
                    } else if rules.isEmpty {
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
                set: { _ in
                    Task { await viewModel.toggleCustomRedactionRule(id: rule.id) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(viewModel.isPrivacyVaultBusy)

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
            .disabled(viewModel.isPrivacyVaultBusy)

            Button(role: .destructive) {
                Task { await viewModel.deleteCustomRedactionRule(id: rule.id) }
            } label: {
                Label(L10n.tr("common.delete"), systemImage: "trash")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .help(L10n.tr("common.delete"))
            .disabled(viewModel.isPrivacyVaultBusy)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .padding(.vertical, 3)
    }

    private var keywordsCard: some View {
        let keywords = viewModel.unlockedCustomSensitiveKeywords
        return sectionCard(
            id: "privacy.keywords",
            title: L10n.tr("preferences.privacy.keywords.section.title"),
            focusedID: viewModel.focusedPreferenceID
        ) {
            Text(L10n.tr("preferences.privacy.keywords.hint"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            row("privacy.keywords.editor") {
                if viewModel.canEditPrivacyVault {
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
                    .disabled(viewModel.isPrivacyVaultBusy)
                } else {
                    lockedPlaceholderView(message: L10n.tr("preferences.privacy.vault.locked_keywords_placeholder"))
                }
            }
            HStack {
                if viewModel.canEditPrivacyVault {
                    Text(L10n.tr("preferences.privacy.keywords.count", keywords.count))
                        .font(.system(size: 11.5))
                } else {
                    Text(L10n.tr("preferences.privacy.vault.locked_badge"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.tr("common.clear"), role: .destructive) {
                    Task {
                        if await viewModel.clearCustomSensitiveKeywords() {
                            keywordDraft = ""
                            keywordResult = nil
                        }
                    }
                }
                .disabled(!viewModel.canEditPrivacyVault || viewModel.isPrivacyVaultBusy || (keywordDraft.isEmpty && keywords.isEmpty))
                row("privacy.keywords.apply") {
                    Button(L10n.tr("preferences.privacy.keywords.apply")) { applyKeywords() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!viewModel.canEditPrivacyVault || viewModel.isPrivacyVaultBusy)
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
        .onAppear {
            syncKeywordDraftFromVault(force: true)
        }
        .onChange(of: viewModel.privacyVaultEditorState) { previous, _ in
            let wasUnlocked: Bool = if case .unlocked = previous { true } else { false }
            syncKeywordDraftFromVault(force: !wasUnlocked)
        }
    }

    private func lockedPlaceholderView(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                Task { await viewModel.unlockPrivacyVaultForViewing() }
            } label: {
                Label(L10n.tr("preferences.privacy.vault.unlock_button"), systemImage: "touchid")
            }
            .controlSize(.small)
            .disabled(viewModel.isPrivacyVaultBusy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall))
        .overlay(RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall).stroke(.quaternary))
    }

    private func syncKeywordDraftFromVault(force: Bool = false) {
        switch viewModel.privacyVaultEditorState {
        case .unlocked(let payload, _):
            if force || payload.customSensitiveKeywords != lastSyncedKeywords {
                lastSyncedKeywords = payload.customSensitiveKeywords
                let text = payload.customSensitiveKeywords.joined(separator: "\n")
                if keywordDraft != text {
                    keywordDraft = text
                    keywordResult = nil
                }
            }
        case .empty:
            if force || !lastSyncedKeywords.isEmpty {
                lastSyncedKeywords = []
                keywordDraft = ""
                keywordResult = nil
            }
        case .locked, .authenticating, .error:
            lastSyncedKeywords = []
            keywordDraft = ""
            keywordResult = nil
        }
    }

    private func applyKeywords() {
        Task {
            if let result = await viewModel.applyCustomSensitiveKeywords(keywordDraft) {
                keywordResult = result
                keywordDraft = viewModel.unlockedCustomSensitiveKeywords.joined(separator: "\n")
            }
        }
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
        let rules = viewModel.unlockedCustomRedactionRules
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
            if let authError = viewModel.ruleEditorErrorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(authError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            HStack {
                if viewModel.isPrivacyVaultBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button(L10n.tr("common.cancel")) {
                    viewModel.cancelEditingCustomRedactionRule()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(viewModel.isPrivacyVaultBusy)
                Button(L10n.tr("common.save")) {
                    Task {
                        if await viewModel.saveCustomRedactionRule(draft) {
                            dismiss()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(error != nil || atLimit || viewModel.isPrivacyVaultBusy)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 460)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}
