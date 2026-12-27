import SwiftUI
import MapKit
import UIKit

extension Color {
    static let sgPaper = Color(red: 0.953, green: 0.941, blue: 0.906)
    static let sgInk = Color(red: 0.094, green: 0.145, blue: 0.169)
    static let sgMuted = Color(red: 0.365, green: 0.435, blue: 0.463)
    static let sgTeal = Color(red: 0.184, green: 0.435, blue: 0.471)
    static let sgTealLight = Color(red: 0.294, green: 0.553, blue: 0.580)
    static let sgTealSoft = Color(red: 0.890, green: 0.937, blue: 0.937)
    static let sgOk = Color(red: 0.184, green: 0.541, blue: 0.384)
    static let sgErr = Color(red: 0.749, green: 0.290, blue: 0.290)
    static let sgWarn = Color(red: 0.698, green: 0.467, blue: 0.141)
}

struct SGCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(0.78))
                    .shadow(color: Color(red: 0.14, green: 0.24, blue: 0.26).opacity(0.10), radius: 16, x: 0, y: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.white.opacity(0.8), lineWidth: 1)
            )
    }
}

extension View {
    func sgCard() -> some View { modifier(SGCard()) }
}

struct SGGlass: ViewModifier {
    var cornerRadius: CGFloat = 18
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.white.opacity(0.55))
                    )
                    .shadow(color: Color(red: 0.12, green: 0.22, blue: 0.25).opacity(0.16), radius: 12, x: 0, y: 5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.white.opacity(0.86), lineWidth: 1)
            )
    }
}

extension View {
    func sgGlass(cornerRadius: CGFloat = 18) -> some View {
        modifier(SGGlass(cornerRadius: cornerRadius))
    }
}

struct SGField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.86)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.sgTeal.opacity(0.20), lineWidth: 1))
    }
}

struct SGPrimaryButtonStyle: ButtonStyle {
    var fill: Color = .sgTeal
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(fill))
            .opacity(configuration.isPressed ? 0.84 : 1)
    }
}

struct SGSecondaryButtonStyle: ButtonStyle {
    var tint: Color = .sgTeal
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.84)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(tint.opacity(0.30), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

struct StatusTag: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.10)))
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.973, green: 0.961, blue: 0.933),
                    Color(red: 0.914, green: 0.945, blue: 0.941),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            if model.loggedIn || model.localMode {
                MainView()
            } else {
                LoginView()
            }
        }
        .foregroundColor(.sgInk)
        .preferredColorScheme(.light)
        .task {
            LocalGPSController.shared.logNetworkDiagnostics()
            model.detectLocalMode()
            model.startPolling()
        }
    }
}

struct LoginView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(LinearGradient(colors: [Color.sgTealLight, Color.sgTeal], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 76, height: 76)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .shadow(color: Color.sgTeal.opacity(0.28), radius: 14, x: 0, y: 8)
                    Text("松果网络 iOS 自签版")
                        .font(.system(size: 26, weight: .bold))
                    Text("本机自签版 · 一对一单控")
                        .font(.system(size: 13))
                        .foregroundColor(.sgMuted)
                }
                .padding(.top, 28)

                if model.hasLocalPairing {
                    VStack(alignment: .leading, spacing: 11) {
                        Text("本机外设定位已就绪")
                            .font(.system(size: 17, weight: .semibold))
                        Text("这台 iPhone 已内置虚拟 MFi 外设定位，不需要配对文件，也不用连电脑或 Shadowrocket。")
                            .font(.system(size: 12.5))
                            .foregroundColor(.sgMuted)
                            .lineSpacing(3)
                        Text("直接进入本机控制选点改定位：纯 5G、关闭 Wi‑Fi、松果 App 被划掉重开后，重新点「改到此处」即可再次生效。")
                            .font(.system(size: 12.5))
                            .foregroundColor(.sgMuted)
                            .lineSpacing(3)
                        Button {
                            model.enterLocalMode()
                        } label: {
                            Text("进入本机控制")
                        }
                        .buttonStyle(SGPrimaryButtonStyle())
                    }
                    .sgCard()
                }

                VStack(alignment: .leading, spacing: 13) {
                    Text("登录松果账号")
                        .font(.system(size: 17, weight: .semibold))
                    Text("登录后可同步收藏，并让这台 iPhone 与云端账号一对一匹配；iOS 端只控制本机，不显示也不控制其他 iPhone。")
                        .font(.system(size: 12.5))
                        .foregroundColor(.sgMuted)
                        .lineSpacing(3)
                    TextField("账号（邮箱或手机号）", text: $model.identifier)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .modifier(SGField())
                    SecureField("密码", text: $model.password)
                        .modifier(SGField())
                    if !model.errorMessage.isEmpty {
                        Text(model.errorMessage)
                            .font(.system(size: 12.5))
                            .foregroundColor(.sgErr)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.sgErr.opacity(0.08)))
                    }
                    Button {
                        Task { await model.login() }
                    } label: {
                        if model.loading {
                            Text("正在登录…")
                        } else {
                            Text("登录并进入辅助端")
                        }
                    }
                    .buttonStyle(SGPrimaryButtonStyle())
                    .disabled(model.loading)
                    .opacity(model.loading ? 0.65 : 1)

                    DisclosureGroup("云端服务地址（默认即可）", isExpanded: $model.showServerSettings) {
                        TextField("https://songguo.qd.je/cloud-api", text: $model.cloudBase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .modifier(SGField())
                            .padding(.top, 6)
                    }
                    .font(.system(size: 12.5))
                    .foregroundColor(.sgMuted)
                    .accentColor(.sgTeal)
                }
                .sgCard()

                Text("本应用为自用辅助端，不商用；可直接用本机外设定位，登录松果账号仅用于同步收藏")
                    .font(.system(size: 11.5))
                    .foregroundColor(.sgMuted)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 20)
            }
            .padding(.horizontal, 18)
        }
    }
}

// MARK: - 主地图页

private enum MainSheet: String, Identifiable {
    case devices
    case account
    case saveFavorite
    case coordinates
    var id: String { rawValue }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @State private var activeSheet: MainSheet?

    var body: some View {
        ZStack {
            InteractiveMapView(
                region: $model.region,
                isSatellite: model.isSatellite,
                target: model.targetCoordinate,
                targetTitle: model.targetTitle,
                device: model.deviceCoordinate,
                deviceSimulating: model.selectedDevice?.isSimulating ?? false,
                favorites: model.places,
                onPick: { coordinate in
                    model.pickMap(lat: coordinate.latitude, lon: coordinate.longitude)
                }
            )
            .ignoresSafeArea()

            VStack(spacing: 8) {
                MapTopBar(onAccount: { activeSheet = .account })
                MapSearchBar()
                if !model.searchHits.isEmpty {
                    SearchResultsPanel(hits: model.searchHits) { hit in
                        model.chooseHit(hit)
                    }
                }
                Spacer(minLength: 0)
                if !model.places.isEmpty {
                    FavoritesStrip()
                }
                if !model.statusMessage.isEmpty {
                    MapStatusBanner()
                }
                MapBottomPanel(
                    onDevices: { activeSheet = .devices },
                    onSaveFavorite: { activeSheet = .saveFavorite },
                    onCoordinates: { activeSheet = .coordinates }
                )
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 6)

            if model.searchHits.isEmpty {
                VStack {
                    HStack {
                        Spacer()
                        MapControlStack()
                    }
                    .padding(.top, 100)
                    .padding(.trailing, 14)
                    Spacer()
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .devices:
                DevicePickerSheet()
            case .account:
                AccountSheet()
            case .saveFavorite:
                SaveFavoriteSheet(initialName: model.targetName)
            case .coordinates:
                CoordinateEditorSheet(initialLat: model.latText, initialLon: model.lonText)
            }
        }
    }
}

struct MapTopBar: View {
    @EnvironmentObject var model: AppModel
    let onAccount: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [Color.sgTealLight, Color.sgTeal], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 28, height: 28)
                Image(systemName: "location.north.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("松果网络 iOS 自签版")
                    .font(.system(size: 15, weight: .bold))
                Text(model.userRole.isEmpty ? "iPhone 辅助端" : "\(model.userRole.uppercased()) · iPhone 辅助端")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.sgMuted)
            }
            Spacer(minLength: 4)
            Button(action: onAccount) {
                HStack(spacing: 4) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 13))
                    Text("账号")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(.sgTeal)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.sgTealSoft.opacity(0.92)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .sgGlass(cornerRadius: 17)
    }
}

struct MapSearchBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.sgTeal)
            TextField("搜索国家 / 城市 / 地点", text: $model.searchQuery)
                .font(.system(size: 14))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    Task { await model.searchPlaces() }
                }
            if model.searching {
                ProgressView()
                    .scaleEffect(0.72)
                    .frame(width: 20, height: 20)
            } else if !model.searchQuery.isEmpty {
                Button {
                    model.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.sgMuted.opacity(0.7))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
            Button {
                Task { await model.searchPlaces() }
            } label: {
                Image(systemName: "arrow.right.circle.fill")
                    .font(.system(size: 19))
                    .foregroundColor(model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty ? .sgMuted.opacity(0.45) : .sgTeal)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty || model.searching)
            .accessibilityLabel("搜索地点")

            Divider()
                .frame(height: 19)
                .background(Color.sgTeal.opacity(0.18))

            Button {
                model.toggleMapType()
            } label: {
                Image(systemName: model.isSatellite ? "map.fill" : "globe")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.sgTeal)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isSatellite ? "切换到标准地图" : "切换到卫星地图")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .sgGlass(cornerRadius: 16)
    }
}

struct SearchResultsPanel: View {
    let hits: [PlaceHit]
    let onSelect: (PlaceHit) -> Void

    private var panelHeight: CGFloat {
        min(CGFloat(hits.count) * 58 + 2, 224)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                    Button {
                        onSelect(hit)
                    } label: {
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.sgTeal)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hit.name)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.sgInk)
                                    .lineLimit(1)
                                Text(hit.subtitle)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.sgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.sgMuted.opacity(0.55))
                                .padding(.top, 3)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < hits.count - 1 {
                        Divider().padding(.leading, 38)
                    }
                }
            }
        }
        .frame(height: panelHeight)
        .sgGlass(cornerRadius: 16)
    }
}

struct MapControlStack: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            controlButton(icon: "plus", label: "放大地图") {
                model.zoomMap(by: 0.5)
            }
            controlButton(icon: "minus", label: "缩小地图") {
                model.zoomMap(by: 2.0)
            }
            controlButton(icon: "scope", label: "回到目标位置") {
                model.focusOnTarget()
            }
            controlButton(icon: "shuffle", label: "随机飞到一个城市") {
                Task { await model.randomFly() }
            }
        }
    }

    private func controlButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.sgTeal)
                .frame(width: 42, height: 42)
                .contentShape(Rectangle())
                .background(
                    Circle()
                        .fill(Color.white.opacity(0.90))
                        .shadow(color: Color.black.opacity(0.16), radius: 6, x: 0, y: 3)
                )
                .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel(label)
    }
}

struct FavoritesStrip: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(model.places) { place in
                    Button {
                        model.fillPlace(place)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.sgWarn)
                            Text(place.name)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.sgInk)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(0.90)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.9), lineWidth: 1))
                        .shadow(color: Color.black.opacity(0.10), radius: 5, x: 0, y: 2)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            Task { await model.deleteFavorite(place) }
                        } label: {
                            Label("删除收藏", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, 1)
            .padding(.vertical, 2)
        }
    }
}

struct MapStatusBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let isError = model.isStatusError
        let color: Color = isError ? .sgErr : .sgTeal
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .padding(.top, 1)
            Text(model.statusMessage)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundColor(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isError ? Color.white.opacity(0.94) : Color.sgTealSoft.opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(color.opacity(0.22), lineWidth: 1)
        )
    }
}

struct MapBottomPanel: View {
    @EnvironmentObject var model: AppModel
    let onDevices: () -> Void
    let onSaveFavorite: () -> Void
    let onCoordinates: () -> Void

    private var deviceStatusColor: Color {
        guard let d = model.selectedDevice else { return .sgMuted }
        if d.pending { return .sgWarn }
        if d.online { return d.isSimulating ? .sgTeal : .sgOk }
        return .sgMuted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "iphone")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(model.localMode ? .sgTeal : .sgMuted)
                    Text(model.localMode ? "本机 iPhone" : "本机未配对")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.sgInk)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    if model.localMode && model.cloudSelfMatched {
                        Image(systemName: "checkmark.icloud.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(.sgTeal)
                    }
                }
                .padding(.vertical, 4)

                Spacer(minLength: 2)

                Button(action: onCoordinates) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.sgMuted)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                        .background(Circle().fill(Color.white.opacity(0.72)))
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityLabel("精确坐标")

                Button(action: onSaveFavorite) {
                    Image(systemName: "star")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(model.hasTarget ? .sgWarn : .sgMuted.opacity(0.5))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                        .background(Circle().fill(Color.white.opacity(0.72)))
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .disabled(!model.hasTarget)
                .accessibilityLabel("收藏当前地点")

                Button {
                    model.toggleLock()
                } label: {
                    Image(systemName: model.isLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(model.isLocked ? .sgWarn : .sgMuted)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                        .background(Circle().fill(model.isLocked ? Color.sgWarn.opacity(0.13) : Color.white.opacity(0.72)))
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityLabel(model.isLocked ? "解锁定位" : "锁定定位")
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.targetTitle)
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(.sgInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Spacer(minLength: 4)
                Text(model.selectedStatusText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(deviceStatusColor)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(deviceStatusColor.opacity(0.11)))
            }

            Text(model.targetSubtitle)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(.sgMuted)
                .lineLimit(1)

            HStack(spacing: 8) {
                Button {
                    Task { await model.applyLocation() }
                } label: {
                    HStack(spacing: 5) {
                        if model.busy {
                            ProgressView()
                                .scaleEffect(0.65)
                                .tint(.white)
                        }
                        Text(model.busy ? "下发中…" : "改到此处")
                    }
                }
                .buttonStyle(SGPrimaryButtonStyle())
                .disabled(model.busy || model.selectedDevice == nil)
                .opacity(model.busy || model.selectedDevice == nil ? 0.55 : 1)

                Button {
                    Task { await model.restoreRealLocation() }
                } label: {
                    Text("恢复真实位置")
                }
                .buttonStyle(SGSecondaryButtonStyle())
                .disabled(model.busy || model.selectedDevice == nil)
                .opacity(model.busy || model.selectedDevice == nil ? 0.55 : 1)
            }
        }
        .padding(11)
        .sgGlass(cornerRadius: 21)
    }
}

// MARK: - 弹出面板

struct DevicePickerSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("本机一对一专属")
                        .font(.system(size: 19, weight: .bold))
                    Spacer()
                    Button("关闭") { dismiss() }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.sgTeal)
                }
                if let d = model.selectedDevice {
                    DeviceRowCard(device: d, selected: true)
                } else {
                    Text("本机外设定位已内置在 App 中，无需配对文件。请返回主界面选点后点「改到此处」；本机只显示并控制这一台 iPhone，不显示也不能控制账号下的其他 iPhone。")
                        .font(.system(size: 13))
                        .foregroundColor(.sgMuted)
                        .lineSpacing(3)
                        .padding(.vertical, 8)
                }
                Text("iOS 端是一对一辅助端：只显示本机状态，不提供其他 iPhone 的切换或远程控制。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.sgMuted)
                    .lineSpacing(3)
                Button {
                    Task { await model.refresh(silent: false) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text("刷新本机状态")
                    }
                }
                .buttonStyle(SGSecondaryButtonStyle())
            }
            .padding(18)
        }
        .background(Color.sgPaper.ignoresSafeArea())
        .foregroundColor(.sgInk)
    }
}

struct DeviceRowCard: View {
    let device: CloudDevice
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.sgTealSoft)
                    .frame(width: 38, height: 38)
                Image(systemName: "iphone")
                    .font(.system(size: 17))
                    .foregroundColor(.sgTeal)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(device.displayName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.sgInk)
                    StatusTag(text: device.online ? "在线" : "离线", color: device.online ? .sgOk : .sgMuted)
                    if device.isSimulating {
                        StatusTag(text: "模拟中", color: .sgTeal)
                    }
                }
                if !device.subtitle.isEmpty {
                    Text(device.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(.sgMuted)
                }
                if device.isSimulating, let p = device.position, p.count >= 2 {
                    Text(String(format: "当前 %.6f, %.6f", p[0], p[1]))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.sgTeal)
                }
                if !device.lastError.isEmpty {
                    Text(device.lastError)
                        .font(.system(size: 11.5))
                        .foregroundColor(.sgErr)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.sgTeal)
                    .font(.system(size: 17))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(selected ? Color.sgTealSoft.opacity(0.75) : Color.white.opacity(0.72))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(selected ? Color.sgTeal.opacity(0.38) : Color.sgTeal.opacity(0.10), lineWidth: 1)
        )
    }
}

struct AccountSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showRenewalGuide = false
    @State private var renewalNotice = ""
    @State private var showRenewalNotice = false
    @StateObject private var installer = RenewalInstaller.shared

    private static let expirationFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private var signingInfo: SigningInfo.Snapshot {
        SigningInfo.load()
    }

    private var installerIsFailed: Bool {
        if case .failed = installer.state { return true }
        return false
    }

    private var signingBadge: (text: String, color: Color) {
        let info = signingInfo
        guard let days = info.daysRemaining else {
            return ("未检测到", .sgMuted)
        }
        if info.isExpired {
            return ("已过期", .sgErr)
        }
        if days <= 2 {
            return ("剩 \(days) 天", .sgWarn)
        }
        return ("剩 \(days) 天", .sgOk)
    }

    private var signingSummary: String {
        let info = signingInfo
        guard let days = info.daysRemaining else {
            return "当前安装没有签名配置文件（未签名包无法直接安装运行）。"
        }
        if info.isExpired {
            return "免费 Apple ID 签名已过期，请用 SideStore 或电脑重新签名安装。"
        }
        if days <= 2 {
            return "免费 Apple ID 签名快到期了，请尽快手动续签或运行自动续签快捷指令。"
        }
        return "免费 Apple ID 签名每 7 天需续签一次；可手动续签，也可按下方步骤配置自动续签。"
    }

    private func openSideStore() {
        guard let url = URL(string: "sidestore://"),
              UIApplication.shared.canOpenURL(url) else {
            renewalNotice = "手机还没安装 SideStore。请先按下方步骤用电脑 iloader 安装，然后用 SideStore 重装本 App。"
            showRenewalNotice = true
            return
        }
        UIApplication.shared.open(url)
    }

    private func openShortcuts() {
        guard let url = URL(string: "shortcuts://") else { return }
        UIApplication.shared.open(url)
    }

    private func copyRenewalGuide() {
        UIPasteboard.general.string = SigningInfo.renewalGuideText
        renewalNotice = "自动续签步骤已复制到剪贴板。"
        showRenewalNotice = true
    }

    private func openWebInstall() {
        guard let url = SigningInfo.webInstallURL else {
            renewalNotice = "网页直装链接无效。"
            showRenewalNotice = true
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok {
                DispatchQueue.main.async {
                    renewalNotice = "系统没有接管 itms-services 链接，请确认已连接网络后重试。"
                    showRenewalNotice = true
                }
            }
        }
    }

    private var selfSyncText: String {
        if !model.loggedIn { return "未登录松果账号（本机控制不受影响）" }
        if model.cloudSelfMatched { return "已与云端一对一匹配 · 在线" }
        if !model.cloudSyncError.isEmpty { return "未匹配云端：\(model.cloudSyncError)" }
        if model.localMode { return "本机外设模式（无需配对文件，云端仅同步收藏）" }
        return "正在匹配云端本机…"
    }

    private var selfSyncColor: Color {
        if !model.loggedIn { return .sgMuted }
        if model.cloudSelfMatched { return .sgOk }
        if !model.cloudSyncError.isEmpty { return .sgErr }
        return .sgMuted
    }

    private var selfSyncIcon: String {
        if !model.loggedIn { return "icloud.slash" }
        if model.cloudSelfMatched { return "checkmark.icloud.fill" }
        if !model.cloudSyncError.isEmpty { return "exclamationmark.icloud.fill" }
        return "icloud"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("账号与服务")
                        .font(.system(size: 19, weight: .bold))
                    Spacer()
                    Button("关闭") { dismiss() }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.sgTeal)
                }

                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(Color.sgTealSoft).frame(width: 42, height: 42)
                        Image(systemName: "person.fill")
                            .foregroundColor(.sgTeal)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.userName.isEmpty ? "松果账号" : model.userName)
                            .font(.system(size: 15, weight: .semibold))
                        Text(model.userEmail.isEmpty ? model.identifier : model.userEmail)
                            .font(.system(size: 12.5))
                            .foregroundColor(.sgMuted)
                            .lineLimit(1)
                    }
                    Spacer()
                    if !model.userRole.isEmpty {
                        StatusTag(text: model.userRole.uppercased(), color: .sgTeal)
                    }
                }
                .padding(13)
                .background(RoundedRectangle(cornerRadius: 15).fill(Color.white.opacity(0.72)))

                VStack(alignment: .leading, spacing: 6) {
                    Text("云端服务")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.sgMuted)
                    Text(model.cloudBase)
                        .font(.system(size: 12))
                        .foregroundColor(.sgInk)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(13)
                .background(RoundedRectangle(cornerRadius: 15).fill(Color.white.opacity(0.72)))

                if model.localMode {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本机一对一云端同步")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.sgMuted)
                        HStack(spacing: 6) {
                            Image(systemName: selfSyncIcon)
                                .foregroundColor(selfSyncColor)
                            Text(selfSyncText)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(selfSyncColor)
                                .lineLimit(2)
                        }
                        if !model.cloudSelfUDID.isEmpty {
                            let tail = String(model.cloudSelfUDID.suffix(6))
                            let name = model.cloudSelfName.isEmpty ? "本机 iPhone" : model.cloudSelfName
                            Text("云端只匹配这一台：\(name) · UDID 尾号 \(tail)")
                                .font(.system(size: 11.5))
                                .foregroundColor(.sgMuted)
                        }
                        if let t = model.cloudSelfLastSync {
                            HStack(spacing: 4) {
                                Text("最近同步")
                                Text(t, style: .time)
                            }
                            .font(.system(size: 11.5))
                            .foregroundColor(.sgMuted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(13)
                    .background(RoundedRectangle(cornerRadius: 15).fill(Color.white.opacity(0.72)))
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("签名与自动续签")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.sgMuted)
                        Spacer()
                        StatusTag(text: signingBadge.text, color: signingBadge.color)
                    }
                    if let expiration = signingInfo.expirationDate {
                        Text("当前签名有效期至 \(Self.expirationFormatter.string(from: expiration))")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.sgInk)
                    }
                    Text(signingSummary)
                        .font(.system(size: 12.5))
                        .foregroundColor(.sgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("新版 App 内置本机安装器：从云端下载已重签的安装包（约 2～3MB），再通过本机 127.0.0.1 直装，不需要 SideStore、回环 VPN 或电脑。")
                        .font(.system(size: 12))
                        .foregroundColor(.sgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        installer.install()
                    } label: {
                        HStack(spacing: 5) {
                            if installer.state == .downloading {
                                ProgressView().scaleEffect(0.7)
                            } else {
                                Image(systemName: "arrow.down.circle.fill")
                            }
                            Text(installer.state == .downloading ? "正在下载安装包…" : (installer.state == .installing ? "再次唤起本机安装" : "一键下载并本机安装"))
                        }
                    }
                    .buttonStyle(SGPrimaryButtonStyle())
                    .disabled(installer.state == .downloading)
                    if !installer.detail.isEmpty {
                        Text(installer.detail)
                            .font(.system(size: 12))
                            .foregroundColor(installerIsFailed ? .sgErr : .sgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button {
                        openWebInstall()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.app")
                            Text("网页直装（备用）")
                        }
                    }
                    .buttonStyle(SGSecondaryButtonStyle())
                    HStack(spacing: 8) {
                        Button {
                            openSideStore()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("打开 SideStore")
                            }
                        }
                        .buttonStyle(SGSecondaryButtonStyle())
                        Button {
                            openShortcuts()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "clock.arrow.2.circlepath")
                                Text("打开快捷指令")
                            }
                        }
                        .buttonStyle(SGSecondaryButtonStyle())
                    }
                    Button {
                        copyRenewalGuide()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.doc")
                            Text("复制自动续签步骤")
                        }
                    }
                    .buttonStyle(SGSecondaryButtonStyle())
                    DisclosureGroup(isExpanded: $showRenewalGuide) {
                        Text(SigningInfo.renewalGuide)
                            .font(.system(size: 12))
                            .foregroundColor(.sgInk)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .padding(.top, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text("查看自动续签完整步骤")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.sgTeal)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(13)
                .background(RoundedRectangle(cornerRadius: 15).fill(Color.white.opacity(0.72)))

                Text("本机定位由 App 内置的虚拟 MFi 外设 + NMEA 注入直接完成：不需要配对文件，也不需要 Shadowrocket/VPN；纯 5G、关闭 Wi‑Fi 均可用。登录松果账号只用于同步收藏。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.sgMuted)
                    .lineSpacing(3)

                if model.localMode {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: model.relocConfirmed ? "checkmark.circle.fill" : (model.relocNeedsRefresh ? "exclamationmark.triangle.fill" : (model.relocRunning ? "circle.dotted" : "circle.dashed")))
                            .foregroundColor(model.relocConfirmed ? .sgTeal : (model.relocNeedsRefresh ? .sgWarn : .sgMuted))
                        Text(model.relocConfirmed ? "外设定位已生效：纯 5G、关闭 Wi‑Fi、App 划掉重开后可继续改" : (model.relocNeedsRefresh ? "需要刷新定位服务：设置 → 隐私与安全性 → 定位服务，关闭约 18 秒后再打开" : (model.relocRunning ? model.relocStatusText : "点「改到此处」启动本机外设定位（无需 Shadowrocket / 配对文件）")))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(model.relocConfirmed ? .sgTeal : (model.relocNeedsRefresh ? .sgWarn : .sgMuted))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.72)))

                    Button {
                        Task { await model.runDiagnostics() }
                    } label: {
                        HStack(spacing: 6) {
                            if model.diagnosticsRunning {
                                ProgressView().scaleEffect(0.7)
                            }
                            Text(model.diagnosticsRunning ? "正在测试本机外设定位…" : "测试本机外设定位")
                        }
                    }
                    .buttonStyle(SGSecondaryButtonStyle())
                    .disabled(model.diagnosticsRunning)

                    if !model.localLog.isEmpty {
                        Text(model.localLog)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.sgInk)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.72)))
                    }
                }

                Button {
                    Task { await model.refresh(silent: false) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text("立即刷新设备与收藏")
                    }
                }
                .buttonStyle(SGSecondaryButtonStyle())

                Button {
                    model.logout()
                    dismiss()
                } label: {
                    Text("退出登录")
                }
                .buttonStyle(SGSecondaryButtonStyle(tint: .sgErr))
            }
            .padding(18)
        }
        .background(Color.sgPaper.ignoresSafeArea())
        .foregroundColor(.sgInk)
        .alert("续签", isPresented: $showRenewalNotice) {
            Button("好", role: .cancel) { }
        } message: {
            Text(renewalNotice)
        }
    }
}

struct SaveFavoriteSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(initialName: String) {
        _name = State(initialValue: String(initialName.prefix(32)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("收藏这个地点")
                    .font(.system(size: 19, weight: .bold))
                Spacer()
                Button("取消") { dismiss() }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.sgTeal)
            }
            if let lat = model.targetLat, let lon = model.targetLon {
                Text(String(format: "%.5f, %.5f", lat, lon))
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundColor(.sgMuted)
            }
            TextField("收藏名，例如：客户门店", text: $name)
                .modifier(SGField())
                .onChange(of: name) { value in
                    if value.count > 32 { name = String(value.prefix(32)) }
                }
            HStack(spacing: 9) {
                Button("取消") { dismiss() }
                    .buttonStyle(SGSecondaryButtonStyle())
                Button {
                    Task {
                        await model.saveFavorite(name: name)
                        if model.errorMessage.isEmpty { dismiss() }
                    }
                } label: {
                    Text(model.savingFavorite ? "保存中…" : "收藏")
                }
                .buttonStyle(SGPrimaryButtonStyle())
                .disabled(model.savingFavorite || name.trimmingCharacters(in: .whitespaces).isEmpty)
                .opacity(model.savingFavorite || name.trimmingCharacters(in: .whitespaces).isEmpty ? 0.6 : 1)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(Color.sgPaper.ignoresSafeArea())
        .foregroundColor(.sgInk)
    }
}

struct CoordinateEditorSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var latText: String
    @State private var lonText: String

    init(initialLat: String, initialLon: String) {
        _latText = State(initialValue: initialLat)
        _lonText = State(initialValue: initialLon)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("精确坐标")
                    .font(.system(size: 19, weight: .bold))
                Spacer()
                Button("取消") { dismiss() }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.sgTeal)
            }
            Text("用于精确定位；平时直接在搜索框搜地点或点地图即可。")
                .font(.system(size: 12.5))
                .foregroundColor(.sgMuted)
                .lineSpacing(2)
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("纬度")
                        .font(.system(size: 11.5))
                        .foregroundColor(.sgMuted)
                    TextField("25.000000", text: $latText)
                        .keyboardType(.numbersAndPunctuation)
                        .font(.system(size: 14, design: .monospaced))
                        .modifier(SGField())
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("经度")
                        .font(.system(size: 11.5))
                        .foregroundColor(.sgMuted)
                    TextField("97.000000", text: $lonText)
                        .keyboardType(.numbersAndPunctuation)
                        .font(.system(size: 14, design: .monospaced))
                        .modifier(SGField())
                }
            }
            Button {
                if model.setManualCoordinate(latText: latText, lonText: lonText) {
                    dismiss()
                }
            } label: {
                Text("在地图上设为目标")
            }
            .buttonStyle(SGPrimaryButtonStyle())
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(Color.sgPaper.ignoresSafeArea())
        .foregroundColor(.sgInk)
    }
}