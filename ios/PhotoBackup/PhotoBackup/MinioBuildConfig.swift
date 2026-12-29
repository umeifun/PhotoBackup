enum MinioBuildConfig {
    static let endpoint = "http://192.168.31.111:9000"
    static let bucket = "iphone-backup"
    static let prefix = "photos"
    static let region = "us-east-1"
    static let serverURL = "http://192.168.31.245:8787"

    // The release workflow overwrites the secrets from GitHub Actions before
    // building. Keep them empty in source control.
    static let accessKey = ""
    static let secretKey = ""
    static let serverToken = ""
}
