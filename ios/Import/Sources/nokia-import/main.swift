// The import on the command line, for tests on Linux and macOS:
//   nokia-import scan SOURCE...
//   nokia-import prepare OUT_FOLDER SOURCE... [--replace]
//   nokia-import card CARD.img [SOURCE...]       (SOURCE_DATE_EPOCH sets the serial number of a new card and the dates of the files)
import Foundation
import NokiaImport

#if canImport(Darwin)
let memoryUsageKind = RUSAGE_SELF, memoryUsageUnit = 1 << 20
#else
let memoryUsageKind = RUSAGE_SELF.rawValue, memoryUsageUnit = 1 << 10
#endif

func fail(_ error: Error) -> Never {
    FileHandle.standardError.write(Data("nokia-import: \((error as? ImportError)?.message(in: .current) ?? "\(error)")\n".utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
let replace = arguments.contains("--replace")
arguments.removeAll { $0 == "--replace" }
let command = arguments.isEmpty ? "" : arguments.removeFirst()
let urls = arguments.map { URL(fileURLWithPath: $0) }
do {
    switch command {
    case "scan" where !urls.isEmpty:
        for package in try Scanner.firmware(in: urls) {
            print("\(package.model?.name ?? "?") \(package.rm ?? "?") \(package.version ?? "?")")
            for (part, file) in package.files { print("  \(part.rawValue)  \(file.size)  \(file.path)") }
        }
    case "prepare" where urls.count > 1:
        let package = try Scanner.firmware(in: Array(urls[1...]))[0]
        var last: ImportProgress.Stage?
        let phone = try Importer(folder: urls[0]).run(package, replace: replace, progress: {
            if $0.stage != last { print("\(Int($0.fraction * 100))% \($0.message())") }
            last = $0.stage
        })
        print("\(phone.model.name) \(phone.version ?? ""): \(phone.files.joined(separator: ", "))")
        var usage = rusage()
        if getrusage(.init(memoryUsageKind), &usage) == 0 { print("memory at most \(usage.ru_maxrss / memoryUsageUnit) MB") }
    case "card" where !urls.isEmpty:
        let date = ProcessInfo.processInfo.environment["SOURCE_DATE_EPOCH"].flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:)) ?? Date()
        if !FileManager.default.fileExists(atPath: urls[0].path) {
            try MemoryCard.create(at: urls[0], serial: UInt32(truncatingIfNeeded: Int64(date.timeIntervalSince1970)))
        }
        let card = try MemoryCard(urls[0])
        if urls.count > 1 {
            for file in try Scanner.applications(in: Array(urls[1...])) { try card.add(file, date: date) }
            try card.save()
        }
        for item in card.items { print("\(item.size)  \(item.name)") }
    default:
        print("usage: nokia-import scan SOURCE... | prepare OUT_FOLDER SOURCE... [--replace] | card CARD.img [SOURCE...]")
        exit(2)
    }
} catch {
    fail(error)
}
