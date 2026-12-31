/// PolyGate 应用包标识常量，供更新能力判定与下载包校验共用。
public enum PolyGateAppIdentity {
    /// 正式应用包的 `CFBundleIdentifier`，必须与 `Support/Info.plist` 保持一致。
    public static let bundleIdentifier = "dev.polygate.app"
}
