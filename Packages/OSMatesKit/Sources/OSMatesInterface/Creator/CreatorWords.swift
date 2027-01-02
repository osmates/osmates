import Foundation
import OSMatesDomain
import OSMatesPresentation

// The creator's words for what its model gives as values (ADR-0047).
public enum CreatorWords {
    static func title(of group: CreatorSystem.Group) -> String {
        switch group {
        case .linux: String(localized: "Linux", bundle: .module)
        case .windows: String(localized: "Windows", bundle: .module)
        case .macOS: String(localized: "macOS", bundle: .module)
        case .other: String(localized: "Other", bundle: .module)
        }
    }

    static func title(of system: CreatorSystem) -> String {
        guard let choice = system.choices.first else { return "" }
        return switch (choice.template.source, choice.takesFile) {
        case (.restoreImage, false): String(localized: "macOS", bundle: .module)
        case (.restoreImage, true): String(localized: "IPSW File", bundle: .module)
        case (.diskImage, _), (.installerDisc, _): String(localized: "Disk Image or ISO", bundle: .module)
        case (.otherApp, _): String(localized: "From Another App", bundle: .module)
        case (.cloudImage, _), (.installationMedia, _), (.androidImage, _), (.containerImage, _):
            choice.template.machineName
        }
    }

    // One of a distribution's, or of a file's kinds.
    static func variant(_ choice: MachineCreatorModel.Choice) -> String {
        switch choice.template.source {
        case .diskImage: String(localized: "Disk Image", bundle: .module)
        case .installerDisc: String(localized: "ISO File", bundle: .module)
        default:
            if choice.template.isDesktop {
                String(localized: "Desktop", bundle: .module)
            } else if choice.template.installer == nil {
                String(localized: "Server", bundle: .module)
            } else {
                String(localized: "Server ISO", bundle: .module)
            }
        }
    }

    static func variantLabel(_ choices: [MachineCreatorModel.Choice]) -> String {
        choices.contains { $0.template.source == .diskImage }
            ? String(
                localized: "creator.from", defaultValue: "From", bundle: .module,
                comment: "What a new machine is made from: a download or a file")
            : String(localized: "Edition", bundle: .module)
    }

    // A template's system and disk, and how many machines were made from it (ADR-0161).
    static func detail(of template: TemplateMachine) -> String {
        let system = LibraryWords.system(template.operatingSystem)
        let disk = Formats.size(template.diskSize)
        return template.machines.isEmpty
            ? String(localized: "\(system), a \(disk) disk", bundle: .module)
            : String(
                localized: "\(system), a \(disk) disk, \(template.machines.count) machines made from it",
                bundle: .module)
    }

    // An organization's image by its repository's last part and its tag, as a registry names it (ADR-0197).
    static func title(of image: OrganizationImage) -> String {
        let repository = image.repository.split(separator: "/").last.map(String.init) ?? image.repository
        return "\(repository):\(image.tag)"
    }

    private static func origin(of image: OrganizationImage) -> String {
        let system = LibraryWords.system(image.operatingSystem)
        let digest = image.shortDigest
        return if let publisher = image.publisher {
            String(localized: "\(system), published by \(publisher), digest \(digest).", bundle: .module)
        } else {
            String(localized: "\(system), digest \(digest).", bundle: .module)
        }
    }

    // Nil when the organization names no signing key.
    static func signature(of image: OrganizationImage) -> String? {
        switch image.signature?.state {
        case .verified: String(localized: "Signed", bundle: .module)
        case .unsigned: String(localized: "Not signed", bundle: .module)
        case .invalid: String(localized: "Signature not valid", bundle: .module)
        case nil: nil
        }
    }

    private static func signatureNote(of image: OrganizationImage) -> String? {
        switch image.signature?.state {
        case .verified: String(localized: "Signed.", bundle: .module)
        case .unsigned: String(localized: "Not signed.", bundle: .module)
        case .invalid: String(localized: "Signature not valid.", bundle: .module)
        case nil: nil
        }
    }

    static func problem(_ problem: ImageRepositoryProblem, in words: Wording = .app) -> String {
        String(
            localized: "“\(problem.repository)” can’t be listed: \(problem.problem.description(in: words))",
            bundle: .module)
    }

    // What the host name is to the system the form makes; only Windows set up from an ISO takes it as its computer
    // name, and an imported or cloned one keeps its own (ADR-0235).
    static func hostNameFooter(system: GuestOperatingSystem?, hostName: String, namesWindowsPC: Bool) -> String {
        switch system {
        case .windows where namesWindowsPC:
            String(
                localized:
                    "The host name is the machine’s name in ssh, and Windows takes it as its computer name, \(hostName.uppercased()).",
                bundle: .module)
        case .windows, .macOS: String(localized: "The host name is the machine’s name in ssh.", bundle: .module)
        case .android:
            String(localized: "The host name is the machine’s name on the network.", bundle: .module)
        case .linux, .freeBSD, nil:
            String(localized: "The host name is the machine’s name on the network and in ssh.", bundle: .module)
        }
    }

    static func newestMacOS(_ image: RestoreImage?) -> String {
        image.map {
            String(localized: "Newest (\(MacOSVersion($0.version)?.description ?? $0.version))", bundle: .module)
        }
            ?? String(localized: "Newest", bundle: .module, comment: "The newest macOS, in a pop-up of versions")
    }

    static func formTitle(of choice: MachineCreatorModel.Choice, image: RestoreImage?) -> String {
        switch (choice.template.source, choice.takesFile) {
        case (.restoreImage, false):
            image.map { String(localized: "macOS \($0.version)", bundle: .module) }
                ?? String(localized: "macOS", bundle: .module)
        case (.restoreImage, true): String(localized: "macOS from an IPSW File", bundle: .module)
        case (.installationMedia, _), (.cloudImage, _), (.androidImage, _), (.containerImage, _):
            choice.template.title
        case (.diskImage, _): String(localized: "Linux from a Disk Image", bundle: .module)
        case (.installerDisc, _): String(localized: "Linux from an ISO File", bundle: .module)
        case (.otherApp, _): String(localized: "From Another App", bundle: .module)
        }
    }

    static func lead(of template: TemplateMachine) -> String {
        String(
            localized:
                "Your template since \(Formats.precise(template.since)), \(detail(of: template)). The new machine shares its disk until either writes.",
            bundle: .module)
    }

    static func lead(of image: OrganizationImage) -> String {
        [
            origin(of: image), signatureNote(of: image),
            image.template == nil
                ? String(localized: "Downloads \(Formats.size(image.size)).", bundle: .module)
                : String(localized: "In the library already.", bundle: .module),
        ].compactMap(\.self).joined(separator: " ")
    }

    // What the machine will be, and what making it downloads.
    @MainActor
    static func lead(of choice: MachineCreatorModel.Choice, in creator: MachineCreatorModel) -> String {
        [
            what(
                choice, release: creator.macOSRelease, latest: creator.latestRestoreImage,
                latestFailed: creator.latestRestoreImageProblem != nil),
            download(of: choice, size: creator.downloadSizes[choice.template.id]),
        ].compactMap(\.self).joined(separator: " ")
    }

    private static func what(
        _ choice: MachineCreatorModel.Choice, release: MacOSRelease?, latest: RestoreImage?, latestFailed: Bool
    ) -> String? {
        switch (choice.template.source, choice.takesFile) {
        case (.cloudImage, _) where choice.template.system == .freeBSD:
            return String(localized: "A server whose console shows in its window.", bundle: .module)
        case (.cloudImage, _):
            if let desktop = choice.template.desktopTitle {
                return String(localized: "\(desktop) desktop.", bundle: .module)
            }
            return String(localized: "A server without a screen, reached over SSH.", bundle: .module)
        case (.restoreImage, false):
            if let release {
                return String(localized: "Build \(release.build), downloaded from Apple.", bundle: .module)
            }
            if let latest {
                return String(
                    localized: "The newest macOS this Mac runs, build \(latest.build), downloaded from Apple.",
                    bundle: .module)
            }
            return latestFailed ? nil : String(localized: "Asking Apple for the newest macOS…", bundle: .module)
        case (.restoreImage, true):
            return String(localized: "Installs from a restore image you downloaded.", bundle: .module)
        case (.installationMedia, _):
            return String(localized: "Installs from Microsoft’s ISO file.", bundle: .module)
        case (.androidImage, _):
            return String(localized: "Starts from the zip of a public Android build.", bundle: .module)
        case (.diskImage, _):
            return String(localized: "Starts an arm64 cloud image in qcow2, RAW or ASIF.", bundle: .module)
        case (.containerImage, _):
            return nil
        case (.installerDisc, _):
            return String(
                localized: "You install it in its window, and its installer makes the account.", bundle: .module)
        case (.otherApp, _):
            return String(
                localized:
                    "OSMates copies a machine from Parallels Desktop, VMware Fusion, UTM or another Mac app, and leaves the original as it is.",
                bundle: .module)
        }
    }

    // A desktop's packages come from the distribution's mirror even when its image is cached (ADR-0136).
    static func download(of choice: MachineCreatorModel.Choice, size: UInt64?) -> String? {
        guard choice.template.source == .cloudImage else { return nil }
        if let desktop = choice.template.desktop {
            let total = (size ?? 0) + desktop.packagesDownload
            return String(localized: "Downloads about \(Formats.fileSize(total)).", bundle: .module)
        }
        guard let size else { return nil }
        return size == 0
            ? String(localized: "Downloaded.", bundle: .module)
            : String(localized: "Downloads \(Formats.fileSize(size)).", bundle: .module)
    }

    @MainActor
    static func uses(_ creator: MachineCreatorModel) -> String {
        if let template = creator.chosenTemplate {
            return String(
                localized: "The template’s settings, with a disk of up to \(Formats.size(template.diskSize))",
                bundle: .module)
        }
        if creator.chosenImage != nil {
            return String(localized: "The image’s settings", bundle: .module)
        }
        if let survey = creator.importSurvey {
            let disk = survey.disk.virtualSize.map { Formats.size($0) }
            return disk.map {
                String(
                    localized:
                        "\(creator.cpuCount) CPUs, \(Formats.size(creator.memorySize)) memory, its \($0) disk",
                    bundle: .module)
            }
                ?? String(
                    localized: "\(creator.cpuCount) CPUs, \(Formats.size(creator.memorySize)) memory, its disk",
                    bundle: .module)
        }
        return WelcomeWords.resources(
            MachineResources(cpuCount: creator.cpuCount, memorySize: creator.memorySize, diskSize: creator.diskSize))
    }

    // What the person, or a draft, changed under Customize… that decides what the machine can reach or where it is.
    @MainActor
    static func customized(_ creator: MachineCreatorModel) -> [String] {
        guard creator.chosenTemplate == nil, creator.chosenImage == nil else { return [] }
        guard !creator.isImport else { return savedOn(creator).map { [$0] } ?? [] }
        var lines: [String] = []
        switch creator.egressMode {
        case .open: break
        case .allowlist:
            lines.append(String(localized: "Reaches only the destinations you allowed", bundle: .module))
        case .blocked: lines.append(String(localized: "Reaches no network", bundle: .module))
        }
        if !creator.shares.isEmpty {
            lines.append(
                String(
                    localized: "Shares \(creator.shares.map(\.name).formatted(.list(type: .and)))", bundle: .module))
        }
        if let engine = creator.engine {
            lines.append(String(localized: "Runs on \(LibraryWords.engine(engine))", bundle: .module))
        }
        if let line = savedOn(creator) {
            lines.append(line)
        }
        if let userData = creator.userData {
            lines.append(String(localized: "Applies “\(userData.name)” at its first start", bundle: .module))
        }
        return lines
    }

    @MainActor
    private static func savedOn(_ creator: MachineCreatorModel) -> String? {
        guard creator.volume != nil, let volume = creator.chosenVolume else { return nil }
        return String(localized: "Saved on “\(volume.name)”", bundle: .module)
    }

    // A Linux desktop still signs in by itself, and OSMates keeps no Linux password (ADR-0215).
    static func passwordNote(_ template: MachineTemplate?) -> String? {
        guard let template else { return nil }
        return switch template.system {
        case .windows:
            String(localized: "OSMates keeps the password in your Keychain, and types it to sign in.", bundle: .module)
        case .linux where template.needsPassword:
            String(
                localized:
                    "The desktop signs in by itself at each start. The password unlocks its screen and answers admin prompts, and OSMates doesn’t keep it.",
                bundle: .module)
        case .linux, .freeBSD, .android:
            String(
                localized:
                    "The password signs in at the console and answers admin prompts, and OSMates doesn’t keep it.",
                bundle: .module)
        case .macOS:
            String(
                localized:
                    "OSMates keeps it in your Keychain, creates your account with it and uses it once to install its guest agent. An IPSW older than macOS 27 runs Setup Assistant instead.",
                bundle: .module)
        }
    }

    // What this Mac's macOS lacks for a choice (ADR-0221).
    static func needsMacOS(_ feature: MacOSFeature) -> String {
        switch feature {
        case .usbPassthrough:
            String(
                localized: "This Mac doesn’t offer USB devices in machines, which needs macOS 27 or later.",
                bundle: .module)
        case .linuxGraphicsOnVirtualization:
            String(
                localized:
                    "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later.",
                bundle: .module)
        case .linuxSecureBootOnVirtualization:
            String(
                localized: "This Mac doesn’t offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.",
                bundle: .module)
        case .macGuestProvisioning:
            String(
                localized: "This Mac doesn’t offer unattended macOS setup, which needs macOS 27 or later.",
                bundle: .module)
        case .macOS27Guests:
            String(
                localized: "This Mac doesn’t install or run macOS 27, which needs macOS 26.6 or later.", bundle: .module
            )
        case .guestWaitTime, .pendingSError, .processorRegisters27, .metricManager, .languageModelContextOptions,
            .audioUnitAccess, .imageTypeAllowList, .sampleBufferReceiver:
            HostMacOS.unavailable(feature, in: .app)
        }
    }

    // An image that takes either engine has 3D on the OSMates engine (ADR-0221).
    static func acceleratedGraphicsNeedsMacOS(otherEngineHasIt: Bool) -> String {
        guard otherEngineHasIt else { return needsMacOS(.linuxGraphicsOnVirtualization) }
        return String(
            localized:
                "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later. The OSMates engine has it.",
            bundle: .module)
    }

    static func problem(_ problem: MachineRequestProblem, in words: Wording = .app) -> String {
        switch problem.reason {
        case .name, .nameTaken, .nameTakenByCreation, .hostNameNotALabel, .windowsHostNameTooLong,
            .windowsHostNameAllDigits:
            MachineNameWords.problem(problem.reason) ?? problem.description(in: words)
        case .invalidUser:
            String(
                localized: "Start with a lowercase letter, then use lowercase letters, digits, - and _.",
                bundle: .module)
        case .rootUser:
            String(localized: "The account cannot be root.", bundle: .module)
        case .passwordRequired:
            String(localized: "This system needs a password for its account.", bundle: .module)
        case .passwordTooShort(let minimum):
            String(localized: "Use at least \(minimum) characters.", bundle: .module)
        case .passwordNotTypeable:
            String(
                localized: "Use letters, digits, spaces and US punctuation: OSMates types the password to sign in.",
                bundle: .module)
        case .passwordHasLineBreak:
            String(localized: "Use a password without a line break.", bundle: .module)
        case .passwordsDiffer:
            String(localized: "The passwords differ.", bundle: .module)
        case .passwordHasControlCharacter:
            String(localized: "Use a password without tabs or line breaks.", bundle: .module)
        case .passwordTooLong(let maximum):
            String(localized: "Use a shorter password, of at most \(maximum) bytes.", bundle: .module)
        case .passwordRefusedByMac(let rule):
            String(localized: "This Mac’s password policy asks for more: \(rule)", bundle: .module)
        case .userRefusedByMac(let rule):
            String(localized: "This Mac refuses this account name: \(rule)", bundle: .module)
        case .tooFewCPUs(let minimum):
            String(localized: "This system needs at least \(minimum) CPUs.", bundle: .module)
        case .tooManyCPUs(let maximum):
            String(localized: "This Mac gives a machine at most \(maximum) CPUs.", bundle: .module)
        case .tooLittleMemory(let minimum):
            String(localized: "This system needs at least \(Formats.size(minimum)) of memory.", bundle: .module)
        case .tooMuchMemory(let maximum):
            String(localized: "This Mac gives a machine at most \(Formats.size(maximum)) of memory.", bundle: .module)
        case .memoryNotInMebibytes:
            String(localized: "Use a whole number of MB.", bundle: .module)
        case .diskTooSmall(let minimum):
            String(localized: "This system needs a disk of at least \(Formats.size(minimum)).", bundle: .module)
        case .diskTooLarge(let maximum):
            String(localized: "A new machine’s disk has at most \(Formats.size(maximum)).", bundle: .module)
        case .diskNotInBlocks:
            String(localized: "Use a whole number of 512-byte blocks.", bundle: .module)
        case .display:
            String(localized: "This system cannot show that display.", bundle: .module)
        case .installationFileRequired, .discRequired:
            String(localized: "Choose the installation file.", bundle: .module)
        case .discNotForTemplate:
            String(localized: "Only Linux from an ISO starts with a disc.", bundle: .module)
        case .imageRequired:
            String(localized: "Choose a disk image OSMates can read.", bundle: .module)
        case .imageNotHTTPS:
            String(localized: "Give an https URL.", bundle: .module)
        case .imageURLHasCredentials:
            String(localized: "Give a URL without a user name or password.", bundle: .module)
        case .imageURLNotForTemplate:
            String(localized: "A URL and a checksum are for a disk image’s URL.", bundle: .module)
        // Made by a run or a clone that names the image, never here.
        case .containerImageMismatch:
            String(localized: "Choose another system.", bundle: .module)
        // The pop-up offers no other version, and the IPSW is a choice of its own (ADR-0292).
        case .macOSVersionNotForTemplate, .macOSVersionWithFile, .macOSVersionNotOffered:
            String(localized: "Choose another version.", bundle: .module)
        case .checksumRequired:
            String(localized: "Give a checksum: a digest, or the URL of the vendor’s checksum file.", bundle: .module)
        case .checksumInvalid:
            String(
                localized:
                    "Give sha256:<hex>, sha512:<hex>, a 64- or 128-digit digest, or the https URL of a checksum file.",
                bundle: .module)
        case .userDataTooLarge(let maximum):
            String(localized: "Use user-data of at most \(Formats.fileSize(maximum)).", bundle: .module)
        case .userDataNotText:
            String(localized: "Use user-data that is UTF-8 text.", bundle: .module)
        case .userDataUnknownType:
            String(
                localized:
                    "cloud-init would ignore this file: it is no MIME document and starts with none of #cloud-config, #!, #include and the other types cloud-init reads.",
                bundle: .module)
        case .userDataCompression(let reason):
            String(localized: "The gzip file cannot be read: \(reason.description(in: words)).", bundle: .module)
        case .userDataNotForSystem:
            String(localized: "User-data is for Linux machines.", bundle: .module)
        case .machineRequired:
            String(localized: "Choose the machine’s folder, or one of its disk files.", bundle: .module)
        case .identityRequired:
            String(
                localized: "Paste the system UUID Prepare for OSMates printed, or give it a new identity.",
                bundle: .module)
        case .identityNotForTemplate:
            String(localized: "Only a machine from another app takes an identity.", bundle: .module)
        case .startNotForTemplate:
            String(localized: "A template doesn’t start; its clones do.", bundle: .module)
        case .systemUUIDNotUsable:
            String(localized: "Paste a UUID such as B6D43842-9000-753E-9406-B310EAFA2B1E.", bundle: .module)
        case .identityNotForSystem:
            String(
                localized: "A system UUID is Windows’; this machine keeps its identity or takes a new one.",
                bundle: .module)
        case .otherDisksNotForTemplate:
            String(localized: "Only a machine from another app brings other disks.", bundle: .module)
        case .notForImport:
            String(localized: "A machine from another app keeps its own system, account and disks.", bundle: .module)
        case .unsuitableMedia(let reason):
            reason.explanation(file: String(localized: "This file", bundle: .module), creation: nil, in: words)
                .description
        case .editionNotOnMedia(let available):
            String(localized: "This ISO installs \(available.formatted(.list(type: .and))).", bundle: .module)
        case .productKeyRequired:
            String(localized: "Enter the product key you have for this edition.", bundle: .module)
        case .productKeyMalformed:
            String(localized: "Use five groups of five letters or digits, separated by hyphens.", bundle: .module)
        case .productKeyForUpgrade:
            String(
                localized: "Enter a key for this edition in Settings > System > Activation once Windows runs.",
                bundle: .module)
        case .languageNotOnMedia(let available):
            String(localized: "This ISO holds \(available.formatted(.list(type: .and))).", bundle: .module)
        case .unknownRegion:
            String(localized: "Windows has no such region format.", bundle: .module)
        case .unknownKeyboard:
            String(localized: "Windows has no such keyboard.", bundle: .module)
        case .tooManyKeyboards(let maximum):
            String(localized: "Choose at most \(maximum) keyboards.", bundle: .module)
        case .unknownTimeZone:
            String(localized: "Windows has no such time zone.", bundle: .module)
        case .windowsChoicesNotForSystem:
            String(localized: "These settings are for Windows machines.", bundle: .module)
        case .secureBootNotForSystem:
            String(
                localized: "Secure Boot is set for Linux machines made from a disk image on Apple Virtualization.",
                bundle: .module)
        case .engineNotForTemplate:
            String(localized: "This image runs on its own engine only.", bundle: .module)
        case .engineLacks:
            String(localized: "The OSMates engine lacks this for Linux.", bundle: .module)
        case .needsMacOS(let feature):
            CreatorWords.needsMacOS(feature)
        case .needsMacOSOnThisEngine(.linuxGraphicsOnVirtualization):
            CreatorWords.acceleratedGraphicsNeedsMacOS(otherEngineHasIt: true)
        case .needsMacOSOnThisEngine(let feature):
            CreatorWords.needsMacOS(feature)
        case .shareRefused(let error):
            error.description(in: words)
        case .settingRefused(let reason):
            reason.description(in: words)
        case .settingsNotForTemplate:
            String(localized: "This creation ends as a template, whose settings don’t change.", bundle: .module)
        case .shareNeedsFolder(let name):
            String(localized: "Choose a folder for “\(name)”, or remove it.", bundle: .module)
        case .secureBootNeedsSignedLoader:
            String(
                localized:
                    "This image’s boot loader isn’t signed with Apple’s default keys, so Secure Boot would stop it. Choose Automatic or Off.",
                bundle: .module)
        case .unknownLanguage(let tag) where tag.isEmpty:
            String(localized: "Choose at least one language.", bundle: .module)
        case .unknownLanguage:
            String(localized: "macOS has no such language.", bundle: .module)
        case .tooManyLanguages(let maximum):
            String(localized: "Choose at most \(maximum) languages.", bundle: .module)
        case .unknownMacRegion:
            String(localized: "macOS has no such region.", bundle: .module)
        case .unknownMacTimeZone:
            String(localized: "macOS has no such time zone.", bundle: .module)
        case .unknownMacKeyboard(_, .notInstalled):
            String(localized: "This Mac has no such keyboard layout of Apple’s.", bundle: .module)
        case .unknownMacKeyboard(_, .inputMethod):
            String(
                localized: "Choose a keyboard layout; add input methods in the machine’s System Settings.",
                bundle: .module)
        case .unknownMacKeyboard(_, .otherVendor):
            String(localized: "Choose one of Apple’s keyboard layouts, which a new machine has.", bundle: .module)
        case .keyboardsNeedLatin(let maximum):
            String(
                localized: "Choose at most \(maximum) layouts, or one that types Latin letters, as ABC joins them.",
                bundle: .module)
        case .oneDisplayLanguage:
            String(localized: "Windows installs one display language.", bundle: .module)
        case .oneLinuxLanguage:
            String(localized: "Choose one language.", bundle: .module)
        case .unknownLinuxLocale(_, let regions) where regions.isEmpty:
            String(localized: "Linux has no locale for this language.", bundle: .module)
        case .unknownLinuxLocale(_, let regions):
            String(
                localized: "Linux has this language in \(regions.map(regionName).formatted(.list(type: .or))).",
                bundle: .module)
        case .linuxLanguageNotInImage(_, let languages):
            String(
                localized: "This image has \(languages.map(language).formatted(.list(type: .and))) locales only.",
                bundle: .module)
        case .unknownLinuxRegion:
            String(localized: "There is no such region.", bundle: .module)
        case .unknownLinuxTimeZone:
            String(localized: "There is no such time zone.", bundle: .module)
        case .unknownLinuxKeyboard:
            String(localized: "OSMates sets no such layout on Linux.", bundle: .module)
        case .linuxKeyboardsNeedUS(let maximum):
            String(
                localized: "Choose at most \(maximum) layouts, or one that types ASCII, as US joins them.",
                bundle: .module)
        case .accountNotForSystem:
            String(localized: "Android has no account that OSMates makes.", bundle: .module)
        case .localeNotForSystem:
            String(localized: "These settings are for machines OSMates sets up from an image.", bundle: .module)
        case .localeNeedsSetUp:
            String(
                localized:
                    "macOS asks for these in Setup Assistant when its version or this Mac’s is older than macOS 27.",
                bundle: .module)
        // The creator leaves the template for Xcode work out (ADR-0179).
        case .xcodeNotForTemplate, .xcodeLicenseNotAgreed, .xcodeNotAnApp, .xcodeMissing, .xcodeNotApple,
            .xcodeNeedsSetUp:
            String(localized: "Make the template for Xcode work in Terminal.", bundle: .module)
        case .memoryLeavesTheMacLittle(let left):
            String(
                localized: "This leaves the Mac \(Formats.size(left)) while the machine runs; it may become slow.",
                bundle: .module)
        case .diskLargerThanFreeSpace(let available):
            String(
                localized: "The disk can grow past the \(Formats.fileSize(available)) free on the volume.",
                bundle: .module)
        case .diskSmallerThanImage(let size):
            String(
                localized: "The image’s disk is \(Formats.size(size)), so the machine’s disk takes that size.",
                bundle: .module)
        }
    }

    // Its own boot data vouches for it, not who built it (ADR-0298).
    static func androidImage(_ image: AndroidImage) -> String {
        String(
            localized: "Matches its own verified boot data. Android \(image.version), build \(image.build).",
            bundle: .module)
    }

    static func windowsMedia(_ media: WindowsMedia, size: UInt64) -> String {
        let editions = WindowsEdition.choices(in: media).filter { !$0.isUpgrade }.map(\.name)
        let languages = media.languages.map(language)
        return String(
            localized:
                "Build \(media.version ?? ""), Arm64: \(editions.formatted(.list(type: .and))); \(languages.formatted(.list(type: .and))). \(Formats.fileSize(size)), copied first.",
            bundle: .module)
    }

    // An IPSW's version and needs are known only once it is copied (ADR-0047 point 11).
    // Linux from an ISO opens the ISO where it is at each start, except on Apple Virtualization from another volume,
    // whose copy the creation makes (ADR-0204).
    static func readInPlace(_ size: UInt64) -> String {
        String(localized: "\(Formats.fileSize(size)), not copied: the machine reads it where it is.", bundle: .module)
    }

    static func copiedIn(_ size: UInt64) -> String {
        String(
            localized:
                "\(Formats.fileSize(size)), copied into the machine, as Apple Virtualization can’t read it on another volume. Ejecting it frees that room.",
            bundle: .module)
    }

    static func copiedFirst(_ size: UInt64, restoreImage: Bool) -> String {
        restoreImage
            ? String(
                localized:
                    "\(Formats.fileSize(size)), copied first. OSMates checks that this Mac can run it before it installs.",
                bundle: .module)
            : String(localized: "\(Formats.fileSize(size)), copied first.", bundle: .module)
    }

    static func diskImage(_ info: DiskImageInfo) -> String {
        let format =
            switch info.format {
            case .qcow2: "qcow2"
            case .raw: "RAW"
            case .asif: "ASIF"
            case .xz: "xz"
            }
        guard let size = info.virtualSize else {
            return String(localized: "\(format); OSMates checks that it starts once it is unpacked.", bundle: .module)
        }
        return info.bootLoader == nil
            ? String(localized: "\(format), a \(Formats.size(size)) disk", bundle: .module)
            : String(localized: "\(format), a \(Formats.size(size)) disk that starts arm64 UEFI", bundle: .module)
    }

    public static func language(_ tag: String) -> String {
        Locale.current.localizedString(forIdentifier: tag) ?? tag
    }

    public static func region(_ tag: String) -> String {
        guard let name = Locale.current.localizedString(forIdentifier: tag), name != tag else { return tag }
        return "\(name) (\(tag))"
    }

    // A macOS machine takes its region as an ISO 3166 code.
    static func regionName(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    static func byName(_ values: [String], _ name: (String) -> String) -> [String] {
        values.map { (value: $0, name: name($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.value)
    }

    // A zone under its area's header: "Ho Chi Minh" for Asia/Ho_Chi_Minh.
    static func zone(_ zone: String, in area: String) -> String {
        String(zone.dropFirst(area.count + 1)).replacing("_", with: " ").replacing("/", with: ", ")
    }

    // This Mac's items send nothing: osmatesd takes the Mac's values when the creation begins (ADR-0125).
    static func thisMacsLanguages(_ tags: [String]) -> String {
        guard !tags.isEmpty else { return String(localized: "This Mac’s Languages", bundle: .module) }
        return String(
            localized: "This Mac’s Languages (\(tags.map(language).formatted(.list(type: .and))))", bundle: .module)
    }

    static func thisMacsRegion(_ code: String?) -> String {
        guard let code else { return String(localized: "This Mac’s Region", bundle: .module) }
        return String(localized: "This Mac’s Region (\(regionName(code)))", bundle: .module)
    }

    static func thisMacsTimeZone(_ zone: String?) -> String {
        guard let zone else { return String(localized: "This Mac’s Time Zone", bundle: .module) }
        return String(localized: "This Mac’s Time Zone (\(zone))", bundle: .module)
    }

    static func thisMacsLayouts(_ layouts: [HostKeyboardLayout]) -> String {
        guard !layouts.isEmpty else { return String(localized: "This Mac’s Layouts", bundle: .module) }
        return String(
            localized: "This Mac’s Layouts (\(layouts.map { $0.name ?? $0.id }.formatted(.list(type: .and))))",
            bundle: .module)
    }

    static func thisMacsLinuxLocale(_ defaults: LinuxLocale?) -> String {
        guard let defaults else { return String(localized: "This Mac’s Language", bundle: .module) }
        guard let locale = defaults.locale else { return String(localized: "The Image’s Language", bundle: .module) }
        return String(localized: "This Mac’s Language (\(locale))", bundle: .module)
    }

    static func thisMacsLinuxLayouts(_ layouts: [String]) -> String {
        guard !layouts.isEmpty else { return String(localized: "This Mac’s Layouts", bundle: .module) }
        let names = layouts.map { LinuxKeyboards.name(of: $0) ?? $0 }
        return String(localized: "This Mac’s Layouts (\(names.formatted(.list(type: .and))))", bundle: .module)
    }

    static func linuxLocaleReason(_ defaults: LinuxLocale?) -> String? {
        switch defaults {
        case let defaults? where defaults.locale == nil:
            String(localized: "The image has no locale for this Mac’s language, so it keeps its own.", bundle: .module)
        case let defaults? where defaults.localeSource == .macLanguage:
            String(
                localized: "Linux has no locale for this Mac’s language in its region, so it takes the language’s own.",
                bundle: .module)
        default: nil
        }
    }

    public static func keyboards(_ keyboards: [WindowsKeyboard]) -> String {
        keyboards.map(\.name).formatted(.list(type: .and))
    }

    static func edition(_ choice: WindowsEditionChoice) -> String {
        if choice.isUpgrade {
            return String(localized: "\(choice.name), from Pro", bundle: .module)
        }
        if choice.needsProductKey {
            return String(localized: "\(choice.name), with your product key", bundle: .module)
        }
        return choice.name
    }

    static func regionReason(_ source: WindowsSetup.RegionSource?) -> String? {
        switch source {
        case .macLocale?: String(localized: "This Mac’s region format.", bundle: .module)
        case .macRegion?:
            String(
                localized:
                    "Windows has no format for this Mac’s language in its region, so it takes the region’s own language.",
                bundle: .module)
        case .displayLanguage?:
            String(
                localized: "The display language’s region, as this Mac’s region has no format in Windows.",
                bundle: .module)
        case .chosen?, nil: nil
        }
    }

    static func timeZoneReason(_ source: WindowsSetup.TimeZoneSource?) -> String? {
        source == .unmapped
            ? String(localized: "Windows has no time zone that matches this Mac’s, so it takes UTC.", bundle: .module)
            : nil
    }

    // cloud-init's name for the kind of user-data, as the file starts.
    public static func userData(_ kind: GuestUserData.Kind, compressed: Bool) -> String {
        let type =
            switch kind {
            case .cloudConfig: "#cloud-config"
            case .script: String(localized: "A script", bundle: .module)
            case .include: "#include"
            case .includeOnce: "#include-once"
            case .boothook: "#cloud-boothook"
            case .jinja: String(localized: "A Jinja template", bundle: .module)
            case .archive: "#cloud-config-archive"
            case .partHandler: "#part-handler"
            case .jsonPatch: "#cloud-config-jsonp"
            case .mime: String(localized: "A MIME document", bundle: .module)
            }
        return compressed ? String(localized: "\(type), from gzip", bundle: .module) : type
    }

    public static func display(_ display: DisplaySpec?) -> String {
        guard let display else { return String(localized: "None (headless)", bundle: .module) }
        let width = display.width.formatted(.number.grouping(.never))
        let height = display.height.formatted(.number.grouping(.never))
        switch display {
        case .androidPhone: return String(localized: "Phone (\(width) × \(height))", bundle: .module)
        case .androidTablet: return String(localized: "Tablet (\(width) × \(height))", bundle: .module)
        default: break
        }
        return display.scale > 1
            ? String(localized: "\(width) × \(height) at \(display.scale * 100)%", bundle: .module)
            : String(localized: "\(width) × \(height)", bundle: .module)
    }
}
