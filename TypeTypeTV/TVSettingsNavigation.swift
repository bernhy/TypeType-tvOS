import SwiftUI

/// Mirrors the Android TV settings group rail, while keeping actual Apple TV
/// decoder, remote and buffer controls device-local.
enum TVSettingsGroup: String, CaseIterable, Identifiable {
    case content, sponsor, blocked, device, language, account, instance, about
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .sponsor: return "forward.end.fill"
        case .content: return "square.grid.2x2"
        case .blocked: return "hand.raised"
        case .device: return "appletv"
        case .language: return "globe"
        case .account: return "person.crop.circle"
        case .instance: return "server.rack"
        case .about: return "info.circle"
        }
    }
    var titleKey: String {
        switch self {
        case .sponsor: return "sponsor.title"
        case .content: return "settings.groupContent"
        case .blocked: return "settings.groupBlocked"
        case .device: return "settings.groupDevice"
        case .language: return "settings.language"
        case .account: return "settings.groupAccounts"
        case .instance: return "settings.groupInstance"
        case .about: return "settings.groupAbout"
        }
    }
    var subtitleKey: String {
        switch self {
        case .sponsor: return "sponsor.description"
        case .content: return "settings.groupContentHelp"
        case .blocked: return "settings.groupBlockedHelp"
        case .device: return "settings.groupDeviceHelp"
        case .language: return "settings.languageHelp"
        case .account: return "settings.accountHelp"
        case .instance: return "settings.groupInstanceHelp"
        case .about: return "settings.groupAboutHelp"
        }
    }
}

/// One typography scale for all Settings panels. SwiftUI sizes are in
/// logical points; the description is always exactly one point smaller
/// than its option, independent of the option type or panel.
enum TVSettingsTypography {
    static let headingSize: CGFloat = 38
    static let optionSize: CGFloat = 29
    static let descriptionSize = optionSize - 6

    static var heading: Font { .system(size: headingSize, weight: .bold) }
    static var option: Font { .system(size: optionSize) }
    static var description: Font { .system(size: descriptionSize) }
}

struct TVSettingsCard<Content: View>: View {
    let title: String
    let summary: String?
    let headerImage: String?
    @ViewBuilder let content: Content

    init(_ title: String, summary: String? = nil,
         headerImage: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.summary = summary
        self.headerImage = headerImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 23) {
            HStack(spacing: 12) {
                if let headerImage {
                    Image(headerImage)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                }
                Text(TVL10n.value(title)).font(TVSettingsTypography.heading)
            }
            if let summary {
                Text(TVL10n.value(summary))
                    .font(TVSettingsTypography.description)
                    .foregroundStyle(TTTheme.muted)
            }
            Divider()
            content
        }
        // Native buttons, fields, labels and values without an explicit
        // text role inherit the option size from the common card.
        .font(TVSettingsTypography.option)
        .padding(32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TTTheme.surface, in: RoundedRectangle(cornerRadius: 18))
        .focusSection()
    }
}

/// Non-interactive explanations use the same style as the content settings.
struct TVSettingsHelpText: View {
    let key: LocalizedStringKey

    init(_ key: LocalizedStringKey) {
        self.key = key
    }

    var body: some View {
        Text(key)
            .font(TVSettingsTypography.description)
            .foregroundStyle(TTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
    }
}

/// Focusable read-only rows let the Siri Remote move through long diagnostic
/// reports line by line. ScrollView will scroll the focused row into view,
/// unlike a stack of static Text labels between two distant buttons.
struct TVSettingsInfoRow: View {
    let title: String
    let value: String
    @FocusState private var readingFocus: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            Text(TVL10n.value(title))
                .font(TVSettingsTypography.option)
            Spacer(minLength: 22)
            Text(value).font(TVSettingsTypography.option.weight(.medium))
                .foregroundStyle(readingFocus ? .white : .white.opacity(0.9))
                .lineLimit(3)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(readingFocus ? Color.white.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .focusable(true)
        .focusEffectDisabled(true)
        .focused($readingFocus)
        .accessibilityElement(children: .combine)
    }
}

struct TVSettingsReadableText: View {
    let key: String
    @FocusState private var readingFocus: Bool

    var body: some View {
        Text(TVL10n.value(key))
            .font(TVSettingsTypography.description)
            .foregroundStyle(readingFocus ? .white : TTTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(readingFocus ? Color.white.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .focusable(true)
            .focusEffectDisabled(true)
            .focused($readingFocus)
    }
}

/// A focusable, accessible choice row with a visible title and the selected
/// value on the right. tvOS .menu Pickers otherwise hide their label and
/// display only a bare value, unlike TypeType Android's settings rows.
struct TVSettingsMenuRow<Value: Hashable, Options: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    let focus: FocusState<String?>.Binding?
    let focusTarget: String?
    let onMoveLeft: (() -> Void)?
    let onVerticalMove: ((MoveCommandDirection) -> Void)?
    let enabled: Bool
    @FocusState private var pickerFocus: Bool
    @ViewBuilder let options: Options

    init(_ title: LocalizedStringKey, selection: Binding<Value>,
         focus: FocusState<String?>.Binding? = nil,
         focusTarget: String? = nil,
         onMoveLeft: (() -> Void)? = nil,
         onVerticalMove: ((MoveCommandDirection) -> Void)? = nil,
         enabled: Bool = true,
         @ViewBuilder options: () -> Options) {
        self.title = title
        self._selection = selection
        self.focus = focus
        self.focusTarget = focusTarget
        self.onMoveLeft = onMoveLeft
        self.onVerticalMove = onVerticalMove
        self.enabled = enabled
        self.options = options()
    }

    private var picker: some View {
        Picker(title, selection: $selection) {
            options
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .font(TVSettingsTypography.option)
        .accessibilityIdentifier(focusTarget ?? "settings-menu")
    }

    @ViewBuilder
    private var navigablePicker: some View {
        if onMoveLeft != nil || onVerticalMove != nil {
            // Legacy specialised SponsorBlock controls still own their
            // directional graph. Normal Settings use native tvOS focus.
            picker.onMoveCommand { direction in
                if direction == .left {
                    onMoveLeft?()
                } else if direction == .up || direction == .down {
                    onVerticalMove?(direction)
                }
            }
        } else {
            picker
        }
    }

    var body: some View {
        HStack(spacing: 24) {
            Text(title).font(TVSettingsTypography.option)
            Spacer(minLength: 20)
            if let focus, let focusTarget {
                navigablePicker.focused(focus, equals: focusTarget)
            } else {
                navigablePicker.focused($pickerFocus)
            }
        }
        .padding(.vertical, 6)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.38)
        .accessibilityElement(children: .contain)
    }
}


/// tvOS's default Toggle renders only ON/OFF text. This focusable button
/// keeps the native remote Select interaction while drawing a recognisable
/// sliding switch. The focus rectangle remains inside the settings card.
struct TVSettingsSwitchRow: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    let focus: FocusState<String?>.Binding?
    let focusID: String?
    let accessibilityID: String?
    let enabled: Bool
    let onMoveLeft: (() -> Void)?
    let onVerticalMove: ((MoveCommandDirection) -> Void)?

    init(_ title: LocalizedStringKey, isOn: Binding<Bool>,
         focus: FocusState<String?>.Binding? = nil,
         focusID: String? = nil, accessibilityID: String? = nil,
         enabled: Bool = true,
         onMoveLeft: (() -> Void)? = nil,
         onVerticalMove: ((MoveCommandDirection) -> Void)? = nil) {
        self.title = title
        self._isOn = isOn
        self.focus = focus
        self.focusID = focusID
        self.accessibilityID = accessibilityID
        self.enabled = enabled
        self.onMoveLeft = onMoveLeft
        self.onVerticalMove = onVerticalMove
    }

    private var switchButton: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 22) {
                Text(title)
                    .font(TVSettingsTypography.option)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Capsule()
                    .fill(isOn ? TTTheme.accent : Color.white.opacity(0.27))
                    .frame(width: 72, height: 38)
                    .overlay {
                        Circle()
                            .fill(.white)
                            .frame(width: 30, height: 30)
                            .shadow(color: .black.opacity(0.25), radius: 2)
                            .offset(x: isOn ? 17 : -17)
                    }
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                focus?.wrappedValue == focusID && focusID != nil
                    ? Color.white.opacity(0.14) : .clear,
                in: RoundedRectangle(cornerRadius: 12)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(TVRailButtonStyle())
        .focusEffectDisabled(true)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.36)
        .accessibilityValue(TVL10n.value(isOn ? "settings.hardwareYes" : "settings.hardwareNo"))
        .accessibilityIdentifier(accessibilityID ?? focusID ?? "settings-switch")
    }

    @ViewBuilder
    private var navigableSwitch: some View {
        if onMoveLeft != nil || onVerticalMove != nil {
            switchButton.onMoveCommand { direction in
                if direction == .left {
                    onMoveLeft?()
                } else if direction == .up || direction == .down {
                    onVerticalMove?(direction)
                }
            }
        } else {
            switchButton
        }
    }

    @ViewBuilder
    var body: some View {
        if let focus, let focusID {
            navigableSwitch.focused(focus, equals: focusID)
        } else {
            navigableSwitch
        }
    }
}
