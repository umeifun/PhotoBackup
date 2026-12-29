enum MinioBuildConfig {
    static let endpoint = "http://192.168.31.111:9000"
    static let bucket = "iphone-backup"
    static let prefix = "photos"
    static let region = "us-east-1"
    // The release workflow overwrites these two values from GitHub Actions secrets
    // before building. Keep them empty in source control.
    static let accessKey = ""
    static let secretKey = ""
}
