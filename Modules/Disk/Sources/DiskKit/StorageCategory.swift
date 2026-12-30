/// Each directory has one category. Its direct files use the same category.
public enum StorageCategory: String, CaseIterable, Sendable {
    case applications = "Applications"
    case appData = "App data & containers"
    case dependencies = "Project dependencies"
    case builds = "Build products"
    case xcode = "Xcode & simulators"
    case git = "Git data"
    case homebrew = "Homebrew"
    case caches = "Caches & temporary files"
    case models = "Local AI models"
    case virtualMachines = "Docker & virtual machines"
    case downloads = "Downloads"
    case documents = "Documents & desktop"
    case cloud = "Cloud storage"
    case media = "Photos & media"
    case trash = "Trash"
    case system = "System"
    case other = "Other"

    public var symbol: String {
        switch self {
        case .applications: "app"
        case .appData: "archivebox"
        case .dependencies: "shippingbox"
        case .builds: "hammer"
        case .xcode: "wrench.and.screwdriver"
        case .git: "arrow.triangle.branch"
        case .homebrew: "mug"
        case .caches: "clock.arrow.circlepath"
        case .models: "brain"
        case .virtualMachines: "desktopcomputer"
        case .downloads: "arrow.down.circle"
        case .documents: "doc.on.doc"
        case .cloud: "icloud"
        case .media: "photo.on.rectangle"
        case .trash: "trash"
        case .system: "gearshape"
        case .other: "folder"
        }
    }

    /// Pass the normalized display path and the result for its parent, starting with .other.
    public static func classify(directory path: String, home: String, parent: StorageCategory) -> StorageCategory {
        // Keep complete trees together, including embedded apps and dependencies.
        switch parent {
        case .applications, .dependencies, .builds, .xcode, .git, .homebrew, .models,
             .virtualMachines, .trash:
            return parent
        default:
            break
        }

        if let relative = homePath(path, home: home) {
            switch relative {
            case "": return .other
            case "/.Trash": return .trash
            case "/Downloads": return .downloads
            case "/Desktop", "/Documents": return .documents
            case "/Pictures", "/Movies", "/Music": return .media
            case "/Library/CloudStorage", "/Library/Mobile Documents": return .cloud
            case "/.ollama/models", "/.lmstudio/models", "/.cache/lm-studio/models",
                 "/.cache/huggingface/hub", "/.cache/huggingface/transformers",
                 "/Library/Application Support/LM Studio/models",
                 "/Library/Application Support/com.nomic-ai.gpt4all":
                return .models
            case "/.docker", "/.colima", "/.lima", "/.orbstack", "/VirtualBox VMs",
                 "/Library/Containers/com.docker.docker", "/Library/Group Containers/group.com.docker",
                 "/Library/Application Support/Docker Desktop":
                return .virtualMachines
            case "/.cache", "/.npm", "/.gradle/caches", "/.cargo/registry", "/.m2/repository":
                return .caches
            default:
                if let category = libraryCategory(relative) { return category }
            }
        } else {
            switch path {
            case "/.Trashes": return .trash
            case "/System", "/Library", "/private", "/usr", "/bin", "/sbin", "/etc",
                 "/.Spotlight-V100", "/.fseventsd", "/.DocumentRevisions-V100":
                return .system
            case "/System/Applications": return .applications
            case "/opt/homebrew", "/usr/local/Homebrew", "/usr/local/Cellar", "/usr/local/Caskroom":
                return .homebrew
            case "/private/tmp", "/private/var/tmp", "/private/var/folders": return .caches
            case "/private/var/lib/docker": return .virtualMachines
            default:
                if let category = libraryCategory(path[...]) { return category }
            }
        }

        if parent == .caches { return parent }
        if path.hasSuffix(".app") { return .applications }
        if path.hasSuffix(".photoslibrary") { return .media }
        if path.hasSuffix(".pvm") || path.hasSuffix(".vmwarevm") || path.hasSuffix(".utm") {
            return .virtualMachines
        }

        // Avoid treating app internals or system folders as project output.
        guard parent != .appData, parent != .system, parent != .media,
              let separator = path.lastIndex(of: "/") else { return parent }
        switch path[path.index(after: separator)...] {
        case ".git": return .git
        case "node_modules", ".venv", "venv", "Pods", "Carthage", "vendor", ".pnpm-store":
            return .dependencies
        case ".build", ".next", ".nuxt", "build", "dist", "target", "__pycache__":
            return .builds
        case ".cache", ".turbo", ".parcel-cache": return .caches
        default: return parent
        }
    }

    private static func libraryCategory(_ path: Substring) -> StorageCategory? {
        switch path {
        case "/Applications": .applications
        case "/Library/Application Support", "/Library/Containers", "/Library/Group Containers":
            .appData
        case "/Library/Developer/Xcode", "/Library/Developer/CoreSimulator",
             "/Library/Developer/CommandLineTools", "/Library/Developer/XCTestDevices":
            .xcode
        case "/Library/Caches": .caches
        default: nil
        }
    }

    // Match the supplied home and other local accounts without splitting the full path.
    private static func homePath(_ path: String, home: String) -> Substring? {
        if !home.isEmpty, path.utf8.starts(with: home.utf8) {
            let end = path.utf8.index(path.startIndex, offsetBy: home.utf8.count)
            if end == path.endIndex || path.utf8[end] == UInt8(ascii: "/") { return path[end...] }
        }
        guard path.hasPrefix("/Users/") else { return nil }
        let account = path.dropFirst("/Users/".count)
        guard let separator = account.firstIndex(of: "/") else { return "" }
        return account[separator...]
    }
}
