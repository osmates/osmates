import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// What a system can't be made without: its file, a name and the password it signs in with. The rest starts at what
// fits most people and is under Customize…, which the page opens when something there needs the person (ADR-0258).
struct CreatorPage: View {
    @Bindable var creator: MachineCreatorModel
    let host: CreatorHost
    let customize: () -> Void
    @State private var choosesFile = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageTitle(title: title, lead: lead)
                if let draft = creator.draft {
                    DraftNotice(draft: draft)
                }
                appleProblem
                Form {
                    if creator.isImport {
                        ImportRows(creator: creator, host: host)
                    } else {
                        systemRows
                    }
                    if !creator.isImport || creator.importSurvey != nil {
                        NameRow(creator: creator)
                        AccountRows(creator: creator)
                        usesRow
                    }
                }
                .formStyle(.columns)
                .controlSize(.large)
                if creator.isImport {
                    ImportNotes(creator: creator, host: host)
                }
                if let progress = creator.pullProgress {
                    ProgressView(value: progress.fraction ?? 0) {
                        Text(verbatim: progress.activity.text(in: .app).description)
                    }
                    .accessibilityIdentifier("creator.image.progress")
                }
            }
            .scenePadding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .disabled(creator.isCreating)
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: fileTypes) { result in
            guard case .success(let url) = result, let kind = creator.formFileKind else { return }
            let opened = host.opened(url, [kind])
            Task { await creator.chooseFile(opened) }
        }
    }

    @ViewBuilder private var systemRows: some View {
        if let kind = creator.formFileKind {
            InstallationFileRows(creator: creator, host: host, kind: kind, choosesFile: $choosesFile)
        }
        if let choices = creator.selectedSystem?.choices, choices.count > 1 {
            Picker(selection: variant) {
                ForEach(choices) { choice in
                    Text(verbatim: CreatorWords.variant(choice)).tag(choice.id)
                }
            } label: {
                Text(verbatim: CreatorWords.variantLabel(choices))
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("creator.variant")
        }
        if creator.takesMacOSVersion {
            MacOSVersionRow(creator: creator)
        }
    }

    private var variant: Binding<String> {
        Binding {
            creator.choice?.id ?? ""
        } set: { id in
            creator.chooseVariant(id: id)
        }
    }

    // What it takes, the choices that aren't the system's own, and the problem that keeps it from being created.
    private var usesRow: some View {
        LabeledContent {
            ValueStack {
                Text(verbatim: CreatorWords.uses(creator))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("creator.uses")
                ForEach(CreatorWords.customized(creator), id: \.self) { line in
                    FormDetail(line)
                }
                ForEach(creator.hiddenProblems, id: \.self) { problem in
                    ProblemLabel(CreatorWords.problem(problem), severity: problem.severity)
                }
                StorageProblem(creator: creator)
                Button(action: customize) {
                    Text("Customize…", bundle: .module)
                }
                .accessibilityIdentifier("creator.customize")
                if creator.offersStartWhenReady {
                    StartWhenReady(creator: creator)
                        .toggleStyle(.checkbox)
                }
            }
        } label: {
            Text("Uses", bundle: .module)
        }
    }

    // Apple didn't answer, or its newest macOS needs a later one on this Mac.
    @ViewBuilder private var appleProblem: some View {
        if creator.takesMacOSVersion, creator.macOSRelease == nil {
            if let problem = creator.latestRestoreImageProblem {
                ExplanationView(Explanation(problem))
                    .accessibilityIdentifier("creator.appleProblem")
            } else if let needsMacOS = creator.latestRestoreImageNeedsMacOS {
                ExplanationView(needsMacOS)
                    .accessibilityIdentifier("creator.appleNeedsMacOS")
            }
        }
    }

    private var title: String {
        if let template = creator.chosenTemplate { return template.name }
        if let image = creator.chosenImage { return CreatorWords.title(of: image) }
        return creator.choice.map { CreatorWords.formTitle(of: $0, image: creator.restoreImage) } ?? ""
    }

    private var lead: String? {
        if let template = creator.chosenTemplate { return CreatorWords.lead(of: template) }
        if let image = creator.chosenImage { return CreatorWords.lead(of: image) }
        return creator.choice.map { CreatorWords.lead(of: $0, in: creator) }
    }

    private var fileTypes: [UTType] {
        guard let kind = creator.formFileKind else { return [] }
        return kind == .diskImage ? [.diskImage, .data] : [kind.contentType]
    }
}

// Apple's newest, or one of its other releases this Mac installs (ADR-0292).
private struct MacOSVersionRow: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        LabeledContent {
            ValueStack {
                Picker(selection: $creator.macOSVersion) {
                    Text(verbatim: CreatorWords.newestMacOS(creator.latestRestoreImage)).tag(MacOSVersion?.none)
                    ForEach(majors, id: \.self) { major in
                        Section {
                            ForEach(creator.macOSReleases.filter { $0.version.major == major }, id: \.build) {
                                release in
                                Text("macOS \(release.version.description)", bundle: .module)
                                    .tag(MacOSVersion?.some(release.version))
                            }
                        }
                    }
                } label: {
                    Text("Version", bundle: .module)
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("creator.macOSVersion")
                if creator.macOS27NeedsMacOS {
                    FormDetail(CreatorWords.needsMacOS(.macOS27Guests))
                }
                ProblemLabels(creator.problems(for: .image))
            }
        } label: {
            Text("Version", bundle: .module)
        }
    }

    private var majors: [Int] {
        Set(creator.macOSReleases.map(\.version.major)).sorted(by: >)
    }
}

struct NameRow: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        LabeledContent {
            ValueStack {
                TextField(text: $creator.name, prompt: Text("Required", bundle: .module)) {
                    Text("Name", bundle: .module)
                }
                .labelsHidden()
                .accessibilityIdentifier("creator.name")
                ProblemLabels(creator.problems(for: .name))
            }
        } label: {
            Text("Name", bundle: .module)
        }
    }
}

// The account the machine signs in with, where it needs a password; a server's and an import's is under Customize….
private struct AccountRows: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        if creator.asksPassword {
            LabeledContent {
                ValueStack {
                    TextField(text: $creator.user) {
                        Text("User Name", bundle: .module)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("creator.user")
                    ProblemLabels(creator.problems(for: .user))
                }
            } label: {
                Text("User Name", bundle: .module)
            }
            LabeledContent {
                ValueStack {
                    SecureField(text: $creator.password) {
                        Text("Password", bundle: .module)
                    }
                    .labelsHidden()
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("creator.password")
                    // Create waits for a password; its problems show once the person types one.
                    if hasTyped {
                        ProblemLabels(creator.problems(for: .password))
                    }
                }
            } label: {
                Text("Password", bundle: .module)
            }
            LabeledContent {
                ValueStack {
                    SecureField(text: $creator.passwordConfirmation) {
                        Text("Verify", bundle: .module)
                    }
                    .labelsHidden()
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("creator.confirmation")
                    if hasTyped {
                        ProblemLabels(creator.problems(for: .passwordConfirmation))
                    }
                    if let note = CreatorWords.passwordNote(creator.template) {
                        FormDetail(note)
                    }
                }
            } label: {
                Text("Verify", bundle: .module)
            }
        } else if creator.template?.system == .macOS, creator.chosenTemplate == nil, !creator.isImport {
            LabeledContent {
                ValueStack {
                    if !creator.hostSetsUpMacOS {
                        ProblemLabel(CreatorWords.needsMacOS(.macGuestProvisioning), severity: .warning)
                            .accessibilityIdentifier("creator.macSetUpNote")
                    }
                    FormDetail(
                        String(
                            localized:
                                "macOS asks for the account in Setup Assistant, and you install the guest agent from My Shared Files in the machine.",
                            bundle: .module))
                }
            } label: {
                Text("Account", bundle: .module)
            }
        }
    }

    private var hasTyped: Bool {
        !creator.password.isEmpty || !creator.passwordConfirmation.isEmpty
    }
}

// The setup assistant's note in its own words, what fitting changed, and that only Create makes the machine
// (ADR-0201).
private struct DraftNotice: View {
    let draft: FittedDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(
                symbol: "apple.intelligence",
                title: String(localized: "Drafted by Apple Intelligence", bundle: .module),
                text: [
                    draft.draft.note,
                    String(
                        localized: "Check each setting. Nothing is created until you click Create.", bundle: .module),
                ].filter { !$0.isEmpty }.joined(separator: "\n"),
                identifier: "creator.draft.note")
            ForEach(draft.adjustments, id: \.self) { adjustment in
                ProblemLabel(SetupAssistantWords.adjustment(adjustment), severity: .warning)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("creator.draft")
    }
}

// osmatesd starts it, so it starts even if OSMates quits first (ADR-0233).
struct StartWhenReady: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Toggle(isOn: $creator.startsWhenReady) {
            Text("Start when ready", bundle: .module)
        }
        .help(Text("Starts the machine once it’s made, even if you quit OSMates.", bundle: .module))
        .accessibilityIdentifier("creator.startsWhenReady")
    }
}

// Too little room, or a volume osmatesd could not measure; the figures are under Customize….
struct StorageProblem: View {
    let creator: MachineCreatorModel

    var body: some View {
        if creator.isEstimateCurrent, let estimate = creator.estimate {
            if !estimate.isEnough {
                ProblemLabel(
                    String(
                        localized:
                            "Not enough space. Free \(Formats.fileSize(estimate.needed - estimate.available)) to create this machine.",
                        bundle: .module),
                    severity: .error)
            }
        } else if let failure = creator.estimateFailure {
            ProblemLabel(
                String(
                    localized:
                        "OSMates could not measure the space it needs: \(Explanation(failure).shown.description)",
                    bundle: .module),
                severity: .error)
            Button {
                creator.measureAgain()
            } label: {
                Text("Try Again", bundle: .module)
            }
            .accessibilityIdentifier("creator.measureAgain")
        } else if creator.isMeasuring {
            LateProgress(String(localized: "Measuring the space it needs…", bundle: .module))
        }
    }
}

// What Create waits for, once it takes long enough to wonder about.
private struct LateProgress: View {
    let text: String
    @State private var isLate = false

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        VStack {
            if isLate {
                ProgressView {
                    Text(verbatim: text)
                }
                .controlSize(.small)
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(1))
            isLate = !Task.isCancelled
        }
    }
}
