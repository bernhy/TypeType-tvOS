import Foundation
import SwiftUI

/// Settings use Android's two-panel TV navigation: a focused group rail on
/// the left and large, comfortably selectable controls on the right.
/// Device options stay on Apple TV; content flags write to TypeType Server.
struct PreferencesView: View {
    let api: TypeTypeAPI
    let onDisconnect: () -> Void
    let focusRequest: Int
    let autoPresentAddAccount: Bool
    var onAccountChanged: () -> Void = {}
    var onBackToMenu: () -> Void = {}
    var onGroupChanged: (TVSettingsGroup) -> Void = { _ in }
    var onAddAccountDismissed: () -> Void = {}

    @ObservedObject private var hardware = TVHardwareDiagnostics.shared
    @AppStorage("typetype.uiLanguage") private var uiLanguage = TVLanguages.followSystem
    @AppStorage(SabrDecoderMode.key) private var decoderMode = SabrDecoderMode.current.rawValue
    @AppStorage(SabrPlaybackPreferences.heightKey) private var maxHeight = SabrPlaybackPreferences.account
    @AppStorage(SabrPlaybackPreferences.useAccountQualityKey) private var useAccountQuality = false
    @AppStorage("typetype.skipSeconds") private var skipSeconds = 10
    @AppStorage(TVPlayerHUDPreferences.durationKey) private var hudSeconds = TVPlayerHUDPreferences.defaultSeconds
    @AppStorage(TVPlayerHUDPreferences.diagnosticsKey) private var hudShowDiagnostics = TVPlayerHUDPreferences.defaultDiagnostics
    @AppStorage("typetype.remoteQueueEnabled") private var remoteQueueEnabled = false
    @AppStorage(TVPlayerNoticePolicy.settingsKey) private var playerNoticeSeconds = TVPlayerNoticePolicy.defaultSeconds
    @AppStorage("typetype.bufferForwardSeconds") private var bufferForwardSeconds = SabrBufferSettings.defaultForwardSeconds
    @AppStorage("typetype.bufferBackSeconds") private var bufferBackSeconds = SabrBufferSettings.defaultBackSeconds
    @AppStorage("typetype.bufferCacheMiB") private var bufferCacheMiB = SabrBufferSettings.defaultCacheMiB
    @AppStorage("typetype.navigationAnimations") private var navigationAnimations = true
    @AppStorage("typetype.thumbnailCacheMiB") private var thumbnailCacheMiB = 128

    @State private var group: TVSettingsGroup
    @FocusState private var focusedGroup: TVSettingsGroup?
    @FocusState private var focusedControl: String?
    @State private var remote: TVServerSettings?
    @ObservedObject private var contentPreferences = TVContentPreferences.shared
    @State private var remoteLoading = false
    @State private var remoteSaving = false
    @State private var pendingWatchedThreshold: Int?
    @State private var lastFocusedControl: [TVSettingsGroup: String] = [:]
    @State private var remoteError: String?
    @State private var instanceInfo: InstanceInfo?
    @State private var componentVersions: [TVVersionComponent: TVComponentVersion]?
    @State private var instanceLoading = false
    @State private var instanceError: String?
    @State private var confirmCertificateRemoval = false
    @State private var confirmLogout = false
    @State private var showAddAccountSheet = false
    @State private var showDeleteAccountSheet = false
    @State private var accountIdentity: TVAccountIdentity?
    @State private var savedAccounts: [TVSavedAccount] = []
    // Local privacy opt-ins for the displayed household profiles. Only this
    // Settings view observes their values; Home tiles remain unchanged.
    @State private var topShelfAllowed: [String: Bool] = [:]
    @State private var pendingProfileRemoval: TVSavedAccount?
    @State private var confirmProfileRemoval = false
    @State private var accountLoading = false
    @State private var accountError: String?
    @State private var status = ""


    init(api: TypeTypeAPI, onDisconnect: @escaping () -> Void,
         initialGroup: TVSettingsGroup = .content,
         focusRequest: Int = 0,
         autoPresentAddAccount: Bool = false,
         onAccountChanged: @escaping () -> Void = {},
         onBackToMenu: @escaping () -> Void = {},
         onGroupChanged: @escaping (TVSettingsGroup) -> Void = { _ in },
         onAddAccountDismissed: @escaping () -> Void = {}) {
        self.api = api
        self.onDisconnect = onDisconnect
        self.focusRequest = focusRequest
        self.autoPresentAddAccount = autoPresentAddAccount
        self.onAccountChanged = onAccountChanged
        self.onBackToMenu = onBackToMenu
        self.onGroupChanged = onGroupChanged
        self.onAddAccountDismissed = onAddAccountDismissed
        _group = State(initialValue: initialGroup)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 23) {
            groupRail
                .frame(width: 234)
                // The selected category is the native re-entry target
                // when leaving a control column or the global navigation.
                .environment(\.isFocusEffectEnabled, false)
                .focusEffectDisabled(true)
                .clipped()
                .focusSection()
                .defaultFocus($focusedGroup, group, priority: .userInitiated)

            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("nav.settings")
                        .font(.system(size: 48, weight: .bold))
                    Text(TVL10n.value(group.titleKey).uppercased())
                        .tracking(1.8)
                        .font(.subheadline.bold())
                        .foregroundStyle(TTTheme.accent)
                    Text(TVL10n.value(group.subtitleKey))
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                }
                .padding(.leading, 10)
                #if DEBUG
                .overlay(alignment: .topLeading) {
                    if api.origin.host == "preview.invalid",
                       group == .device || group == .content || group == .sponsor {
                        // Keep the focus probe outside the scroll view. Native
                        // picker highlights may not expose XCUIElement.hasFocus.
                        Text(focusedControl ?? "none")
                            .font(.system(size: 1))
                            .foregroundStyle(.clear)
                            .accessibilityIdentifier(group.rawValue + "-focus-state")
                    }
                }
                #endif

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 24) {
                        groupContent
                    }
                    // Also covers controls outside cards, e.g. Reset.
                    .font(TVSettingsTypography.option)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 95)
                }
                .scrollIndicators(.hidden)
                .focusSection()
                .defaultFocus(
                    $focusedControl, preferredControl(for: group),
                    priority: .userInitiated
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 28)
        .padding(.top, 38)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TTTheme.ink)
        // The global rail owns focus exclusively while this is a preview.
        // In particular its Right command must not also let tvOS select a
        // different Settings row by geometry during the rail width animation.
        .disabled(focusRequest < 0)
        .onAppear {
            if focusRequest >= 0 { focusedGroup = group }
            if autoPresentAddAccount && group == .account {
                showAddAccountSheet = true
            }
        }
        .onChange(of: focusRequest) { _, request in
            focusedControl = nil
            focusedGroup = request >= 0 ? group : nil
        }
        .task(id: focusRequest >= 0 ? group : nil) {
            // Merely passing Settings in the global rail no longer fetches
            // account settings now that Content is the default category.
            guard focusRequest >= 0 else { return }
            if group == .device && remote == nil && !api.isGuestSession {
                // Share the account-scoped request with the content screens.
                await contentPreferences.ensureLoaded(api: api)
            }
            if group == .content && remote == nil { await refreshRemote() }
            if group == .instance && componentVersions == nil { await refreshInstance() }
            if group == .account { await refreshAccountIdentity() }
        }
        .onChange(of: focusedGroup) { _, next in
            guard focusRequest >= 0 else { return }
            if let next, next != group { group = next }
        }
        .onChange(of: focusedControl) { _, next in
            guard let next, lastFocusedControl[group] != next else { return }
            lastFocusedControl[group] = next
        }
        .onChange(of: group) { _, next in
            onGroupChanged(next)
        }
        .onExitCommand {
            // Back climbs one level at a time:
            // controls -> selected Settings group -> global Settings icon.
            // The global sidebar then handles Settings -> Home -> no-op.
            if focusedGroup == nil {
                focusedGroup = group
            } else {
                onBackToMenu()
            }
        }
        .sheet(isPresented: $showAddAccountSheet,
               onDismiss: onAddAccountDismissed) {
            TVAddAccountSheet(api: api) {
                // The add-account sheet persists the new profile before
                // switching the active TypeType session.
                savedAccounts = TypeTypeCredentials.shared.savedAccounts(for: api.origin)
                refreshTopShelfChoices()
                showAddAccountSheet = false
                onAccountChanged()
            }
        }
        .sheet(isPresented: $showDeleteAccountSheet) {
            TVDeleteAccountSheet(api: api, onDeleted: accountDeleted)
        }
        .confirmationDialog(
            TVL10n.value("settings.logoutConfirm"),
            isPresented: $confirmLogout
        ) {
            Button("settings.logout", role: .destructive) {
                logOut()
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("settings.logoutHelp")
        }
        .confirmationDialog(
            TVL10n.value("settings.removeProfileTitle"),
            isPresented: $confirmProfileRemoval
        ) {
            Button("settings.removeProfile", role: .destructive) {
                removePendingProfile()
            }
            Button("common.cancel", role: .cancel) {
                pendingProfileRemoval = nil
            }
        } message: {
            Text(TVL10n.formatted(
                "settings.removeProfileHelp", pendingProfileRemoval?.label ?? ""
            ))
        }
        .confirmationDialog(
            TVL10n.value("settings.certForgetTitle"),
            isPresented: $confirmCertificateRemoval
        ) {
            Button(TVL10n.value("settings.certForget"), role: .destructive) {
                TVServerTrust.shared.revoke(for: api.origin)
                status = TVL10n.value("settings.certForgotten")
            }
            Button(TVL10n.value("common.cancel"), role: .cancel) {}
        } message: {
            Text("settings.certForgetHelp")
        }
    }

    private var groupRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("nav.settings")
                .font(.subheadline.bold())
                .tracking(2.6)
                .foregroundStyle(TTTheme.accent)
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
            ForEach(TVSettingsGroup.allCases) { item in
                Button {
                    enterGroup(item)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 21))
                            .frame(width: 27)
                        Text(TVL10n.value(item.titleKey))
                            .font(.system(size: 18, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if item == group {
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .modifier(TVRailRowHighlight(
                        focused: focusedGroup == item,
                        selected: group == item
                    ))
                }
                .buttonStyle(TVRailButtonStyle())
                .focusEffectDisabled(true)
                .focused($focusedGroup, equals: item)
                // The global sidebar is intentionally disabled until it is
                // revealed. Only this cross-rail handoff needs an explicit
                // remote command; all focus within Settings stays native.
                .onMoveCommand { direction in
                    // Boundary between focus regions only. Within either
                    // region, tvOS owns directional navigation.
                    if direction == .left {
                        onBackToMenu()
                    } else if direction == .right {
                        enterGroup(item)
                    }
                }
                .accessibilityIdentifier("settings-group-\(item.rawValue)")
                .accessibilityLabel(TVL10n.value(item.titleKey))
                .accessibilityAddTraits(item == group ? .isSelected : [])
            }
            Spacer(minLength: 20)
        }
    }

    // Specialised Blocked and Account subpanels retain their boundary action;
    // the main Settings navigation does not call this during movement.
    @MainActor
    private func returnFocusToGroup() {
        focusedGroup = group
    }

    private func preferredControl(for item: TVSettingsGroup) -> String {
        let fallback = firstTarget(for: item)
        guard let remembered = lastFocusedControl[item] else { return fallback }
        if item == .content,
           (remote == nil || remembered == "content.retry") {
            return fallback
        }
        if item == .account {
            // Enter from the group rail on the per-profile remove action,
            // never on the Top Shelf switch to its left. Native Up/Down
            // still traverses the rows; Left visits the opt-in switch.
            return fallback
        }
        return remembered
    }

    @MainActor
    private func firstTarget(for item: TVSettingsGroup) -> String {
        switch item {
        case .sponsor: return "sponsor.refresh"
        case .content:
            return remote == nil ? "content.retry" :
                "content." + TVServerToggle.allCases[0].rawValue
        case .blocked: return "blocked.refresh"
        case .device: return "device.skip"
        case .language: return "control.language"
        case .account:
            return savedAccounts.first.map { "account.remove." + $0.id } ?? "account.add"
        case .instance: return "instance.refresh"
        case .about: return "about.name"
        }
    }

    @MainActor
    private func enterGroup(_ item: TVSettingsGroup) {
        group = item
        // Select explicitly transfers focus. Right additionally benefits
        // from the native default-focus preference on the content section.
        // No deferred second focus movement after UIKit resolves the remote.
        focusedControl = preferredControl(for: item)
    }

    @ViewBuilder
    private var groupContent: some View {
        switch group {
        case .sponsor:
            TVSponsorBlockSettingsView(api: api, focus: $focusedControl)
        case .content: contentPanel
        case .blocked:
            TVBlockedSettingsView(api: api, focus: $focusedControl,
                                  onMoveLeft: returnFocusToGroup)
        case .device: devicePanel
        case .language: languagePanel
        case .account: accountPanel
        case .instance: instancePanel
        case .about: aboutPanel
        }
    }

    private var resolutionSelection: Binding<Int> {
        Binding(get: {
            SabrPlaybackPreferences.resolutionChoice(height: maxHeight, useAccount: useAccountQuality)
        }, set: { choice in
            maxHeight = choice
            useAccountQuality = false
        })
    }

    private var accountStartLabel: String {
        guard !api.isGuestSession,
              let settings = contentPreferences.cachedSettings(api: api) ?? remote else { return "–" }
        let quality = (settings.defaultQuality ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return quality.isEmpty || quality.lowercased() == "auto"
            ? TVL10n.value("settings.decoderAuto") : quality
    }

    private var videoQualityCard: some View {
        TVSettingsCard("settings.videoQuality") {
            TVSettingsMenuRow(
                "settings.decoderMode", selection: $decoderMode,
                focus: $focusedControl, focusTarget: "device.software"
            ) {
                Text("settings.decoderAuto").tag(SabrDecoderMode.automatic.rawValue)
                Text("settings.decoderHardware").tag(SabrDecoderMode.hardware.rawValue)
                Text("settings.decoderExperimental").tag(SabrDecoderMode.experimental.rawValue)
            }
            Text("settings.softwareWarning")
                .font(TVSettingsTypography.description).foregroundStyle(TTTheme.muted)
            TVSettingsMenuRow(
                "settings.maxResolution", selection: resolutionSelection,
                focus: $focusedControl, focusTarget: "device.resolution"
            ) {
                Text(verbatim: String(format: TVL10n.value("settings.displayResolution"),
                    TVHardwareDiagnostics.maximumDisplayHeight.map { "\($0)p" } ?? "–"))
                    .tag(SabrPlaybackPreferences.display)
                Text(verbatim: String(format: TVL10n.value("settings.accountStartQuality"), accountStartLabel))
                    .tag(SabrPlaybackPreferences.account)
                Text("4K").tag(2160)
                Text("1440p").tag(1440)
                Text("1080p").tag(1080)
                Text("720p").tag(720)
                Text("480p").tag(480)
            }
            TVSettingsHelpText("settings.maxResolutionHelp")
        }
    }

    private var contentPanel: some View {
        VStack(spacing: 24) {
            TVSettingsCard("settings.contentControls", summary: "settings.remoteSynced") {
                if focusRequest < 0 && remote == nil {
                    // A non-interactive preview has no account result yet.
                    EmptyView()
                } else if remoteLoading && remote == nil {
                    ProgressView("settings.remoteLoading")
                        .font(TVSettingsTypography.description)
                        .padding(18)
                } else if let remote {
                    ForEach(TVServerToggle.allCases.filter { field in
                        (field != .aiLabeledVideos || instanceInfo?.aiLabels?.enabled == true) &&
                        (field != .musicOnHome || remote.hideMusicOnHome != nil)
                    }) { field in
                        TVSettingsSwitchRow(
                            LocalizedStringKey(field.titleKey),
                            isOn: Binding(
                                get: { self.remote?.enabled(field) ?? remote.enabled(field) },
                                set: { setRemote(field, enabled: $0) }
                            ),
                            focus: $focusedControl, focusID: "content." + field.rawValue
                        )
                        Text(TVL10n.value(field.detailKey))
                            .font(TVSettingsTypography.description)
                            .foregroundStyle(TTTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                            .accessibilityIdentifier("settings-description-" + field.rawValue)
                        // Disabling a focused tvOS button during a network write
                        // makes the focus engine jump to an unrelated rail.
                        // setRemote itself serializes requests and ignores
                        // input while saving, without destroying focus.
                    }
                    TVSettingsMenuRow(
                        "settings.watchedThreshold",
                        selection: Binding(
                            get: {
                                pendingWatchedThreshold ??
                                    self.remote?.effectiveWatchedThresholdPercent ??
                                    remote.effectiveWatchedThresholdPercent
                            },
                            set: { setWatchedThreshold($0) }
                        ),
                        focus: $focusedControl, focusTarget: "content.watchedThreshold"
                    ) {
                        Text("settings.watchedLastMinute").tag(0)
                        ForEach(50...100, id: \.self) { value in
                            Text("\(value) %").tag(value)
                        }
                    }
                    Text("settings.watchedThresholdHelp")
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                    // Keep Refresh on the Pickers' trailing focus axis, so
                    // Down reaches it natively even after an offscreen scroll.
                    HStack {
                        Spacer(minLength: 0)
                        Button("common.refresh") { Task { await refreshRemote() } }
                            .buttonStyle(.bordered)
                            .focused($focusedControl, equals: "content.refresh")
                            .accessibilityIdentifier("settings-content-refresh")
                            // Saving never inserts a new row into the stack:
                            // preserve all control positions and scroll offset.
                            .overlay(alignment: .leading) {
                                if remoteSaving {
                                    ProgressView()
                                        .offset(x: -34)
                                        .allowsHitTesting(false)
                                        .accessibilityLabel("settings.remoteSaving")
                                }
                            }
                    }
                    if remoteLoading {
                        ProgressView("settings.remoteLoading")
                            .font(TVSettingsTypography.description)
                    }
                } else {
                    Text(remoteError ?? TVL10n.value("settings.remoteLoginHelp"))
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                    Button("common.retry") { Task { await refreshRemote() } }
                        .buttonStyle(.bordered)
                        .focused($focusedControl, equals: "content.retry")
                }
                if let remoteError, remote != nil {
                    Text(remoteError)
                        .font(TVSettingsTypography.description).foregroundStyle(.orange)
                }
            }
            if let remote {
                TVSettingsCard("settings.deArrow.title", summary: "settings.deArrow.help",
                               headerImage: "DeArrowLogo") {
                    TVSettingsSwitchRow(
                        "settings.deArrow.enabled",
                        isOn: Binding(
                            get: { self.remote?.deArrowEnabled ?? remote.deArrowEnabled ?? false },
                            set: { enabled in
                                saveDeArrow(
                                    "deArrowEnabled", value: .boolean(enabled)
                                ) { $0.deArrowEnabled = enabled }
                            }
                        ),
                        focus: $focusedControl, focusID: "content.deArrow.enabled"
                    )
                    // Only the master switch remains focusable when DeArrow
                    // is off. Native disabled state dims the subordinate rows.
                    let deArrowOn = self.remote?.deArrowEnabled ??
                        remote.deArrowEnabled ?? false
                    TVSettingsMenuRow(
                        "settings.deArrow.titleMode",
                        selection: Binding(
                            get: { self.remote?.deArrowTitleMode ?? remote.deArrowTitleMode ?? "dearrow" },
                            set: { mode in
                                saveDeArrow("deArrowTitleMode", value: .text(mode)) {
                                    $0.deArrowTitleMode = mode
                                }
                            }
                        ),
                        focus: $focusedControl, focusTarget: "content.deArrow.title",
                        enabled: deArrowOn
                    ) {
                        Text("settings.deArrow.modeOriginal").tag("original")
                        Text("settings.deArrow.modeTitle").tag("dearrow")
                    }
                    TVSettingsHelpText("settings.deArrow.titleModeHelp")
                    TVSettingsMenuRow(
                        "settings.deArrow.thumbnailMode",
                        selection: Binding(
                            get: { self.remote?.deArrowThumbnailMode ??
                                remote.deArrowThumbnailMode ?? "dearrow_or_random" },
                            set: { mode in
                                saveDeArrow("deArrowThumbnailMode", value: .text(mode)) {
                                    $0.deArrowThumbnailMode = mode
                                }
                            }
                        ),
                        focus: $focusedControl, focusTarget: "content.deArrow.thumbnail",
                        enabled: deArrowOn
                    ) {
                        Text("settings.deArrow.modeOriginal").tag("original")
                        Text("settings.deArrow.modeThumbnail").tag("dearrow")
                        Text("settings.deArrow.modeRandom").tag("random")
                        Text("settings.deArrow.modeThumbnailOrRandom").tag("dearrow_or_random")
                    }
                    TVSettingsHelpText("settings.deArrow.thumbnailModeHelp")
                    TVSettingsMenuRow(
                        "settings.deArrow.trustMode",
                        selection: Binding(
                            get: { self.remote?.deArrowTrustMode ?? remote.deArrowTrustMode ?? "accepted" },
                            set: { mode in
                                saveDeArrow("deArrowTrustMode", value: .text(mode)) {
                                    $0.deArrowTrustMode = mode
                                }
                            }
                        ),
                        focus: $focusedControl, focusTarget: "content.deArrow.trust",
                        enabled: deArrowOn
                    ) {
                        Text("settings.deArrow.trustAccepted").tag("accepted")
                        Text("settings.deArrow.trustLocked").tag("locked")
                    }
                    TVSettingsHelpText("settings.deArrow.trustModeHelp")
                    Text("settings.deArrow.fallback")
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            TVSettingsCard("settings.contentVisibilityNote") {
                // A native read-only focus target below DeArrow remains
                // reachable even when all of its subordinate pickers are off.
                TVSettingsReadableText(
                    key: "settings.contentVisibilityNoteHelp",
                    focus: $focusedControl, focusTarget: "content.visibilityNote"
                )
            }
        }
    }

    private var devicePanel: some View {
        VStack(spacing: 24) {
            TVSettingsCard("settings.remote", summary: "settings.remoteHelp") {
                TVSettingsMenuRow(
                    "settings.skipLength", selection: $skipSeconds,
                    focus: $focusedControl, focusTarget: "device.skip"
                ) {
                    ForEach(TVPlayerHUDPreferences.skipChoices, id: \.self) { seconds in
                        Text(TVL10n.formatted("common.seconds", seconds)).tag(seconds)
                    }
                }
            }
            TVSettingsCard("settings.remoteQueueTitle", summary: "settings.remoteQueueHelp") {
                TVSettingsSwitchRow("settings.remoteQueueEnabled", isOn: $remoteQueueEnabled,
                    focus: $focusedControl, focusID: "device.remoteQueue")
            }
            TVSettingsCard("settings.hudTitle", summary: "settings.hudHelp") {
                TVSettingsMenuRow(
                    "settings.hudDuration", selection: $hudSeconds,
                    focus: $focusedControl, focusTarget: "device.hudDuration"
                ) {
                    ForEach(TVPlayerHUDPreferences.choices, id: \.self) { seconds in
                        Text(TVL10n.formatted("common.seconds", seconds)).tag(seconds)
                    }
                }
                TVSettingsSwitchRow(
                    "settings.hudDiagnostics", isOn: $hudShowDiagnostics,
                    focus: $focusedControl, focusID: "device.hudDiagnostics"
                )
                TVSettingsHelpText("settings.hudDiagnosticsHelp")
                TVSettingsMenuRow(
                    "settings.playerNoticeDuration",
                    selection: $playerNoticeSeconds,
                    focus: $focusedControl,
                    focusTarget: "device.playerNoticeSeconds"
                ) {
                    ForEach(TVPlayerNoticePolicy.availableChoices(for: playerNoticeSeconds), id: \.self) { seconds in
                        Text(TVL10n.formatted("common.seconds", seconds))
                            .tag(seconds)
                    }
                }
                TVSettingsHelpText("settings.playerNoticeHelp")
            }
            TVSettingsCard("settings.buffer", summary: "settings.bufferHelp") {
                TVSettingsMenuRow(
                    "settings.forwardBuffer", selection: $bufferForwardSeconds,
                    focus: $focusedControl, focusTarget: "device.forward"
                ) {
                    ForEach(SabrBufferSettings.durationChoices, id: \.self) { seconds in
                        Text(TVL10n.formatted("common.seconds", seconds)).tag(seconds)
                    }
                }
                TVSettingsMenuRow(
                    "settings.backwardBuffer", selection: $bufferBackSeconds,
                    focus: $focusedControl, focusTarget: "device.backward"
                ) {
                    ForEach(SabrBufferSettings.durationChoices, id: \.self) { seconds in
                        Text(TVL10n.formatted("common.seconds", seconds)).tag(seconds)
                    }
                }
                TVSettingsMenuRow(
                    "settings.maxCache", selection: $bufferCacheMiB,
                    focus: $focusedControl, focusTarget: "device.maxCache"
                ) {
                    ForEach([256, 512, 1024], id: \.self) { amount in
                        Text("\(amount) MiB").tag(amount)
                    }
                }
                Text("settings.bufferWarning")
                    .font(TVSettingsTypography.description).foregroundStyle(TTTheme.muted)
            }
            TVSettingsCard("settings.performanceControls") {
                TVSettingsSwitchRow(
                    "settings.navigationAnimations", isOn: $navigationAnimations,
                    focus: $focusedControl, focusID: "device.animations"
                )
                Text("settings.navigationAnimationsHelp")
                    .font(TVSettingsTypography.description).foregroundStyle(TTTheme.muted)
                TVSettingsMenuRow(
                    "settings.imageCacheSize", selection: $thumbnailCacheMiB,
                    focus: $focusedControl, focusTarget: "device.imageCache"
                ) {
                    ForEach([32, 64, 128, 256], id: \.self) { count in
                        Text("\(count) MiB").tag(count)
                    }
                }
                Text("settings.imageCacheHelp")
                    .font(TVSettingsTypography.description).foregroundStyle(TTTheme.muted)
            }
            TVSettingsCard("settings.hardware", summary: "settings.hardwareHelp") {
                TVSettingsInfoRow(title: "settings.hardwareModel",
                                  value: hardware.deviceName)
                TVSettingsInfoRow(title: "settings.hardwareIdentifier",
                                  value: hardware.deviceIdentifier)
                TVSettingsInfoRow(title: "settings.hardwareSystem",
                                  value: hardware.systemVersion)
                TVSettingsInfoRow(title: "settings.hardwareMemory",
                                  value: "\(hardware.totalMemoryMiB) MiB")
                TVSettingsInfoRow(title: "settings.hardwareOutput",
                                  value: hardware.outputSize)
                Divider()
                Text("settings.hardwareCodecProbe")
                    .font(TVSettingsTypography.option.weight(.semibold))
                ForEach(hardware.probes) { result in
                    HStack {
                        Text(result.name)
                        Spacer()
                        Label(
                            TVL10n.value(
                                result.hardwareAvailable ?
                                    "settings.hardwareYes" : "settings.hardwareNo"
                            ),
                            systemImage: result.hardwareAvailable ?
                                "checkmark.circle" : "minus.circle"
                        )
                        .foregroundStyle(result.hardwareAvailable ? .green : .orange)
                    }
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                    .focusable(true)
                    .focusEffectDisabled(true)
                }
                TVSettingsReadableText(key: "settings.hardwareProbeNote")
                Button("settings.hardwareRefresh") {
                    hardware.refresh()
                }
                .buttonStyle(.bordered)
            }
            TVSettingsCard("settings.hardwareLastDecoder") {
                if let attempt = hardware.lastAttempt {
                    TVSettingsInfoRow(
                        title: "settings.hardwareStreamCodec",
                        value: "\(attempt.codec) · \(attempt.resolution)"
                    )
                    TVSettingsInfoRow(
                        title: "settings.hardwareSessionStatus",
                        value: "AVSampleBufferVideoRenderer"
                    )
                    // Hardware acceleration and actual frame presentation
                    // cannot be proven using public native-renderer APIs.
                    TVSettingsInfoRow(
                        title: "settings.hardwareActiveHardware",
                        value: TVL10n.value("settings.hardwareUnknown")
                    )
                    TVSettingsInfoRow(
                        title: "settings.hardwareFrame",
                        value: TVL10n.value("settings.hardwareUnknown")
                    )
                } else {
                    Text("settings.hardwareNoStream")
                        .font(TVSettingsTypography.description).foregroundStyle(TTTheme.muted)
                }
                TVSettingsReadableText(key: "settings.hardwareStreamNote")
            }
            videoQualityCard
            VStack(alignment: .trailing, spacing: 16) {
                TVSettingsHelpText("settings.resetHelp")
                Button("settings.reset") {
                    decoderMode = SabrDecoderMode.automatic.rawValue
                    maxHeight = SabrPlaybackPreferences.account
                    useAccountQuality = false
                    skipSeconds = 10
                    hudSeconds = TVPlayerHUDPreferences.defaultSeconds
                    hudShowDiagnostics = TVPlayerHUDPreferences.defaultDiagnostics
                    playerNoticeSeconds = TVPlayerNoticePolicy.defaultSeconds
                    bufferForwardSeconds = SabrBufferSettings.defaultForwardSeconds
                    bufferBackSeconds = SabrBufferSettings.defaultBackSeconds
                    bufferCacheMiB = SabrBufferSettings.defaultCacheMiB
                    navigationAnimations = true
                    thumbnailCacheMiB = 128
                }
                .buttonStyle(.bordered)
                .focused($focusedControl, equals: "device.reset")
                .accessibilityIdentifier("device.reset")
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .focusSection()
        }
    }

    private var languagePanel: some View {
        VStack(spacing: 24) {
            TVSettingsCard("settings.languageControls") {
                TVSettingsMenuRow(
                    "settings.languagePicker", selection: $uiLanguage,
                    focus: $focusedControl, focusTarget: "control.language"
                ) {
                    Text("language.system").tag(TVLanguages.followSystem)
                    ForEach(TVLanguages.available, id: \.self) { lang in
                        Text(TVLanguages.nativeName(lang)).tag(lang)
                    }
                }
            }
        }
    }

    private var accountPanel: some View {
        VStack(spacing: 24) {
            TVSettingsCard("settings.savedAccountsTitle",
                           summary: "settings.savedAccountsHelp") {
                if accountLoading {
                    ProgressView("login.accountChecking")
                        .font(TVSettingsTypography.description)
                }

                if savedAccounts.isEmpty {
                    Label("settings.noSavedAccounts", systemImage: "person.crop.circle")
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                        .padding(.vertical, 14)
                } else {
                    ForEach(savedAccounts) { profile in
                        HStack(spacing: 20) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(TTTheme.accent)
                                .frame(width: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(profile.label)
                                    .font(TVSettingsTypography.option.weight(.medium))
                                    .lineLimit(1)
                                if accountIdentity?.id == profile.id {
                                    Label("profiles.current", systemImage: "checkmark.circle.fill")
                                        .font(TVSettingsTypography.description)
                                        .foregroundStyle(.green)
                                }
                            }
                            Spacer(minLength: 12)
                            TVSettingsSwitchRow(
                                "settings.accountTopShelf",
                                isOn: Binding(
                                    get: {
                                        topShelfAllowed[profile.id] ??
                                            TVTopShelfAccountPreferences().isAllowed(
                                                accountID: profile.id, origin: api.origin
                                            )
                                    },
                                    set: { enabled in
                                        setTopShelfAllowed(enabled, profile: profile)
                                    }
                                ),
                                focus: $focusedControl,
                                focusID: "account.topshelf." + profile.id,
                                accessibilityID: "accounts-topshelf-\(profile.id)",
                                // Only the leftmost boundary needs a manual
                                // handoff. Up/Down and Right stay native.
                                onMoveLeft: returnFocusToGroup,
                                onVerticalMove: { direction in
                                    // Within the saved accounts, vertical focus
                                    // remains native. Only the last row needs a
                                    // boundary handoff to the left-aligned
                                    // Add Account button below both columns.
                                    if direction == .down,
                                       profile.id == savedAccounts.last?.id {
                                        focusedControl = "account.add"
                                    }
                                }
                            )
                            .frame(width: 255)
                            Button(role: .destructive) {
                                pendingProfileRemoval = profile
                                confirmProfileRemoval = true
                            } label: {
                                Label("settings.removeProfile", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("accounts-remove-\(profile.id)")
                            .focused($focusedControl, equals: "account.remove." + profile.id)
                            .onMoveCommand { direction in
                                if direction == .down,
                                   profile.id == savedAccounts.last?.id {
                                    focusedControl = "account.add"
                                }
                            }
                        }
                        .padding(.vertical, 10)
                        if profile.id != savedAccounts.last?.id { Divider() }
                    }
                }

                Divider()

                Button {
                    showAddAccountSheet = true
                } label: {
                    Label("profiles.add", systemImage: "person.crop.circle.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(TTTheme.accent)
                .accessibilityIdentifier("accounts-add")
                .focused($focusedControl, equals: "account.add")
                .onMoveCommand { direction in
                    if direction == .down, accountIdentity?.isGuest == false {
                        focusedControl = "account.logout"
                    } else if direction == .up, let last = savedAccounts.last {
                        // Same native-focus boundary in the reverse direction.
                        focusedControl = "account.remove." + last.id
                    }
                }
                // Logging out differs from deleting a saved family profile:
                // it closes the active session, but keeps the account in
                // the local profile list for later sign-in/switching.
                if accountIdentity?.isGuest == false {
                    Button("settings.logout", role: .destructive) {
                        confirmLogout = true
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("accounts-logout")
                    .focused($focusedControl, equals: "account.logout")
                    .onMoveCommand { direction in
                        if direction == .up { focusedControl = "account.add" }
                    }
                    // Discovery and confirmation happen only on explicit
                    // entry into the separate account-deletion sheet.
                    Button("settings.accountDeleteCheck", role: .destructive) {
                        showDeleteAccountSheet = true
                    }
                    .buttonStyle(.bordered)
                    .focused($focusedControl, equals: "account.delete")
                }

                if let accountError {
                    Text(accountError)
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(.orange)
                    Button("common.retry") {
                        Task { await refreshAccountIdentity() }
                    }
                    .buttonStyle(.bordered)
                    .focused($focusedControl, equals: "account.retry")
                }
                if !status.isEmpty {
                    Text(status)
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                }
            }

            // Credentials from previously used servers are not necessarily
            // invalid. Show them separately, and never touch the active origin.
            TVInactiveServerAccountsView(currentOrigin: api.origin)
        }
    }

    private var instancePanel: some View {
        VStack(spacing: 24) {
            TVSettingsCard("settings.instanceControls") {
                TVSettingsInfoRow(title: "settings.instanceAddress", value: api.origin.absoluteString)
                if let info = instanceInfo {
                    TVSettingsInfoRow(title: "settings.instanceName", value: info.name)
                }
                if let instanceError {
                    Text(instanceError)
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(.orange)
                }
                Button("common.refresh") { Task { await refreshInstance() } }
                    .buttonStyle(.bordered)
                    .focused($focusedControl, equals: "instance.refresh")
                    .accessibilityIdentifier("settings-instance-refresh")
                Divider()
                if let fingerprint = TVServerTrust.shared.fingerprint(for: api.origin) {
                    Label("settings.certTrusted", systemImage: "checkmark.shield")
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(.green)
                    Text(fingerprint)
                        .font(TVSettingsTypography.description.monospaced())
                        .lineLimit(4)
                    Button("settings.certForget") { confirmCertificateRemoval = true }
                        .buttonStyle(.bordered)
                }
                Button("settings.changeServer", action: onDisconnect)
                    .buttonStyle(.borderedProminent)
                    .tint(TTTheme.accent)
                if !status.isEmpty {
                    Text(status)
                        .font(TVSettingsTypography.description)
                        .foregroundStyle(TTTheme.muted)
                }
            }
            TVSettingsCard("settings.componentVersions") {
                ForEach(TVVersionComponent.allCases.filter { component in
                    !component.isOptional || componentVersions?[component] != nil
                }, id: \.self) { component in
                    TVSettingsVersionRow(
                        title: component.titleKey, version: componentVersions?[component],
                        fallbackVersion: component == .server && instanceError == nil ? instanceInfo?.version : nil,
                        isLoading: componentVersions == nil && instanceLoading
                    )
                    .accessibilityIdentifier("settings-version-" + component.rawValue)
                }
            }
        }
    }

    private var compileTimeLabel: String {
        guard let date = ISO8601DateFormatter().date(from: TVBuildInfo.compiledAtUTC) else {
            return TVBuildInfo.compiledAtUTC
        }
        return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .medium)
    }

    private var aboutPanel: some View {
        VStack(spacing: 24) {
            TVSettingsCard("settings.aboutControls") {
                TVSettingsInfoRow(title: "settings.appName", value: "TypeType tvOS")
                    .focused($focusedControl, equals: "about.name")
                    .accessibilityIdentifier("settings-about-first")
                TVSettingsInfoRow(
                    title: "settings.appVersion",
                    value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                        ?? TVL10n.value("settings.developmentBuild")
                )
                TVSettingsInfoRow(title: "settings.gitRevision", value: TVBuildInfo.gitShortRevision)
                TVSettingsInfoRow(title: "settings.buildTime", value: compileTimeLabel)
                TVSettingsInfoRow(title: "settings.gitBranch", value: TVBuildInfo.gitBranch)
                TVSettingsInfoRow(title: "settings.platform", value: "Apple TV 4K · tvOS 26+")
                Text("settings.licenseInfo")
                    .font(TVSettingsTypography.description).foregroundStyle(TTTheme.muted)
            }
        }
    }

    @MainActor
    private func refreshRemote() async {
        #if DEBUG
        if api.origin.host == "preview.invalid" {
            let sample = #"{"hideHomeRecommendations":false,"hideMusicOnHome":false,"hideContinueWatching":false,"hideRelatedVideos":false,"hideShorts":true,"hideComments":false,"disableWatchHistory":false,"watchedThresholdPercent":0}"#
            remote = try? JSONDecoder().decode(TVServerSettings.self, from: Data(sample.utf8))
            remoteError = nil
            return
        }
        #endif
        guard !remoteLoading && !remoteSaving else { return }
        remoteLoading = true
        remoteError = nil
        defer { remoteLoading = false }
        do {
            // Instance capabilities are independent of account settings.
            // Fetch in parallel only on opening/refreshing Content settings.
            let scoped = api.boundToCurrentAccount()
            async let capability = try? scoped.instance(timeout: 4)
            let settings = try await scoped.accountSettings()
            let info = await capability
            guard !Task.isCancelled, scoped.isCurrentAccount else { return }
            instanceInfo = info
            remote = settings
            if let remote {
                #if DEBUG
                NSLog("TypeType SETTINGS watchedThreshold loaded=%@ effective=%d",
                      remote.watchedThresholdPercent.map(String.init) ?? "missing",
                      remote.effectiveWatchedThresholdPercent)
                #endif
                TVContentPreferences.shared.apply(remote, api: api)
            }
        } catch {
            guard !Task.isCancelled else { return }
            remoteError = error.localizedDescription
        }
    }

    @MainActor
    private func setRemote(_ field: TVServerToggle, enabled: Bool) {
        guard var next = remote, !remoteSaving else { return }
        let previous = next
        next.setEnabled(field, enabled)
        remote = next
        remoteSaving = true
        remoteError = nil
        let scoped = api.boundToCurrentAccount()
        Task {
            defer { remoteSaving = false; savePendingWatchedThresholdIfNeeded() }
            do {
                let response = try await scoped.setAccountSetting(field.rawValue, value: .boolean(!enabled))
                guard scoped.isCurrentAccount else { return }
                if (field == .subscriptionUpcomingStreams &&
                    response.hideSubscriptionUpcomingStreams != !enabled) ||
                   (field == .aiLabeledVideos && response.hideAiLabeledVideos != !enabled) ||
                   (field == .musicOnHome && response.hideMusicOnHome != !enabled) {
                    throw TypeTypeError.unexpectedResponse
                }
                remote = response
                TVContentPreferences.shared.apply(response, api: api)
            } catch {
                guard scoped.isCurrentAccount else { return }
                remote = previous
                remoteError = error.localizedDescription
            }
        }
    }

    /// Save each account-wide DeArrow option via the existing settings API.
    /// Serialise writes without disabling the currently focused native control.
    @MainActor
    private func saveDeArrow(
        _ field: String, value: TVSettingValue,
        update: (inout TVServerSettings) -> Void
    ) {
        guard var next = remote, !remoteSaving else { return }
        let previous = next
        update(&next)
        remote = next
        remoteSaving = true
        remoteError = nil
        Task {
            do {
                remote = try await api.setAccountSetting(field, value: value)
                if let remote { TVContentPreferences.shared.apply(remote, api: api) }
            } catch {
                remote = previous
                remoteError = error.localizedDescription
            }
            remoteSaving = false
            savePendingWatchedThresholdIfNeeded()
        }
    }

    @MainActor
    private func setWatchedThreshold(_ percent: Int) {
        guard remote != nil, percent == 0 || (50...100).contains(percent) else { return }
        pendingWatchedThreshold = percent
        remoteError = nil
        savePendingWatchedThresholdIfNeeded()
    }

    /// Serialize percentage writes and preserve the latest selection while
    /// an earlier PUT completes. No focus changes, timers or additional GETs.
    @MainActor
    private func savePendingWatchedThresholdIfNeeded() {
        guard !remoteSaving, let desired = pendingWatchedThreshold,
              let remote else { return }
        if remote.watchedThresholdPercent == desired {
            pendingWatchedThreshold = nil
            return
        }
        remoteSaving = true
        Task {
            do {
                #if DEBUG
                NSLog("TypeType SETTINGS watchedThreshold requested=%d", desired)
                #endif
                let response = try await api.setAccountSetting(
                    "watchedThresholdPercent", value: .integer(desired)
                )
                // Go returns the complete, persisted settings after the
                // atomic write. No second GET is required.
                self.remote = response
                TVContentPreferences.shared.apply(response, api: api)
                if response.watchedThresholdPercent != desired {
                    remoteError = TVL10n.value("settings.watchedThresholdNotSaved")
                }
            } catch {
                remoteError = error.localizedDescription
            }
            if pendingWatchedThreshold == desired {
                pendingWatchedThreshold = nil
            }
            remoteSaving = false
            savePendingWatchedThresholdIfNeeded()
        }
    }

    @MainActor
    private func refreshInstance() async {
        guard !instanceLoading else { return }
        #if DEBUG
        if api.origin.host == "preview.invalid" {
            instanceInfo = InstanceInfo(name: "TypeType", version: "1.25.0-rc.8",
                                        apiVersion: 1, guestAllowed: true)
            componentVersions = Dictionary(uniqueKeysWithValues:
                TVVersionComponent.allCases.filter { $0 != .live }.map { component in
                    let version = component == .server ? "1.25.0-rc.8" :
                        (component == .frontend ? "1.25.0-rc.4" : "1.24.1")
                    return (component, TVComponentVersion(service: component.rawValue,
                        version: version, revision: "0123456789abcdef0123456789abcdef01234567",
                        shortRevision: "0123456", buildTime: "2026-12-27T11:18:29Z"))
                })
            instanceError = nil
            return
        }
        #endif
        instanceLoading = true
        instanceError = nil
        defer { instanceLoading = false }
        async let versions = api.componentVersions()
        do {
            let info = try await api.instance(timeout: 5)
            guard !Task.isCancelled else { return }
            instanceInfo = info
        } catch {
            guard !Task.isCancelled else { return }
            instanceError = error.localizedDescription
        }
        let result = await versions
        guard !Task.isCancelled else { return }
        componentVersions = result
    }

    private func refreshTopShelfChoices() {
        let preferences = TVTopShelfAccountPreferences()
        topShelfAllowed = Dictionary(uniqueKeysWithValues: savedAccounts.map {
            ($0.id, preferences.isAllowed(accountID: $0.id, origin: api.origin))
        })
    }

    @MainActor
    private func setTopShelfAllowed(_ allowed: Bool, profile: TVSavedAccount) {
        guard savedAccounts.contains(where: { $0.id == profile.id }) else { return }
        TVTopShelfAccountPreferences().setAllowed(
            allowed, accountID: profile.id, origin: api.origin
        )
        topShelfAllowed[profile.id] = allowed
        // An inactive household profile changes only its stored permission.
        // The active profile publishes/clears its snapshot without any API call.
        TVTopShelfPublisher.shared.accountPermissionChanged(
            accountID: profile.id, api: api
        )
    }

    @MainActor
    private func refreshAccountIdentity() async {
        savedAccounts = TypeTypeCredentials.shared.savedAccounts(for: api.origin)
        refreshTopShelfChoices()
        if api.origin.host == "preview.invalid" {
            #if DEBUG
            // Deterministic account rows for tvOS native FocusState regression
            // tests, with no Keychain or network dependency.
            if ProcessInfo.processInfo.arguments.contains("settings-account-profiles") {
                savedAccounts = [
                    TVSavedAccount(id: "ui-profile-a", label: "Profil A"),
                    TVSavedAccount(id: "ui-profile-b", label: "Profil B")
                ]
                refreshTopShelfChoices()
            }
            #endif
            accountIdentity = nil
            #if DEBUG
            // Only the navigation fixture requesting this state shows
            // Local Logout; the regular preview never fakes a login.
            if ProcessInfo.processInfo.arguments.contains("test-account-local-logout") {
                accountIdentity = TVAccountIdentity(
                    id: "ui-profile-a", role: nil, publicUsername: "Profil A"
                )
            }
            #endif
            accountError = nil
            return
        }
        guard !accountLoading else { return }
        accountLoading = true
        accountError = nil
        defer { accountLoading = false }
        do {
            accountIdentity = try await api.currentAccount()
            if let accountIdentity, !accountIdentity.isGuest {
                await api.rememberActiveAccount(accountIdentity)
            }
            savedAccounts = TypeTypeCredentials.shared.savedAccounts(for: api.origin)
            refreshTopShelfChoices()
        } catch {
            if TVServerErrorMapping.httpStatus(error) == 401 {
                // The server rejected the session, not the saved Keychain
                // identity. This also covers structured HTTP 401 replies.
                accountIdentity = nil
                accountError = TVL10n.value("login.sessionExpired")
            } else {
                accountError = error.localizedDescription
            }
        }
    }

    @MainActor
    private func removePendingProfile() {
        guard let profile = pendingProfileRemoval else { return }
        pendingProfileRemoval = nil
        let credentials = TypeTypeCredentials.shared
        guard credentials.forget(profile.id, for: api.origin) else {
            status = TVL10n.value("settings.removeProfileFailed")
            return
        }
        TVTopShelfAccountPreferences().remove(accountID: profile.id, origin: api.origin)
        topShelfAllowed.removeValue(forKey: profile.id)
        if accountIdentity?.id == profile.id {
            // Forgetting the active profile must also clear the legacy
            // selected token. Otherwise refreshAccountIdentity would silently
            // re-add the deleted user on the next appearance.
            credentials.clear(for: api.origin)
            accountIdentity = nil
            accountError = nil
            TVLocalProgress.shared.clear()
            remote = nil
            onAccountChanged()
        }
        savedAccounts = credentials.savedAccounts(for: api.origin)
        status = TVL10n.value("settings.profileRemoved")
    }

    @MainActor
    private func accountDeleted(_ info: TVAccountDeletionInfo) {
        let credentials = TypeTypeCredentials.shared
        var allRemoved = true
        for id in info.profileIDs {
            if !credentials.forget(id, for: api.origin) { allRemoved = false }
            TVTopShelfAccountPreferences().remove(accountID: id, origin: api.origin)
            topShelfAllowed.removeValue(forKey: id)
        }
        // Do not touch a different account that was selected while
        // the server processed the confirmed request.
        let current = credentials.token(for: api.origin)
        if current == info.token ||
            current.flatMap(TVJWTClaims.userID(from:)).map(info.profileIDs.contains) == true {
            credentials.clear(for: api.origin)
            accountIdentity = nil
            TVLocalProgress.shared.clear()
            remote = nil
            remoteError = nil
            onAccountChanged()
        }
        savedAccounts = credentials.savedAccounts(for: api.origin)
        refreshTopShelfChoices()
        showDeleteAccountSheet = false
        status = TVL10n.value(allRemoved ? "settings.accountDeleted" : "settings.accountDeletedLocalWarning")
    }

    @MainActor
    private func logOut() {
        // Any new-account authentication runs exclusively inside the modal
        // and is cancelled when the modal closes.
        showAddAccountSheet = false
        if let accountIdentity, !accountIdentity.isGuest {
            // Logging out removes this user's saved credentials and consent.
            // Never touch another household member's saved opt-in.
            if TypeTypeCredentials.shared.forget(accountIdentity.id, for: api.origin) {
                TVTopShelfAccountPreferences().remove(
                    accountID: accountIdentity.id, origin: api.origin
                )
                topShelfAllowed.removeValue(forKey: accountIdentity.id)
            }
        }
        TypeTypeCredentials.shared.clear(for: api.origin)
        savedAccounts = TypeTypeCredentials.shared.savedAccounts(for: api.origin)
        refreshTopShelfChoices()
        accountIdentity = nil
        accountError = nil
        onAccountChanged()
        TVLocalProgress.shared.clear()
        remote = nil
        remoteError = nil
        status = TypeTypeCredentials.shared.token(for: api.origin) == nil
            ? TVL10n.value("login.signedOut")
            : TVL10n.value("settings.logoutFailed")
    }
}
