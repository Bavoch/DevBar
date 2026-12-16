import AppKit

struct AppInfo {
    static var resources: Bundle {
        Bundle.main.url(forResource: "DevBar_DevBar", withExtension: "bundle")
            .flatMap { Bundle(url: $0) } ?? Bundle.module
    }
    static let name = "DevBar"
    static let summary = "在菜单栏运行、打开和停止本地项目。"
    static let copyright = "© 2026 Bavoch"
    static let links: [(title: String, url: URL)] = [
        ("官网", URL(string: "https://bavoch.github.io/DevBar/")!),
        ("源码", URL(string: "https://github.com/Bavoch/DevBar")!),
        ("问题反馈", URL(string: "https://github.com/Bavoch/DevBar/issues")!),
        ("MIT 许可证", URL(string: "https://github.com/Bavoch/DevBar/blob/main/LICENSE")!)
    ]

    let releaseVersion: String?
    let buildNumber: String?

    init(dictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        func value(_ key: String) -> String? {
            guard let text = (dictionary[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        }
        releaseVersion = value("DevBarReleaseVersion") ?? value("CFBundleShortVersionString")
        buildNumber = value("CFBundleVersion")
    }

    var commandLineVersion: String {
        "\(Self.name) \(releaseVersion ?? "development") (\(buildNumber ?? "unpackaged"))"
    }

    @MainActor
    func aboutOptions() -> [NSApplication.AboutPanelOptionKey: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3
        let content = Self.summary + "\n\n" + Self.links.dropLast().map(\.title).joined(separator: "  ·  ")
            + "\n\n" + Self.copyright + " · " + Self.links.last!.title
        let credits = NSMutableAttributedString(string: content, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ])
        for link in Self.links {
            credits.addAttributes([.link: link.url, .foregroundColor: NSColor.linkColor],
                                  range: (content as NSString).range(of: link.title))
        }
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: Self.name,
            .applicationVersion: releaseVersion ?? "开发版",
            .version: buildNumber ?? "",
            .credits: NSAttributedString(attributedString: credits)
        ]
        if let icon = Self.resources.url(forResource: "AppIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:)) {
            options[.applicationIcon] = icon
        }
        return options
    }

    @MainActor
    static func verify() {
        let development = AppInfo(dictionary: [:])
        let options = development.aboutOptions()
        precondition(options[.applicationIcon] is NSImage, "About must use the bundled product icon in development and packaged apps")
        precondition(development.commandLineVersion == "DevBar development (unpackaged)")
        precondition(options[.applicationVersion] as? String == "开发版" && options[.version] as? String == "")
        let release = AppInfo(dictionary: ["DevBarReleaseVersion": "0.16.1-rc.3", "CFBundleShortVersionString": "0.16.1", "CFBundleVersion": "37"])
        precondition(release.commandLineVersion == "DevBar 0.16.1-rc.3 (37)")
        precondition(release.aboutOptions()[.applicationVersion] as? String == "0.16.1-rc.3")
        let fallback = AppInfo(dictionary: ["DevBarReleaseVersion": "  ", "CFBundleShortVersionString": "1.2.3"])
        precondition(fallback.releaseVersion == "1.2.3")
        let credits = options[.credits] as! NSAttributedString
        for link in links {
            let range = (credits.string as NSString).range(of: link.title)
            precondition(range.location != NSNotFound && credits.attribute(.link, at: range.location, effectiveRange: nil) as? URL == link.url)
        }
        precondition(credits.string.contains(summary) && credits.string.contains(copyright))
        print("PASS: About content, native links, development/release version metadata and matching CLI version")
    }
}
