import SwiftUI
import MapKit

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
            .padding(.vertical, 13)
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
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.86)))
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
            if model.loggedIn {
                MainView()
            } else {
                LoginView()
            }
        }
        .foregroundColor(.sgInk)
        .task { model.startPolling() }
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
                    Text("松果云GPS")
                        .font(.system(size: 26, weight: .bold))
                    Text("云端主控 · USB 桥接 · iPhone 辅助端")
                        .font(.system(size: 13))
                        .foregroundColor(.sgMuted)
                }
                .padding(.top, 28)

                VStack(alignment: .leading, spacing: 13) {
                    Text("登录松果账号")
                        .font(.system(size: 17, weight: .semibold))
                    Text("登录后可查看已连接的 iPhone 并下发改定位/恢复指令；定位由电脑桌面桥通过 USB 执行。")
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

                Text("本应用为自用辅助端，不商用；请配合桌面桥与松果账号使用")
                    .font(.system(size: 11.5))
                    .foregroundColor(.sgMuted)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 20)
            }
            .padding(.horizontal, 18)
        }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 13) {
                header
                accountCard
                devicesCard
                mapCard
                controlCard
                if !model.places.isEmpty { placesCard }
                Text("定位由电脑桌面桥通过 USB 执行；请保持 iPhone 连接电脑并解锁。退出桌面桥后会自动恢复真实定位。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.sgMuted)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 15)
            .padding(.top, 8)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(LinearGradient(colors: [Color.sgTealLight, Color.sgTeal], startPoint: .topLeading, endPoint: .bottomLeading))
                    .frame(width: 38, height: 38)
                Image(systemName: "location.north.fill")
                    .foregroundColor(.white)
                    .font(.system(size: 17, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("松果云GPS")
                    .font(.system(size: 18, weight: .bold))
                Text("iPhone 辅助控制台")
                    .font(.system(size: 11.5))
                    .foregroundColor(.sgMuted)
            }
            Spacer()
            Button {
                model.logout()
            } label: {
                Text("退出")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.sgTeal)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.75)))
                    .overlay(Capsule().stroke(Color.sgTeal.opacity(0.18), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    private var accountCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.sgTealSoft).frame(width: 40, height: 40)
                Image(systemName: "person.fill")
                    .foregroundColor(.sgTeal)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(model.userName.isEmpty ? "松果账号" : model.userName)
                    .font(.system(size: 14.5, weight: .semibold))
                Text(model.userEmail.isEmpty ? model.identifier : model.userEmail)
                    .font(.system(size: 12))
                    .foregroundColor(.sgMuted)
                    .lineLimit(1)
            }
            Spacer()
            if !model.userRole.isEmpty {
                StatusTag(text: model.userRole.uppercased(), color: .sgTeal)
            }
        }
        .sgCard()
    }

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("我的 iPhone")
                    .font(.system(size: 14.5, weight: .semibold))
                if !model.devices.isEmpty {
                    Text("\(model.devices.count) 台")
                        .font(.system(size: 12))
                        .foregroundColor(.sgMuted)
                }
                Spacer()
                Button {
                    Task { await model.refresh(silent: false) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.sgTeal)
                        .padding(7)
                        .background(Circle().fill(Color.sgTealSoft))
                }
                .buttonStyle(.plain)
            }
            if model.devices.isEmpty {
                Text("还没有设备。请在电脑上运行「松果云GPS桥接」并登录同一账号，用 USB 连接 iPhone 后会自动出现在这里。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.sgMuted)
                    .lineSpacing(3)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 9) {
                    ForEach(model.devices) { device in
                        deviceRow(device)
                    }
                }
            }
        }
        .sgCard()
    }

    private func deviceRow(_ device: CloudDevice) -> some View {
        let selected = model.selectedID == device.id
        return Button {
            model.selectDevice(device)
        } label: {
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
                    .fill(selected ? Color.sgTealSoft.opacity(0.75) : Color.white.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(selected ? Color.sgTeal.opacity(0.38) : Color.sgTeal.opacity(0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var mapCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("地图定位")
                    .font(.system(size: 14.5, weight: .semibold))
                Spacer()
                Text(model.selectedStatusText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(model.selectedDevice?.online == true ? .sgOk : .sgMuted)
            }
            Map(coordinateRegion: $model.region, interactionModes: .all, annotationItems: model.pins) { pin in
                MapPin(coordinate: pin.coordinate, tint: .red)
            }
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.sgTeal.opacity(0.12), lineWidth: 1))
            if let d = model.selectedDevice, let p = d.position, p.count >= 2 {
                Text(String(format: "模拟坐标：%.6f, %.6f", p[0], p[1]))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.sgTeal)
            } else if let d = model.selectedDevice, let p = d.desiredPosition, p.count >= 2 {
                Text(String(format: "待执行坐标：%.6f, %.6f", p[0], p[1]))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.sgWarn)
            } else {
                Text("当前没有模拟定位，显示系统真实位置")
                    .font(.system(size: 11.5))
                    .foregroundColor(.sgMuted)
            }
        }
        .sgCard()
    }

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("下发定位")
                .font(.system(size: 14.5, weight: .semibold))
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("纬度")
                        .font(.system(size: 11.5))
                        .foregroundColor(.sgMuted)
                    TextField("25.000000", text: Binding(
                        get: { model.latText },
                        set: { model.latText = $0; model.fieldsEdited = true }
                    ))
                    .keyboardType(.numbersAndPunctuation)
                    .font(.system(size: 14, design: .monospaced))
                    .modifier(SGField())
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("经度")
                        .font(.system(size: 11.5))
                        .foregroundColor(.sgMuted)
                    TextField("97.000000", text: Binding(
                        get: { model.lonText },
                        set: { model.lonText = $0; model.fieldsEdited = true }
                    ))
                    .keyboardType(.numbersAndPunctuation)
                    .font(.system(size: 14, design: .monospaced))
                    .modifier(SGField())
                }
            }
            HStack(spacing: 9) {
                Button {
                    Task { await model.applyLocation() }
                } label: {
                    Text(model.busy ? "下发中…" : "改定位")
                }
                .buttonStyle(SGPrimaryButtonStyle())
                .disabled(model.busy || model.selectedDevice == nil)
                .opacity(model.busy || model.selectedDevice == nil ? 0.55 : 1)

                Button {
                    Task { await model.restoreRealLocation() }
                } label: {
                    Text("恢复真实定位")
                }
                .buttonStyle(SGSecondaryButtonStyle())
                .disabled(model.busy || model.selectedDevice == nil)
                .opacity(model.busy || model.selectedDevice == nil ? 0.55 : 1)
            }
            if !model.errorMessage.isEmpty {
                Text(model.errorMessage)
                    .font(.system(size: 12.5))
                    .foregroundColor(.sgErr)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.sgErr.opacity(0.08)))
            }
            if !model.noticeMessage.isEmpty {
                Text(model.noticeMessage)
                    .font(.system(size: 12.5))
                    .foregroundColor(.sgTeal)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.sgTealSoft.opacity(0.85)))
            }
        }
        .sgCard()
    }

    private var placesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("常用地点")
                .font(.system(size: 14.5, weight: .semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.places) { place in
                        Button {
                            model.fillPlace(place)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(place.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(.sgInk)
                                Text(String(format: "%.4f, %.4f", place.lat, place.lon))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(.sgMuted)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.72)))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.sgTeal.opacity(0.15), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .sgCard()
    }
}