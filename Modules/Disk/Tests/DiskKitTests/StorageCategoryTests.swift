import AppKit
import XCTest
import DiskKit

final class StorageCategoryTests: XCTestCase {
    // Walk directories in the same order as the scanner, passing down each result.
    private func category(_ path: String, home: String = "/Users/me") -> StorageCategory {
        var current = ""
        var parent = StorageCategory.other
        for name in path.split(separator: "/") {
            current += "/" + name
            parent = .classify(directory: current, home: home, parent: parent)
        }
        return parent
    }

    func testHomeLocationsForAllAccounts() {
        for home in ["/Users/me", "/Users/other", "/Users/José", "/Volumes/Work/Home"] {
            let supplied = home.hasPrefix("/Users/") ? "/Users/me" : home
            XCTAssertEqual(category(home + "/Downloads/archive", home: supplied), .downloads)
            XCTAssertEqual(category(home + "/Desktop/Notes", home: supplied), .documents)
            XCTAssertEqual(category(home + "/Documents/Tax", home: supplied), .documents)
            XCTAssertEqual(category(home + "/Pictures/Trips", home: supplied), .media)
            XCTAssertEqual(category(home + "/Movies", home: supplied), .media)
            XCTAssertEqual(category(home + "/Music", home: supplied), .media)
            XCTAssertEqual(category(home + "/Library/CloudStorage/Provider", home: supplied), .cloud)
            XCTAssertEqual(category(home + "/Library/Containers/com.example", home: supplied), .appData)
            XCTAssertEqual(category(home + "/.Trash/Editor.app/Contents", home: supplied), .trash)
        }
    }

    func testAppAndSystemLocations() {
        XCTAssertEqual(category("/Applications/Foo.app/Contents/Resources/node_modules"), .applications)
        XCTAssertEqual(category("/Users/me/Downloads/Editor.app/Contents/Helpers"), .applications)
        XCTAssertEqual(category("/Library/Application Support/Vendor/Helper.app/Contents"), .applications)
        XCTAssertEqual(category("/Library/Application Support/Vendor/dist"), .appData)
        XCTAssertEqual(category("/Users/me/Library/Group Containers/group.example/Data"), .appData)
        XCTAssertEqual(category("/Library/Caches/vendor/build"), .caches)
        XCTAssertEqual(category("/private/var/folders/abc"), .caches)
        XCTAssertEqual(category("/private/var/db"), .system)
        XCTAssertEqual(category("/System/Library/Frameworks"), .system)
        XCTAssertEqual(category("/.Trashes/501/node_modules"), .trash)
    }

    func testDeveloperDirectoriesOverrideGeneralLocationsAndKeepTheirContents() {
        let project = "/Users/me/Documents/Project/"
        XCTAssertEqual(category(project + "node_modules/pkg/dist"), .dependencies)
        XCTAssertEqual(category(project + ".venv/lib/__pycache__"), .dependencies)
        XCTAssertEqual(category(project + ".build/checkouts/package/.git"), .builds)
        XCTAssertEqual(category(project + ".next/cache"), .builds)
        XCTAssertEqual(category(project + "target/debug/build"), .builds)
        XCTAssertEqual(category(project + ".git/objects/pack"), .git)
        XCTAssertEqual(category("/Users/me/Library/Developer/Xcode/DerivedData/App/Build"), .xcode)
        XCTAssertEqual(category("/Library/Developer/CoreSimulator/Devices/Simulator.app"), .xcode)
        XCTAssertEqual(category("/Users/me/Library/Caches/Homebrew"), .caches)
        XCTAssertEqual(category("/Users/me/.npm/_cacache"), .caches)
        XCTAssertEqual(category("/opt/homebrew/Cellar/node/node_modules"), .homebrew)
        XCTAssertEqual(category("/usr/local/Cellar/git"), .homebrew)
    }

    func testModelAndVirtualMachineStorage() {
        XCTAssertEqual(category("/Users/me/.ollama/models/blobs"), .models)
        XCTAssertEqual(category("/Users/me/.lmstudio/models/vendor"), .models)
        XCTAssertEqual(category("/Users/other/.cache/huggingface/hub/models--example"), .models)
        XCTAssertEqual(category("/Users/me/.cache/huggingface/datasets"), .caches)
        XCTAssertEqual(category("/Users/me/Library/Application Support/LM Studio/models"), .models)
        XCTAssertEqual(category("/Users/me/Library/Containers/com.docker.docker/Data/vms/0"), .virtualMachines)
        XCTAssertEqual(category("/Users/me/.colima/default"), .virtualMachines)
        XCTAssertEqual(category("/Users/me/Documents/Parallels/Test.pvm/Snapshots"), .virtualMachines)
        XCTAssertEqual(category("/Users/me/Library/Containers/com.utmapp.UTM/Data/VM.utm"), .virtualMachines)
    }

    func testNamesAndPathsMustMatchAtBoundaries() {
        for path in [
            "/Users/me/Downloads-old", "/Users/me/Work/Downloads", "/Users/me/Work/models",
            "/Users/me/Work/Library/Caches", "/Users/me/.ollama/models-old", "/Users/me/Work/docker",
            "/Users/me/Work/.github", "/Users/me/Work/node_modules-old", "/Applications-old",
            "/opt/homebrew-old", "/opt/Editor.app.backup", "/Users/me/Work/building"
        ] {
            XCTAssertEqual(category(path), .other, path)
        }
        XCTAssertEqual(category("/Volumes/Home2/Documents", home: "/Volumes/Home"), .other)
        XCTAssertEqual(category("/Users/me/Library/Containers/com.docker.docker.helper"), .appData)
        XCTAssertEqual(category("/Users/me/Documents/Archive/.Trash"), .documents)
        XCTAssertEqual(StorageCategory.classify(directory: "/", home: "/Users/me", parent: .other), .other)
    }

    func testAccountNamesDoNotClassifyTheEntireHome() {
        XCTAssertEqual(category("/Users/build/Documents"), .documents)
        XCTAssertEqual(category("/Users/vendor/Downloads", home: "/Users/vendor"), .downloads)
        XCTAssertEqual(category("/Volumes/Équipe/target/Music", home: "/Volumes/Équipe/target"), .media)
    }

    func testDisplayNamesAndSymbols() {
        for category in StorageCategory.allCases {
            XCTAssertFalse(category.rawValue.isEmpty)
            XCTAssertNotNil(NSImage(systemSymbolName: category.symbol, accessibilityDescription: nil), category.symbol)
        }
    }
}
