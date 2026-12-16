import SwiftUI
import LocalAuthentication

/// Khoá app bằng Face ID / Touch ID / mật mã máy
final class AppLock: ObservableObject {
    static let key = "appLock"
    @Published var locked = false
    private var authenticating = false

    var enabled: Bool { UserDefaults.standard.bool(forKey: AppLock.key) }

    static var biometryName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return "mật mã máy"
        }
    }

    func lockIfNeeded() {
        if enabled { locked = true }
    }

    func unlock() {
        guard locked, !authenticating else { return }
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            // Máy không đặt mật mã: không thể khoá, mở luôn
            locked = false
            return
        }
        authenticating = true
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Mở khoá Quản Lý Tệp") { ok, _ in
            DispatchQueue.main.async {
                self.authenticating = false
                if ok { self.locked = false }
            }
        }
    }

    /// Xác thực trước khi bật khoá, để chắc chắn người dùng mở được
    static func verify(_ done: @escaping (Bool) -> Void) {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            done(false)
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Bật khoá cho Quản Lý Tệp") { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }
}

struct LockScreen: View {
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(Color.accentColor)
                Text("Quản Lý Tệp đã khoá")
                    .font(.title3.bold())
                Button {
                    onUnlock()
                } label: {
                    Label("Mở khoá bằng \(AppLock.biometryName)", systemImage: "faceid")
                        .bold()
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
    }
}
