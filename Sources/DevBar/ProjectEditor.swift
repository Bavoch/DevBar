import AppKit

@MainActor
enum ProjectEditor {
    static func add(path: String? = nil) -> SavedProject? {
        guard let directory = path ?? chooseDirectory() else { return nil }
        guard let config = ProjectStore.detectedProject(directory) else {
            let alert = NSAlert()
            alert.messageText = "未找到可用的启动方式"
            alert.informativeText = "请选择包含开发入口的项目目录。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return nil
        }
        return config
    }

    private static func chooseDirectory() -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.title = "添加项目"
        picker.prompt = "添加"
        picker.message = "选择项目文件夹，DevBar 会识别本地启动方式。"
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let url = picker.url else { return nil }
        return url.resolvingSymlinksInPath().path
    }
}
