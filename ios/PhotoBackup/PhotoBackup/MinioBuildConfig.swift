enum MinioBuildConfig {
    static let serverURL = "http://192.168.31.245:8787"

    // The release workflow overwrites this from GitHub Actions before building.
    // Keep it empty in source control.
    static let serverToken = ""
}
