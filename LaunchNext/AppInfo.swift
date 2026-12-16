import Foundation
import AppKit
import CoreServices

struct AppInfo: Identifiable, Equatable, Hashable {
    let name: String
    let icon: NSImage
    let url: URL
    var category: AppCategory = .other

    static let transparentPlaceholderIcon: NSImage = {
        let size = NSSize(width: 1, height: 1)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }()

    // 使用应用路径作为稳定唯一标识
    var id: String { url.path }

    static func == (lhs: AppInfo, rhs: AppInfo) -> Bool {
        lhs.url == rhs.url
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url.path)
    }

    // MARK: - 名称解析缓存
    // Bundle 解析与 InfoPlist.strings 读取是扫描阶段的主要开销。
    // 同一路径在 bundle 修改时间未变时，直接复用上一次的解析结果。
    private struct NameCacheEntry {
        let modificationDate: Date?
        let localizedName: String
        let englishName: String
        let category: AppCategory
    }

    private static let nameCacheLock = NSLock()
    nonisolated(unsafe) private static var nameCache: [String: NameCacheEntry] = [:]

    private static func bundleModificationDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private static func cachedNames(for url: URL, modificationDate: Date?) -> NameCacheEntry? {
        nameCacheLock.lock()
        defer { nameCacheLock.unlock() }
        guard let entry = nameCache[url.path], entry.modificationDate == modificationDate else { return nil }
        return entry
    }

    private static func storeNames(_ entry: NameCacheEntry, for url: URL) {
        nameCacheLock.lock()
        nameCache[url.path] = entry
        nameCacheLock.unlock()
    }

    // MARK: - 创建 AppInfo
    static func from(url: URL, preferredName: String? = nil, customTitle: String? = nil, loadIcon: Bool = true) -> AppInfo {
        let fallbackName = normalizeCandidate(url.deletingPathExtension().lastPathComponent)

        let localizedName: String
        let englishName: String
        let category: AppCategory
        // preferredName 会参与英文名推断，带值时跳过缓存
        let modificationDate = bundleModificationDate(of: url)
        if preferredName == nil,
           let cached = cachedNames(for: url, modificationDate: modificationDate) {
            localizedName = cached.localizedName
            englishName = cached.englishName
            category = cached.category
        } else {
            let bundle = Bundle(url: url)
            localizedName = localizedAppName(for: url,
                                             preferredName: preferredName,
                                             fallbackName: fallbackName,
                                             bundle: bundle)
            englishName = englishAppName(preferredName: preferredName,
                                         fallbackName: fallbackName,
                                         bundle: bundle)
            category = resolveCategory(bundle?.infoDictionary?["LSApplicationCategoryType"] as? String,
                                       url: url)
            if preferredName == nil {
                storeNames(NameCacheEntry(modificationDate: modificationDate,
                                          localizedName: localizedName,
                                          englishName: englishName,
                                          category: category),
                           for: url)
            }
        }

        let shouldUseLocalized = shouldUseLocalizedTitles()
        let chosenName = shouldUseLocalized ? localizedName : englishName
        let icon: NSImage
        if loadIcon {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = transparentPlaceholderIcon
        }

        if let override = normalizedCustomTitle(customTitle) {
            return AppInfo(name: override, icon: icon, url: url, category: category)
        }

        return AppInfo(name: chosenName, icon: icon, url: url, category: category)
    }

    // Renames and background scan results must display the same override.
    static func normalizedCustomTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let normalized = normalizeCandidate(title)
        return normalized.isEmpty ? nil : normalized
    }

    /// LSApplicationCategoryType 缺失时按安装位置与系统应用名做保守归类，其余进入「其他」。
    private static func resolveCategory(_ rawValue: String?, url: URL) -> AppCategory {
        if let rawValue, !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AppCategory.from(plistValue: rawValue)
        }
        if url.path.contains("/Applications/Utilities/") {
            return .utilities
        }
        let baseName = url.deletingPathExtension().lastPathComponent
        if let hinted = systemAppCategoryHints[baseName] {
            return hinted
        }
        if baseName == "Xcode" {
            return .developerTools
        }
        return .other
    }

    /// 系统自带应用多数未声明 LSApplicationCategoryType，用固定表补齐常见项。
    private static let systemAppCategoryHints: [String: AppCategory] = [
        "Calculator": .utilities,
        "Clock": .utilities,
        "Passwords": .utilities,
        "Terminal": .developerTools,
        "System Settings": .utilities,
        "Launchpad": .utilities,
        "iPhone Mirroring": .utilities,
        "Photos": .photoVideo,
        "Photo Booth": .photoVideo,
        "Music": .music,
        "Podcasts": .music,
        "Weather": .weather,
        "Stocks": .finance,
        "FindMy": .navigation,
        "Maps": .navigation,
        "Home": .lifestyle,
        "Journal": .lifestyle,
        "Books": .books,
        "News": .news,
        "Mail": .productivity,
        "Calendar": .productivity,
        "Reminders": .productivity,
        "Notes": .productivity,
        "Shortcuts": .productivity,
        "Preview": .productivity,
        "Messages": .socialNetworking,
        "FaceTime": .socialNetworking,
        "Image Playground": .graphicsDesign,
        "Tips": .education,
        "Playgrounds": .education
    ]

    // MARK: - 获取本地化应用名
    private static func localizedAppName(for url: URL,
                                         preferredName: String?,
                                         fallbackName: String,
                                         bundle: Bundle?) -> String {
        var resolvedName: String? = nil

        func consider(_ rawValue: String?, source: String) {
            guard let rawValue = rawValue else {
                return
            }
            let normalized = normalizeCandidate(rawValue)
            if normalized.isEmpty {
                return
            }
            guard resolvedName == nil else { return }
            if normalized != fallbackName {
                resolvedName = normalized
            }
        }

        if let bundle {
            consider(bundlePreferredDisplayName(bundle), source: "BundlePreferredDisplayName")
        }

        return resolvedName ?? fallbackName
    }

    private static func englishAppName(preferredName: String?,
                                       fallbackName: String,
                                       bundle: Bundle?) -> String {
        var candidates: [String] = []

        if let bundle {
            let englishLocales = ["en", "en-US", "en-GB"]
            for locale in englishLocales {
                guard let path = bundle.path(forResource: "InfoPlist",
                                             ofType: "strings",
                                             inDirectory: nil,
                                             forLocalization: locale),
                      let dict = NSDictionary(contentsOfFile: path) as? [String: String] else { continue }
                var found = false
                for key in ["CFBundleDisplayName", "CFBundleName"] {
                    if let value = dict[key], !value.isEmpty {
                        candidates.append(value)
                        found = true
                    }
                }
                // 拿到英文名就不再读后面的 locale：扫描 159 个应用时，
                // 每个 bundle 少读一到两个 plist 文件，内存与 IO 都省一半。
                if found { break }
            }

            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let value = bundle.infoDictionary?[key] as? String, !value.isEmpty {
                    candidates.append(value)
                }
            }
        }

        if let preferredName, !preferredName.isEmpty {
            candidates.append(preferredName)
        }

        for raw in candidates {
            let normalized = normalizeCandidate(raw)
            if !normalized.isEmpty {
                return normalized
            }
        }

        return fallbackName
    }

    private static func shouldUseLocalizedTitles() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "useLocalizedThirdPartyTitles") == nil {
            return true
        }
        return defaults.bool(forKey: "useLocalizedThirdPartyTitles")
    }

    private static func normalizeCandidate(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".app") {
            trimmed = String(trimmed.dropLast(4))
        }
        return trimmed
    }

    private static func bundlePreferredDisplayName(_ bundle: Bundle) -> String? {
        let preferredLocales = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: userPreferredLanguages())
        if let chosen = preferredLocales.first,
           let lprojPath = bundle.path(forResource: chosen, ofType: "lproj"),
           let localizedBundle = Bundle(path: lprojPath),
           let stringsPath = localizedBundle.path(forResource: "InfoPlist", ofType: "strings"),
           let dict = NSDictionary(contentsOfFile: stringsPath) as? [String: String] {
            if let displayName = dict["CFBundleDisplayName"], !displayName.isEmpty {
                return displayName
            }
            if let bundleName = dict["CFBundleName"], !bundleName.isEmpty {
                return bundleName
            }
        }

        if let localizedInfo = bundle.localizedInfoDictionary {
            if let displayName = localizedInfo["CFBundleDisplayName"] as? String, !displayName.isEmpty {
                return displayName
            }
            if let bundleName = localizedInfo["CFBundleName"] as? String, !bundleName.isEmpty {
                return bundleName
            }
        }

        return nil
    }

    private static func userPreferredLanguages() -> [String] {
        if let languages = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String], !languages.isEmpty {
            return languages
        }
        return Locale.preferredLanguages
    }
}
