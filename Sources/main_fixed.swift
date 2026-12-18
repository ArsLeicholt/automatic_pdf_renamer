import AppKit
import Foundation
import ServiceManagement

private final class PatternMenuChange: NSObject {
    let folderId: UUID
    let pattern: NamingPattern
    init(folderId: UUID, pattern: NamingPattern) {
        self.folderId = folderId
        self.pattern = pattern
    }
}

class PDFRenamerMenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var folderManager = SimpleFolderManager()
    private var menu: NSMenu!
    // Folder entries are found by tag and the fixed items by reference, so the
    // menu layout can change without index arithmetic going stale.
    private static let folderItemTag = 1001
    private var addFolderMenuItem: NSMenuItem!
    private var statusMenuItem: NSMenuItem!
    private var lastActivityMenuItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        setupMenuBar()
        updateLaunchAtLoginMenuState()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: "PDF Renamer")
            button.image?.size = NSSize(width: 16, height: 16)
            button.image?.isTemplate = true
        }

        setupMenu()
        statusItem.menu = menu
    }

    private func setupMenu() {
        menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        let titleItem = NSMenuItem(title: "Automatic PDF Renamer", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        menu.addItem(NSMenuItem.separator())

        let addFolderItem = NSMenuItem(title: "Add Folder to Monitor…", action: #selector(addFolder), keyEquivalent: "")
        addFolderItem.target = self
        menu.addItem(addFolderItem)
        addFolderMenuItem = addFolderItem

        menu.addItem(NSMenuItem.separator())

        let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)

        let statusLine = NSMenuItem(title: "Status: Ready", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        statusMenuItem = statusLine

        let lastActivity = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        lastActivity.isEnabled = false
        lastActivity.isHidden = true
        menu.addItem(lastActivity)
        lastActivityMenuItem = lastActivity

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Automatic PDF Renamer", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        updateMenu()
    }

    @objc private func addFolder() {
        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = false
        openPanel.message = "Select a folder to monitor for PDF files"
        openPanel.prompt = "Select Folder"

        openPanel.begin { response in
            guard response == .OK, let url = openPanel.url else { return }
            self.folderManager.addFolder(url: url, pattern: .authorTitleJournalYear)
            self.updateMenu()
        }
    }

    private func updateMenu() {
        // Remove the previous folder entries (menu.items is a copy, safe to mutate menu).
        for item in menu.items where item.tag == Self.folderItemTag {
            menu.removeItem(item)
        }

        // List folders directly below "Add Folder to Monitor…", in saved order.
        var insertIndex = menu.index(of: addFolderMenuItem) + 1
        for folder in folderManager.monitoredFolders {
            let folderItem = NSMenuItem(title: "📁 \(folder.url.lastPathComponent)", action: nil, keyEquivalent: "")
            folderItem.tag = Self.folderItemTag
            folderItem.submenu = buildFolderSubmenu(for: folder)
            menu.insertItem(folderItem, at: insertIndex)
            insertIndex += 1
        }

        for missing in folderManager.unavailableFolders {
            let item = NSMenuItem(title: "📁 \(missing.name) (not available)", action: nil, keyEquivalent: "")
            item.tag = Self.folderItemTag
            let submenu = NSMenu()
            let pathItem = NSMenuItem(title: missing.path, action: nil, keyEquivalent: "")
            pathItem.isEnabled = false
            submenu.addItem(pathItem)
            let note = NSMenuItem(title: "Could not be opened at launch; kept for the next launch", action: nil, keyEquivalent: "")
            note.isEnabled = false
            submenu.addItem(note)
            submenu.addItem(NSMenuItem.separator())
            let remove = NSMenuItem(title: "Remove this folder", action: #selector(removeUnavailableFolder(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = missing.id
            submenu.addItem(remove)
            item.submenu = submenu
            menu.insertItem(item, at: insertIndex)
            insertIndex += 1
        }

        let count = folderManager.monitoredFolders.count
        statusMenuItem.title = "Status: Monitoring \(count) folder\(count == 1 ? "" : "s")"

        if let message = folderManager.lastStatusMessage, !message.isEmpty {
            let maxLength = 70
            let shown = message.count > maxLength ? String(message.prefix(maxLength - 1)) + "…" : message
            lastActivityMenuItem.title = "Last: \(shown)"
            lastActivityMenuItem.isHidden = false
        } else {
            lastActivityMenuItem.isHidden = true
        }
    }

    // Rebuild just before the menu is shown, so counts and the last message are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        updateMenu()
        updateLaunchAtLoginMenuState()
    }

    private func buildFolderSubmenu(for folder: SimpleMonitoredFolder) -> NSMenu {
        let submenu = NSMenu()

        let pathItem = NSMenuItem(title: folder.url.path, action: nil, keyEquivalent: "")
        pathItem.isEnabled = false
        submenu.addItem(pathItem)

        let countItem = NSMenuItem(title: "Renamed: \(folder.processedCount)", action: nil, keyEquivalent: "")
        countItem.isEnabled = false
        submenu.addItem(countItem)

        submenu.addItem(NSMenuItem.separator())

        let patternHeader = NSMenuItem(title: "Naming pattern", action: nil, keyEquivalent: "")
        patternHeader.isEnabled = false
        submenu.addItem(patternHeader)

        for pattern in NamingPattern.allCases {
            let item = NSMenuItem(title: "  " + pattern.description, action: #selector(changeFolderPattern(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = PatternMenuChange(folderId: folder.id, pattern: pattern)
            item.state = (folder.namingPattern == pattern) ? .on : .off
            submenu.addItem(item)
        }

        submenu.addItem(NSMenuItem.separator())

        let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(revealFolder(_:)), keyEquivalent: "")
        revealItem.target = self
        revealItem.representedObject = folder.id
        submenu.addItem(revealItem)

        let removeItem = NSMenuItem(title: "Remove this folder", action: #selector(removeFolder(_:)), keyEquivalent: "")
        removeItem.target = self
        removeItem.representedObject = folder.id
        submenu.addItem(removeItem)

        return submenu
    }

    @objc private func changeFolderPattern(_ sender: NSMenuItem) {
        guard let change = sender.representedObject as? PatternMenuChange else { return }
        folderManager.updatePattern(for: change.folderId, to: change.pattern)
        updateMenu()
    }

    @objc private func revealFolder(_ sender: NSMenuItem) {
        guard let folderId = sender.representedObject as? UUID,
              let folder = folderManager.monitoredFolders.first(where: { $0.id == folderId }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder.url])
    }

    @objc private func removeFolder(_ sender: NSMenuItem) {
        guard let folderId = sender.representedObject as? UUID,
              let folder = folderManager.monitoredFolders.first(where: { $0.id == folderId }) else { return }
        folderManager.removeFolder(folder)
        updateMenu()
    }

    @objc private func removeUnavailableFolder(_ sender: NSMenuItem) {
        guard let folderId = sender.representedObject as? UUID else { return }
        folderManager.removeUnavailableFolder(id: folderId)
        updateMenu()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLogin(!isLaunchAtLoginEnabled())
        updateLaunchAtLoginMenuState()
    }

    private func updateLaunchAtLoginMenuState() {
        if let launchItem = menu.item(withTitle: "Launch at Login") {
            launchItem.state = isLaunchAtLoginEnabled() ? .on : .off
        }
    }

    private func isLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else { return }
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            print("Failed to update launch-at-login: \(error)")
        }
    }
}

@main
struct PDFRenamerMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = PDFRenamerMenuBarApp()
        app.delegate = delegate
        app.run()
    }
}
