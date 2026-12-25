// Local post-build check for Xcode's compiled strings and vector resources.
import AppKit
import Foundation

enum PayloadError: Error {
    case missing(String)
    case mismatched(String)
}

func strings(_ url: URL) throws -> [String: String] {
    let data = try Data(contentsOf: url)
    guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] else {
        throw PayloadError.missing(url.lastPathComponent)
    }
    return values
}

func verify(source: URL, built: URL) throws {
    let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
    let artwork = files.filter { $0.pathExtension == "svg" && $0.lastPathComponent.hasPrefix("fdk-") }
    let languages = files.filter { $0.pathExtension == "lproj" }
    guard !artwork.isEmpty, !languages.isEmpty else { throw PayloadError.missing("interface resources") }
    for file in artwork {
        let copy = built.appendingPathComponent(file.lastPathComponent)
        guard try Data(contentsOf: copy) == Data(contentsOf: file),
              let image = NSImage(contentsOf: copy), image.isValid else {
            throw PayloadError.mismatched(file.lastPathComponent)
        }
    }
    for language in languages {
        let name = language.lastPathComponent
        let copied = built.appendingPathComponent(name, isDirectory: true)
        let expected = try strings(language.appendingPathComponent("Localizable.strings"))
        let packaged = try strings(copied.appendingPathComponent("Localizable.strings"))
        guard expected == packaged, let bundle = Bundle(url: copied) else { throw PayloadError.mismatched(name) }
        for (key, value) in expected {
            guard !value.isEmpty, bundle.localizedString(forKey: key, value: "\u{E000}", table: nil) == value else {
                throw PayloadError.mismatched("\(name) \(key)")
            }
        }
    }
    print("Verified \(languages.count) localization bundles and \(artwork.count) illustrations")
}

do {
    guard CommandLine.arguments.count == 3 else { throw PayloadError.missing("source and built resources") }
    try verify(source: URL(fileURLWithPath: CommandLine.arguments[1]), built: URL(fileURLWithPath: CommandLine.arguments[2]))
} catch {
    FileHandle.standardError.write(Data("Interface verification failed: \(error)\n".utf8))
    exit(1)
}
