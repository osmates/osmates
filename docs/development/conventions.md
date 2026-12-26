# Code conventions

Use these rules to place code, keep the interface consistent and change the API safely.

## Where code goes

| Change | Place |
|---|---|
| A new module | `Packages/OSMatesCore` when `osmatesd`, `osmates` or `osmates-remoted` and another program link it and no ADR keeps it to fewer programs, `Packages/OSMatesKit` otherwise; its tests in `Packages/OSMatesKit/Tests` either way ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)) |
| A value, identifier or validation rule | `OSMatesDomain` |
| A key of `config.json` | `OSMatesDomain`; from the first release on, an optional key whose absence means what the machine did before it, or a new `MachineConfiguration` version with its migration and a line under Changed in the release's text ([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)) |
| A key or origin of a snapshot's `manifest.json` | `OSMatesDomain`; from the first release on, only optional keys and new `SnapshotOrigin` cases, whose snapshots an earlier build leaves out of its listing and keeps on disk ([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)) |
| An ID a guest sees, such as a USB or PCI ID | `OSMatesHypervisor/DeviceIdentifiers.swift` and the table of [ADR-0057](../adr/0057-device-ids.md); the serial port's product string is also part of the bootstrap |
| Behavior that coordinates machines, workers or networks | a use case in `OSMatesApplication/UseCases` |
| Something a use case needs from the outside world | a port in `OSMatesApplication/Ports`, implemented by an adapter and faked in `OSMatesTesting` |
| A message between processes | `OSMatesContracts`; the bootstrap of [ADR-0093](../adr/0093-daemon-updates-restore-running-machines.md) in `UpdateBootstrap.swift`, `BootstrapMessages.swift` and `Packages/OSMatesKit/Tests/OSMatesXPCTests/Fixtures/update-bootstrap.json` stays as it is from the first release on |
| An operation, field or code of the remote API | `Packages/OSMatesRemoteAPI/openapi.yaml`, then `make remote-api`, and [the remote protocol](../remote-protocol.md) for what the document can't say; only additions once a release has the document, which `make check-remote-api` checks ([ADR-0262](../adr/0262-one-remote-api-from-an-openapi-document.md)) |
| What an iPhone, iPad or Apple Watch and the Mac have to work out alike | `OSMatesRemoteProtocol` in `Packages/OSMatesRemoteAPI`, which builds for all three |
| A message or a limit of the screen's socket | `OSMatesScreenWire` in `Packages/OSMatesRemoteAPI`, `Browser/app/screen-wire.js`, rows in `Vectors/screen.txt` and [the remote protocol](../remote-protocol.md#51-the-screen-v1screenosmatescom); only new types and new last fields once a release has it ([ADR-0265](../adr/0265-the-screens-messages-are-a-format-of-our-own.md)) |
| The iPhone, iPad and Apple Watch apps | its state, rules and adapters in `Packages/OSMatesMobile`, by the same layers, without SwiftUI and UIKit; its views and words in `OSMatesMobile`, `OSMatesWatch` and the widgets' targets, words two of them need in `OSMatesMobileShared`, with a case in `Debug/StagedScene.swift` or `StagedWatchScene.swift` for a state that is hard to reach and a `#Preview` timeline for a widget's ([ADR-0264](../adr/0264-iphone-and-ipad-app-in-this-repository.md)) |
| Code that calls an Apple framework | the adapter module for that framework |
| A program of the Mac that host code waits for | `ChildProcess.run` in `OSMatesProcess`, which holds no Swift concurrency thread while the program runs and ends it at its limit or a cancel, or `ChildProcess.succeeding` for a tool run for what it prints; no wait on a pipe, a group or `waitUntilExit` in async code. A failure is a `ToolFailure`, and a catch maps to its own error only what its rule recognizes; anything else leaves with the command, how it ended and what the tool said, and the place joins the table of [ADR-0244](../adr/0244-system-tool-failures-keep-their-words.md) with a test |
| Code on a Core Audio realtime thread | `OSMatesAudioRealtime`, in C and Objective-C, which the SDK's realtime-safe initializers need, and nothing that blocks: the target treats function-effect warnings as errors ([ADR-0099](../adr/0099-engine-uses-usb-audio.md)) |
| Code that runs in a guest | `osmates-agent/` (Rust); its protocol changes with `OSMatesGuestAgent` and ADR-0032, except the bootstrap of ADR-0040 and `osmates-agent/tests/fixtures/bootstrap.json`, which stay as they are from the first release on |
| An MCP tool | `OSMatesMCP`, the corresponding CLI command and the plugin skill; see [MCP tools](#mcp-tools). |
| Code or data from another project that the app links, carries or downloads | a folder in `ThirdParty` with its license and notices unchanged, a README and `component.json` ([`ThirdParty/README.md`](../../ThirdParty/README.md)); code linked into anything OSMates ships must pass the license policy, which every build checks ([ADR-0087](../adr/0087-open-source-notices-and-sbom.md)) |
| An error a person or an agent can act on | its case in `ServiceError`, `FailureReason` or `ExplanationCause`, its words in that case's `explanation(in:)` ([ADR-0275](../adr/0275-failures-carry-their-cause.md)), its steps as `RecoveryAction`, and how each surface runs them in `CommandLineRecovery`, `MCPRecovery` and the app's `RecoveryText`; no OSMates command, flag or tool in the words ([ADR-0104](../adr/0104-shared-errors-and-recovery-actions.md)) |
| What a Mac's edition allows | a gate that reads `Entitlement.features` from `EditionSource`, which osmatesd decides, and an `EditionFeature` case for a Pro or Team feature; the feature's code stays here under the MIT License, and the official app's private package holds only the account ([ADR-0164](../adr/0164-free-pro-and-team-editions.md), [ADR-0238](../adr/0238-free-for-every-use.md)) |
| Speaking ACP with the person's own coding agent | `OSMatesACP`, over the `LocalAgents` port; the agent's process in Platform's `ChildLocalAgents`, its fake in `FakeACPAgent` ([ADR-0200](../adr/0200-the-persons-own-agent-over-acp.md)) |
| Drafting a machine with Apple's on-device model | `OSMatesLanguageModel`, over the `MachineDrafter` port; the tools' answers in `MachineDraftFacts`, the check in Domain's `MachineDraft.fitted`, its fake in `FakeMachineDrafter` ([ADR-0201](../adr/0201-setup-assistant-on-apples-on-device-model.md)) |
| A library that lets programs in another language drive machines | `sdk/<language>`, on `osmates agent call` and the published schemas, with a fake transport for its tests ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)) |
| A plugin that connects another tool to OSMates | `integrations/<tool>`: on an SDK when the tool acts for an agent, or on the person's commands with `--json` when it acts for the person ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)) |
| Wiring, argument parsing, process lifetime | the executable target |
| A UI model: its state, its rules and the requests it makes | `OSMatesPresentation`, an `@MainActor @Observable` model that returns typed values, tested with fakes in `Packages/OSMatesKit/Tests` |
| A view of the app or the worker, SwiftUI or AppKit, and its words | `OSMatesInterface`, with its text in `Resources/Localizable.xcstrings` and its behavior tests in `Packages/OSMatesKit/Tests/OSMatesInterfaceTests` ([ADR-0047](../adr/0047-library-window-and-machine-creator.md) point 2) |
| The App, its scenes, the delegates, window controllers and menus that compose views | the `OSMates` and `OSMatesWorker` targets, their text in `OSMates/Localizable.xcstrings` and `OSMatesWorker/Localizable.xcstrings` |
| Sending the library to a machine, one of its views or an Agents destination from any window | `LibraryNavigation` from the environment, then the library window; the destination takes what was asked once it shows ([Library navigation](#library-navigation), [ADR-0155](../adr/0155-library-window-and-shared-engine.md)) |
| Opening Settings at a pane or a setting from any window | `SettingsNavigation` from the environment and its `show(_:with:)` with the environment's `openWindow`, which opens the Settings window ([Settings navigation](#settings-navigation), [ADR-0218](../adr/0218-settings-window-toolbar-and-history.md)) |
| A setting in Settings | its row or section marked with `.settingsItem(_:)` and an entry in `SettingsItem` with its title and keywords; `SettingsIndexTests` fails until both are there ([Settings navigation](#settings-navigation)) |
| A setting in Machine Settings | its row or section marked with `.settingsItem(_:)`, an entry in `MachineSettingsItem` with its title, keywords and the case of `isShown(by:screen:)` that says which machines show it, and a state in `MachineSettingsFixtures` that shows it; `MachineSettingsIndexTests` fails until they agree ([Settings navigation](#settings-navigation)) |
| A word or symbol both the app and the worker show: a machine's status, an action's title, a confirmation, a failure's button | `OSMatesInterface`, read from the engine's types (`MachineStatus`, `MachineAction`), never a copy per surface |
| An AppKit control that imports no model, such as `ListingTable` | `OSMatesInterface`, in `Tables/`, where package tests run it; the views hand it their rows and text ([ADR-0047](../adr/0047-library-window-and-machine-creator.md) point 2) |
| Crash reports and usage statistics | the summaries and `ReportEnvelope` in `OSMatesDomain`, whose checks match the site's, with `Fixtures/Reports` as the contract both repositories test against; the `Reporter` use case; `OSMatesReports` (outbox, transport, MetricKit, switches), which only the app links; and `ReportsModel` in `OSMatesPresentation` ([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)) |

Follow the dependency rules in [Architecture](../architecture.md#layers).
The [module map](../architecture.md#module-map) lists the layers and their modules.

### MCP tools

An MCP tool needs these definitions and checks:

- Define it in `OSMatesMCP/ToolDefinitions.swift`. `ToolSchemaTests` checks it against what clients refuse or cut:
  descriptions over 1,024 UTF-16 code units, and instructions over 4,096
  ([ADR-0120](../adr/0120-mcp-tool-list-size-budget.md)).
- List its operation in `ToolOperations.swift`, which profiles use to select tools. A tool has one operation,
  except `vm_run`, which has two. Classify its requests with an `AgentOperation` in osmatesd
  ([ADR-0077](../adr/0077-agent-permissions-approvals-and-leases.md)).
- For a computer-use tool, add an `osmates agent` command in `OSMatesCLI/AgentScreenCommands.swift` and build its
  arguments in `OSMatesMCP/AgentCommandLine.swift`. Add a row to `AgentCommandLineTests`;
  `AgentCommandReferenceTests` checks it against the reference.
- Update the skill in `plugins/osmates` if tool usage changes, and its copy in `OSMatesMCP/ToolboxSkills.swift`, which
  `osmates mcp` serves. `SkillTests` holds the two equal and the commands and tools it names real. Its front matter
  is one `key: <JSON value>` a line ([ADR-0143](../adr/0143-agent-commands-share-mcp-sessions.md),
  [ADR-0241](../adr/0241-mcp-serves-the-agent-skill.md)).
- For `screen_elements`, keep each read mode within the limits `ElementReadBudgetTests` checks against the recorded
  trees in `OSMatesMCPTests/Fixtures/Elements`
  ([ADR-0142](../adr/0142-bounded-accessibility-reads-and-incremental-updates.md)).

## Interface conventions

The app and the worker follow Apple's [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines)
with system controls and public APIs, in the design language of the newest macOS they run on
([ADR-0231](../adr/0231-current-macos-design-language.md)). These rules say what the guidelines leave open.

### Views

- Liquid Glass is for toolbars, sidebars, floating bars and their buttons. Content has no glass or material card, and a
  custom control's `glassEffect` sits in one `GlassEffectContainer` with the controls beside it.
- A toolbar and the content below it are one surface: no background or separator of the toolbar's own at rest, a page
  that runs up under it, and section headers that don't stick. A running machine's display stays below the toolbar
  ([ADR-0256](../adr/0256-toolbar-and-content-are-one-surface.md)).
- A sheet or window takes its content's size, never a fixed width. `SheetPage` takes the system's sizing, since `.fitted`
  sizes a sheet only as it opens. `.presentationSizing(.form)` is a fixed 470 x 400 on macOS 27.
- Push buttons in a row go in `ButtonRow` (`OSMatesInterface/Layout`), which stacks them when their titles do not fit.
- In a choice shown as large toggle buttons, the detail line keeps the label's color: `.secondary` on the selected fill
  is blue on blue.
- A grouped form's values go through `ReadableRow`, since the form's own secondary color is below 4.5:1 on macOS 27.
- An error or a warning is a `Label` with its multicolor symbol, or `ExplanationView`; a machine's state is its word with
  its symbol, from `MachineStatusLabel`. Nothing is told by color alone.
- An empty, failed or unavailable state is a `ContentUnavailableView` with its next action, never "None" after a failed
  read.
- What only macOS 27 has (`cornerConfiguration` with `.containerConcentric`, `textInputBorderShape`,
  `.textFieldStyle(.bordered)`, `.pickerStyle(.tabs)`) sits in one helper in `OSMatesInterface`, gated as
  [The previous macOS](#rules-every-change-follows) says, with 26.4's closest system style as its fallback and the same
  layout.

### Words

- Machine and file names in curly double quotes in sentences and titles: “Build Server”.
- Words name a machine by its name; commands, file names and ssh by its host name; clients address it by its
  identifier ([ADR-0235](../adr/0235-machine-names-and-host-names.md)).
- One word per idea: Start a machine that is off, Resume a suspended or paused one, Open shows its window, Shut Down asks
  the guest, Force Stop cuts power, Restart. Off and Failed are states; the `osmates` command and MCP say `stopped`.
  "Machine", never "VM" or "guest" in the app's own words, but where guest names the system inside.
- Every string the app or the worker shows is in a String Catalog
  ([Strings and translations](#strings-and-translations)).
- One kind of apostrophe and quotation mark, the curly one: “It’s ready.”

### Strings and translations

OSMates is written in English and translated into Vietnamese in String Catalogs: the app's, the worker's, the
launcher's and `OSMatesInterface`'s, which holds most of the text, and one for each of the iPhone, iPad and Apple Watch
apps and their extensions. `InfoPlist.xcstrings` of the app, the worker and the iPhone and iPad app translates the
permission questions and file kinds of their Info.plist, and `AppShortcuts.xcstrings` the phrases for Siri.

osmatesd sends the cause of a failure, a notice or a pause, and the Mac app words it with `Explanation.shown` or
`description(in: .app)` ([ADR-0275](../adr/0275-failures-carry-their-cause.md)). The sentence is beside its case in
`OSMatesDomain`, as `words("…")` of the `Wording` the function takes, and its translation in `OSMatesInterface`'s
catalog. Without a wording it is English in a fixed format, for logs, the audit trail, MCP, JSON and the command line.
The iPhone, iPad and Apple Watch apps get codes and word them: a failure in `OSMatesMobileShared/FailureWords.swift`, a
state in `MachineStateWords.swift` beside it, and what happened, a snapshot's occasion, a place and a choice in
`OSMatesMobile`. None compiles while a code it knows has no words, and `ManageTests` fails while the apps don't know an
event or an occasion of the remote API.

macOS picks the language, and OSMates has no setting for it. A package's text follows the languages of the app that
shows it, so the app, the worker and the launcher each list theirs as `CFBundleLocalizations`. The worker and the
launchers are apps of their own: a language chosen in System Settings for OSMates alone doesn't reach the machines'
windows.

- `String(localized:bundle:)` with the English text as its key. In a package, the bundle is `.module`.
- One key, one meaning. A word with two meanings gets a key of its own with its English as `defaultValue`:
  `String(localized: "machine.off", defaultValue: "Off", bundle: .module, comment: "A machine is shut down")`.
- One key per whole sentence. Join whole sentences with a space, never a sentence from pieces, as other languages order
  them differently. A cause may follow a colon as a clause of its own. Names, facts and short phrases may form a list,
  through `ListFormatStyle` or with commas; the comment on such a phrase says where the list stands.
- A count goes into the text as a number, `"\(count) snapshots"`, and its plural forms into the catalog. No branch on 1
  in code, except in `OSMatesDomain`, whose English has no catalog: it has a sentence for one and one for more.
- In `OSMatesDomain`, a number that is a name, such as a port or a process, goes in as `String(port)`, and the guest's
  words as `words.guest(name)`.
- A comment on a one-word key, on part of a sentence and on a key of placeholders alone: what it names and where it
  shows. Write it in code or in the catalog; the sync keeps the catalog's while the code has none.
- Dates, numbers, sizes and lists go through `Formats` or a `FormatStyle`, and in `OSMatesDomain` through its `Wording`.
  A field that takes a number reads the person's own decimal separator.
- A text in an Info.plist or a build setting is in `InfoPlist.xcstrings` too. Change both.
- A feature's pull request carries English only. A missing translation shows English and never holds a pull request
  back. One pull request brings the translations before a release, by [TRANSLATION.md](../../TRANSLATION.md).
- `make build` brings each catalog in step with the strings the build extracted, `OSMatesDomain`'s into
  `OSMatesInterface`'s, as only an Xcode IDE build does by itself. Commit what it writes; CI fails when its build
  changes a catalog. A rebase takes main's catalog and builds again rather than merging one by hand, so only the
  translation pull request may hold translations.
- `make lint` fails on a key a catalog lacks and on a translation whose format specifiers are not its key's. Only the
  English plural form for one may leave its number out, as in “One snapshot”.

### Keyboard and accessibility

- `.keyboardShortcut(.defaultAction)` only on a safe affirmative button (Continue, Create, Connect, Save Diagnostics,
  Finish Update, Revert when the state is saved first); never on Allow, Delete, Force Stop, Revoke, Disconnect or Undo
  Agent Session.
- Escape cancels every sheet; an approval's Escape is Don't Allow. A sheet whose last button is Done or Close takes
  Escape with `.onExitCommand`.
- An alert's lone OK has the cancel role and `.keyboardShortcut(.defaultAction)`, so Return and Escape both close it.
  An `NSAlert`'s Cancel gets `keyEquivalent = "\u{1b}"` in code.
- A sheet puts the focus on its list or its first field, also on a field that shows after a step. A long `Form` asks for
  it once from the `Form`, not from a row's `onAppear`, which runs again as the row scrolls back in.
- A row that combines its children gives a label and a value; an icon-only button has a label; decoration is hidden.
- A spinner says what it waits for, with its own label or combined with the text beside it.
- A button every row repeats names its row's item for VoiceOver: "Revoke “ci”…".

### Checks

- Check a changed view in the real running window ([Interface checks](testing.md#interface-checks)), in light and dark,
  under Reduce Transparency and Increase Contrast. Its pull request carries before and after screenshots.
- No test renders a view into images, and none holds a fixed sentence: tests cover the branches, plurals, formats and
  escaping of a view's words.

## API changes

The command line's commands, options, `--json` output, error object and exit statuses, the MCP tools with their
arguments and structured content, and the error codes are one API, versioned by OSMates' own version under SemVer
([ADR-0130](../adr/0130-api-versioning-and-published-json-schemas.md)).
[API compatibility](https://osmates.com/docs/api) says what users may rely on.

- Update the [generated reference](docs.md#generated-reference). `make api-baseline` then
  `swift test --package-path Packages/OSMatesKit --filter APIBaselineTests` prints each change since the last release
  as an `::notice title=API::` line, as CI does on every pull request.
- From 1.0.0, a breaking change (a command, option, tool, status, code or field removed, made required or narrowed)
  waits for the next major, and an addition needs a minor release; CI fails otherwise. Within a major, a new output
  property is optional.
- A command that takes `--json` conforms to `JSONCommand` and holds `@OptionGroup var output: OutputOptions<T>`, `T`
  the Codable type it prints, with `form` `.lines` when it prints one value a line; a second type it prints with a
  flag is `JSONOutput<T, A>` with `alternativeFlag`. A command that exits with statuses beyond the common ones
  conforms to `CommandExitStatuses`. `make docs-reference` fails on a `--json` command that doesn't conform, on a
  `--help`, `-h`, `help` or `--version` of the built `osmates` that does not exit 0 with its text on standard output
  alone, and on a wrong command line that does not exit 64.
- A new MCP tool gets a case in `ToolOutputs`, the schema of its structured content from the types it encodes, also
  when its result holds an image; `ToolOutputsTests` fails until it has one, and every MCP test validates the tool's
  results against it. The server leaves structured content out of a result with an image, but for a failure's
  `error`, so its text says everything too.
- An `osmates agent` command conforms to `AgentToolCommand`, which names its tool: its `--json` prints that tool's
  structured content and its failures MCP's error object, `osmates api-reference` gives it the tool's output, and
  statuses beyond the common ones come from `CommandExitStatuses`, as for the other commands
  ([ADR-0143](../adr/0143-agent-commands-share-mcp-sessions.md)).
- The schemas come from the Codable types (`TypeSchema`): a new raw enum under an output is `CaseIterable`, an enum
  with associated values conforms to `EncodedCases` in its own file, and a type with hand-written Codable conforms to
  `SchemaDescribed` (`OSMatesAPI`): a Domain type in `DomainSchemas.swift`, an adapter's type in its own module.
  `make docs-reference` stops naming the type and the path until it does.
- A new `ServiceError` case is listed in `ServiceError.EncodedCase` and has a sample in `ServiceErrorSamples`; the
  build fails until it is.
- A command fails by throwing: a `ServiceError`, a `CommandLineFailure` for a failed check (`checkFailed`) or a
  Control-C (`interrupted`), or a `ValidationError` for input found wrong while it runs. A check that reads only the
  command line goes in `validate()` or an argument's `transform`, so it exits 64 before the command runs. Never print
  an error and exit by hand. An MCP tool fails with `MCPToolResult.failure(_:)` or `MCPRecovery`, so every `isError`
  result carries `error`, and no structured content holds `null`.
- A duration in an output is `Milliseconds`, never `Duration`, named for what it measures without a unit (`elapsed`).
  A tool's argument names its unit (`wait_seconds`).
- Output keys are camelCase: a property's Swift name, and in a result built by hand the same style (`frameId`). Tool
  arguments keep snake_case. `PublishedShapesTests` scans the reference for both, and for the next two rules
  ([ADR-0169](../adr/0169-api-shapes-before-version-one.md)).
- Every value of an enum's case has a label: Swift's, or one in the case's `CodingKeys` (SE-0295). An enum under an
  output that mixes cases with and without values codes itself with `CaseDecoder` and `CaseEncoder`, so a case
  without values is its name.
- An output holds `MachineDetails` for a machine, never `MachineConfiguration`; an `Explanation` and `HostText` encode
  as their surface's form, which `CommandLineJSON` and MCP's encoder set.

## Rules every change follows

- **Public APIs only.** No private SPI, no undocumented behavior, no workarounds for SIP, TCC or guest OS
  requirements ([ADR-0002](../adr/0002-public-apis-only.md)).
- **The previous macOS.** The deployment target is macOS 26.4 ([ADR-0221](../adr/0221-current-and-previous-macos.md)).
  - An API later than 26.4 needs a case of `MacOSFeature` in `OSMatesDomain`, and its gate reads
    `host.has(feature)` together with `#available`, with `host` the `HostMacOS` osmatesd gives: `HostCapacity.macOS`
    in clients, `MachineAssignment.macOS` in a worker, the `macOS` an engine's `makeMachine` takes.
  - A macOS 27 type never sits in a stored property: its code goes in an `@available` adapter behind a protocol without
    availability.
  - A person who lacks a feature reads `HostMacOS.unavailable(_:)` under its setting, which stays while it is on so
    that it can go off.
  - Test both branches with an injected `HostMacOS`; a test that calls a macOS 27 API is `@available(macOS 27.0, *)`.
  - A test of how a macOS tool or file system behaves, such as `diskutil` or `hdiutil`, goes in a suite that
    `scripts/test/previous-macos.sh` lists, which CI runs on macOS 26 too
    ([ADR-0247](../adr/0247-host-tests-on-macos-26-in-ci.md)).
  - C and Objective-C fail on an unguarded API, so guard it with `@available` there too.
- **Style.** Follow the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/)
  and keep `make lint` clean (`make format` fixes most findings). Do not force-unwrap, force-try or use
  implicitly unwrapped optionals. Name protocols by role, without a `Protocol` suffix.
  Swift formatting uses the root `.swift-format`; the guest agent uses `cargo fmt` and is checked with `cargo clippy`.
  Editors use `.editorconfig`.
- **Dependency pins.** A script that fetches a third-party component reads its pin from that component's
  `ThirdParty/<id>/component.json`.
- **Changes to another project's code.** A small signed commit with its test on the `osmates` branch of the component's
  fork, never a patch file. It is not sent upstream ([ADR-0261](../adr/0261-fork-changes-stay-in-forks.md)).
- **Concurrency.** Swift 6 language mode with complete checking. App, worker and CLI targets default to
  `MainActor` isolation; package modules are nonisolated by default. `@unchecked Sendable` needs a comment that says
  how the value is kept safe.
- **Tests.**
  - Use Swift Testing, except in `OSMatesUITests`, which uses XCTest and XCUIAutomation as Apple advises for UI
    tests.
  - Keep `import Testing` out of `OSMatesTesting`: the UI tests link it, and Xcode makes Swift Testing unavailable in
    a UI test bundle. Helpers built on Swift Testing go in `OSMatesExpectations`.
  - Bound every wait and pass a cancel on: a time limit cancels the test, not the tasks and threads it made, and a
    starved pool keeps the limit from firing at all. Wait with `eventually`, or `eventuallyOnThisThread` in a
    synchronous test, for a task the test made with `value(of:within:)`, and for a view's layout or preferences with
    `ViewSettling.settle`, which turns the main run loop until they hold still. `eventually` gives up after 10 s. A
    wait on another process, the file system or a product timer of seconds names a longer `timeout`, and a target
    whose tests queue past 10 s on CI's 3 cores runs 24 tests at a time ([Unit tests](testing.md#unit-tests)). Never
    wait with a hand-written loop of sleeps, which falls through or polls past its own bound, `await task.value`, or a
    fixed number of sleeps or run loop spins. Sleep with `try await Task.sleep`; `try?` swallows the cancel and runs
    on.
  - Give code that waits on time the clock it counts, and move a `ManualClock` in its tests: no test sleeps for an
    answer or checks how long something took by the Mac's clock ([Time in tests](testing.md#time-in-tests)).
  - Run a program of the Mac with `HostTool.run`, which waits through `ChildProcess` and ends the program at its
    limit, never `Process` with `waitUntilExit` or a pipe read.
  - Test new use cases and domain rules with fakes in `Packages/OSMatesKit/Tests`.
  - Add a new unit test target to `UnitTests.xctestplan` in Xcode.
  - Cover behavior that needs a signed build or a VM in `OSMatesIntegrationTests`.
  - Record a platform bug as a `withKnownIssue` canary, not as a skipped test.
- **Untrusted bytes.** Follow [Add or change a target](testing.md#add-or-change-a-target) when a parser changes.
  Device code copies a guest structure once and checks the copy, as `NVMeCommand`, `TRB` and virtqueue descriptors do.
  Check that a guest address and its whole extent lie in RAM before use. Use `addingReportingOverflow` for
  arithmetic on unchecked addresses ([ADR-0103](../adr/0103-fuzzing-parsers-of-untrusted-data.md)).
- **Guest text.** Add each new field the guest fills to `GuestFields`. Follow the
  [guest text boundary](../threat-model.md#guest-text-to-people-and-models) for marking and escaping it.
- **Decisions.** Follow [Architecture decisions](docs.md#architecture-decisions) when a change needs an ADR.

## Errors and logging

Each module defines its own error enumerations, which conform to `CustomStringConvertible`.
APIs across module boundaries use untyped `throws` (SE-0413). Errors that cross processes are `ServiceError`.

Use `os.Logger` with subsystem `com.osmates.OSMates` and one category per process or module.
A worker logs its machine's name, identifier and build when it checks in. The engine logs Hypervisor.framework's
limits at each start, so diagnostics can map processes to machines
([ADR-0100](../adr/0100-shared-diagnostics-archive-for-all-clients.md) point 4).
The input path's phases are `OSSignposter` intervals in category `input-path`
([ADR-0074](../adr/0074-input-lifetime-and-background-windows.md) point 16).

## Library navigation

A view requests navigation through the shared `LibraryNavigation`, then opens the library with
`openWindow(id: OSMatesApp.libraryWindow)`. The library, Machine Settings, Settings and menu bar extra carry it
in their environment ([ADR-0155](../adr/0155-library-window-and-shared-engine.md)).

- `show(.activity, machine:)`, `show(.recordings, machine:)`, `show(.permissions, machine:)` and
  `show(.credentials, machine:)` select an Agents destination filtered to a machine, or all machines with nil. Machine
  Settings > Agents uses the last three.
- `show(machine:in:)` selects a machine's Overview or Snapshots view.
- `showRecording(_:step:)` selects Recordings and pushes the recording. It selects the requested step once the steps load.

A destination applies a request with `take(_:)` once it appears. Requests made while the library is closed wait for it.
The app calls `restore(from:)` once at launch, before any request, to restore the selection, view and inspector.
The library window writes them back to user defaults.

Bind a destination's `.inspector` to `isInspectorShown`. The toolbar's Inspector button and ⌃⌘I toggle that value.
`destinationSearch` is Permissions' search text, used by `PermissionsModel.waiting(_:matching:)` and `groups(matching:)`.
`scope` selects what the window's search field filters. Moving to another scope clears the previous scope's text.
The library model keeps the selection: machines, or `destination` for another row. `selectedMachines` has them all.
`selection` and `selectedItem` are the one machine, nil with several, so a command for one machine reads those. An action
for several goes in `SeveralMachines.actions` and runs through `perform(_:on:)`, one machine after another
([ADR-0284](../adr/0284-duplicate-tags-and-several-machines.md)).

Overview, the Info inspector and a creation's detail are `OSMatesInterface` views over values,
never over the model. `LibraryModel.overviewFacts(of:)` gives a `MachineOverviewFacts`: the row, osmatesd's info,
refresh failure status, screen, SSH connection, disc block and engine actions.
Machine actions use `LibraryHandlers`. App-only actions, including failure buttons, panels, Settings and the drop log,
use `OverviewHandlers`. This lets tests build the views over fixtures.

## Settings navigation

Settings and Machine Settings are one split view: the panes in a sidebar that always shows, with a search field atop it
that finds panes and single settings, and Back and Forward in the toolbar
([ADR-0217](../adr/0217-settings-sidebar-and-search.md), [ADR-0218](../adr/0218-settings-window-toolbar-and-history.md),
[ADR-0219](../adr/0219-machine-settings-sidebar-search-and-history.md)). `SettingsSplitView` in `OSMatesInterface` draws
both; each window gives it its panes, its search, the prefix of its identifiers and its title.

- Settings is a `Window` scene with the id `SettingsNavigation.windowID`. `SettingsWindowView` draws it, titled with the
  pane. The app's `SettingsView` hands it the service's buttons, the terms and privacy links and the notification
  state, and `SettingsCommands` gives Settings… ⌘, and View > Back ⌘[ and Forward ⌘].
- Machine Settings is a `WindowGroup(for: VirtualMachineID.self)` scene, a window per machine. `MachineSettingsView`
  draws it, titled "<machine> Settings" with the pane as the subtitle. The app's `MachineSettingsWindow` holds the
  window's model and navigation.
- An index lists what a window's search finds: `SettingsItem` over `SettingsPane`, and `MachineSettingsItem` over
  `MachineSettingsPane`, both `SettingsIndexEntry`. An entry is a row or a section of a pane, with its title and
  keywords in `OSMatesInterface`'s String Catalog. A row whose label shows the entry's title takes it from `title`.
- What Machine Settings shows depends on the machine. `MachineSettingsPane.isShown(by:)` says which panes it lists and
  `MachineSettingsItem.isShown(by:screen:)` which entries its panes draw; the sidebar and the search take only those.
  A pane's `if` and its entry's case read the same model properties.
- A view marks the setting with `.settingsItem(_:)` on the row, or on the section when the section is the setting, and
  a further section of the same entry with `.settingsItem(member:)`. A section of separate settings marks each row.
  Rows that repeat a toggle per record, as each share's Read Only, take `.settingsRecords()`. `SettingsIndexTests` and
  `MachineSettingsIndexTests` draw each pane in their fixtures' states and fail an entry no pane reports, a toggle,
  picker or labeled row outside an entry, and an entry over two toggles. The machine's test also fails a pane whose
  entries differ from what the predicate shows for its machine, and an entry no fixture shows.
- `SettingsSidebarNavigation` holds a window's pane, query, chosen result, target and history; `SettingsNavigation`
  and `MachineSettingsNavigation` are its two typealiases. A change of pane is a step Back and Forward walk, a request
  from another window or a link included; a result in the pane shown takes the current step. A window starts its
  history when it opens. `SettingsNavigationTests` and `MachineSettingsNavigationTests` hold the rules.
- A view opens Settings with `SettingsNavigation` from the environment and the environment's `openWindow`:
  `show(.account, with: openWindow)` for a pane, `show(.sshByName, with: openWindow)` for a setting, which the pane
  brings into view once it is laid out. Never `openSettings`: the app has no `Settings` scene. The library, Machine
  Settings and Settings carry the navigation in their environment.
- A view opens Machine Settings at a pane with `WindowRequests.requestPane(_:of:)` and
  `openWindow(id: MachineSettingsWindow.id, value:)`; the machine's window, in the worker, opens
  `osmates://machine/<id>/settings?pane=<raw value>`. Each window makes its navigation from the request, else the
  machine's last pane in `MachineSettingsMemory`, else General, the pane every machine shows. A request for a pane the
  machine doesn't show asks for General; a remembered pane, or one Back or Forward returns to, that it doesn't show
  gives way to General with no step.
- The search matches each word of the query against the beginnings of the words of an entry's title, its keywords, the
  words the window adds at run time, such as the agent apps' names and the presets' hosts, and its pane's title.
  `SettingsSearchTests` and `MachineSettingsSearchTests` hold what the words find.
- Nothing hides either sidebar: neither has a toggle, and View > Show Sidebar ⌃⌘S is the app's own, in
  `LibraryCommands`. It toggles the column visibility the window in front publishes with
  `.focusedSceneValue(\.sidebarVisibility, $columns)`, as the library and Acknowledgments do. A new window whose sidebar
  hides publishes its own; never add `SidebarCommands()`, which reaches every window's split view.
- An open Settings window takes `osmates://account` and its sign-in itself, and an open Machine Settings window its
  machine's settings links, with `.handlesExternalEvents(preferring:allowing:)`, and comes forward. Without it SwiftUI
  hands the link to the library window, which comes forward instead. A window that a link opens does the same.

## Project files

Edit the project file in Xcode. Source files need no project change because folders are synchronized and the local
packages are folders of the project ([ADR-0006](../adr/0006-project-structure-and-tooling.md),
[ADR-0038](../adr/0038-xcode-test-plan.md)). A target that links the shared modules links the product `OSMatesCore`.
The app's Embed Frameworks phase embeds `OSMatesCore.framework` for the programs in its bundle, and the UI tests' one a
copy for their runner; no other target embeds it. A new program in the bundle gets `@executable_path` rpaths that reach
`Contents/Frameworks`, a row in `PROGRAMS` in `scripts/release/release.sh`, whose `check_shared_framework` checks them
([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)).

See also: [Development docs](index.md), [Architecture](../architecture.md), [Writing docs](docs.md), [Testing](testing.md).
