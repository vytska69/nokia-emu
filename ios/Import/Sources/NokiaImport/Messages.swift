import Foundation

/// The languages of the messages: Lithuanian, and English for everyone else.
public enum Language: Sendable {
    case lithuanian, english

    /// The first language of the device.
    public static var current: Language {
        (Locale.preferredLanguages.first ?? "").lowercased().hasPrefix("lt") ? .lithuanian : .english
    }

    func pick(_ lt: String, _ en: String) -> String { self == .lithuanian ? lt : en }
}

public enum ImportError: Error, Equatable, LocalizedError {
    case cancelled
    case noFirmware
    case missingPart(FirmwarePart)
    /// The files among which nothing chooses
    case severalVariants([String])
    case unknownModel(String)                   // name of the core file
    case unsupportedModel(String)               // "RM-123"
    case notDownloaded(String)                  // a file that is still only in iCloud
    case unreadable(String)
    case notFirmwareFile(String)
    case damaged(String)
    case archiveUnsupported(String)
    case archiveEncrypted(String)
    case alreadyPrepared
    case noSpace(neededMegabytes: Int)
    case write(String)
    case notMemoryCard
    case cardFull(String)
    case cardFolderFull
    case cardNameIsFolder(String)
    case cardNameTooLong(String)

    public var errorDescription: String? { message(in: .current) }

    public func message(in language: Language) -> String {
        switch self {
        case .cancelled:
            return language.pick("Atšaukta.", "Cancelled.")
        case .noFirmware:
            return language.pick("Čia nėra telefono programinės įrangos. Reikia aplanko arba ZIP failo, kuriame yra „core“, „rofs2“ ir „rofs3“ failai su galūne .fpsx.",
                                 "There is no phone firmware here. Choose the folder or ZIP file that holds the core, rofs2 and rofs3 files ending in .fpsx.")
        case .missingPart(let part):
            return language.pick("Programinė įranga nepilna: trūksta failo „\(part.rawValue)“ su galūne .fpsx.",
                                 "The firmware is incomplete: the \(part.rawValue) file ending in .fpsx is missing.")
        case .severalVariants(let files):
            let names = files.joined(separator: ", ")
            return language.pick("Čia yra kelių regionų arba operatorių failai: \(names). Pasirinkite visą aplanką, kuriame yra ir vienas .vpl failas, skirtas jūsų telefonui, arba palikite tik vieną iš šių failų.",
                                 "Here are files for several regions or operators: \(names). Choose the whole folder that also holds one .vpl file, the one for your phone, or leave only one of these files.")
        case .unknownModel(let file):
            return language.pick("Iš failo pavadinimo neaišku, kuris tai telefonas: \(file).",
                                 "The file name does not say which phone this is: \(file).")
        case .unsupportedModel(let rm):
            return language.pick("Šis telefonas (\(rm)) nepalaikomas. Tinka Nokia C5-00 (RM-645) ir Nokia E52 (RM-469).",
                                 "This phone (\(rm)) is not supported. The Nokia C5-00 (RM-645) and the Nokia E52 (RM-469) are.")
        case .notDownloaded(let file):
            return language.pick("Failas dar neatsiųstas iš „iCloud“: \(file). Atsisiųskite jį programoje „Failai“ ir bandykite dar kartą.",
                                 "This file has not been downloaded from iCloud yet: \(file). Download it in the Files app and try again.")
        case .unreadable(let file):
            return language.pick("Nepavyko perskaityti failo: \(file).", "This file cannot be read: \(file).")
        case .notFirmwareFile(let file):
            return language.pick("Tai ne Nokia programinės įrangos failas: \(file).", "This is not a Nokia firmware file: \(file).")
        case .damaged(let file):
            return language.pick("Failas sugadintas arba atsiųstas ne visas: \(file). Atsisiųskite jį iš naujo.",
                                 "This file is damaged or was not downloaded completely: \(file). Download it again.")
        case .archiveUnsupported(let file):
            return language.pick("Šio archyvo atidaryti nepavyksta: \(file). Išpakuokite jį arba supakuokite į ZIP.",
                                 "This archive cannot be opened: \(file). Unpack it, or pack the files as ZIP.")
        case .archiveEncrypted(let file):
            return language.pick("Archyvas apsaugotas slaptažodžiu: \(file).", "This archive is protected with a password: \(file).")
        case .alreadyPrepared:
            return language.pick("Šis telefonas jau paruoštas. Paruošus iš naujo, viskas, kas jame įrašyta, bus ištrinta.",
                                 "This phone is already prepared. Preparing it again erases everything stored in it.")
        case .noSpace(let megabytes):
            return language.pick("Nepakanka vietos. Reikia bent \(megabytes) MB laisvos vietos.",
                                 "There is not enough space. At least \(megabytes) MB must be free.")
        case .write(let file):
            return language.pick("Nepavyko įrašyti failo: \(file).", "This file cannot be written: \(file).")
        case .notMemoryCard:
            return language.pick("Atminties kortelės failas netinkamas arba sugadintas.", "The memory card file is not valid or is damaged.")
        case .cardFull(let file):
            return language.pick("Atminties kortelėje nepakanka vietos failui: \(file).", "There is no room on the memory card for \(file).")
        case .cardFolderFull:
            return language.pick("Pagrindiniame atminties kortelės aplanke per daug failų.", "The main folder of the memory card holds too many files.")
        case .cardNameIsFolder(let name):
            return language.pick("Kortelėje jau yra aplankas tokiu pavadinimu: \(name).", "The card already has a folder with this name: \(name).")
        case .cardNameTooLong(let name):
            return language.pick("Failo pavadinimas netinka arba per ilgas: \(name).", "The file name is not usable or too long: \(name).")
        }
    }
}

/// What the import is doing now. `fraction` goes from 0 to 1 over the whole import.
public struct ImportProgress: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case searching, erasing, reading(FirmwarePart), system, radio, finishing
    }
    public let stage: Stage
    public let fraction: Double

    public init(stage: Stage, fraction: Double) {
        self.stage = stage
        self.fraction = fraction
    }

    public func message(in language: Language = .current) -> String {
        switch stage {
        case .searching: return language.pick("Ieškoma programinės įrangos", "Looking for the firmware")
        case .erasing: return language.pick("Ruošiama telefono atmintis", "Preparing the phone's memory")
        case .reading(.core): return language.pick("Skaitoma pagrindinė sistema", "Reading the main system")
        case .reading(.rofs2): return language.pick("Skaitomas kalbų paketas", "Reading the language pack")
        case .reading(.rofs3): return language.pick("Skaitomi gamintojo nustatymai", "Reading the product settings")
        case .reading(.eno): return language.pick("Skaitomi papildomi duomenys", "Reading additional data")
        case .system: return language.pick("Ruošiama sistema", "Preparing the system")
        case .radio: return language.pick("Ruošiama ryšio ir garso programa", "Preparing the radio and sound software")
        case .finishing: return language.pick("Baigiama", "Finishing")
        }
    }
}
