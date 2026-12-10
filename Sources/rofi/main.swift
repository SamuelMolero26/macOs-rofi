import Foundation
import RofiAppKit
import RofiCore

func fail(_ message: String, status: Int32 = EXIT_FAILURE) -> Never {
    FileHandle.standardError.write(Data("rofi: \(message)\n".utf8))
    exit(status)
}

/// The path is decoded for display only.
func failToOpen(_ path: [UInt8]) -> Never {
    fail("Failed to open file: \(String(decoding: path, as: UTF8.self)): \(String(cString: strerror(errno)))")
}

/// `path` as a C string: rofi passes argv bytes to fopen as they are.
func cString(_ path: [UInt8]) -> [CChar] {
    path.map { CChar(bitPattern: $0) } + [0]
}

/// Blocks on a FIFO with no writer. O_NONBLOCK would avoid that, but its
/// read() returns 0 with no writer, which looks like end of input.
func openInput(_ path: [UInt8]?) -> Int32 {
    guard let path else { return STDIN_FILENO }
    let input = open(cString(path), O_RDONLY | O_CLOEXEC)
    if input == -1 { failToOpen(path) }
    return input
}

func finish(_ completion: DmenuCompletion) -> Never {
    if let output = completion.output {
        FileHandle.standardOutput.write(Data(output.utf8))
    }
    exit(completion.outcome.exitCode)
}

func finishAction(_ output: String) -> Never {
    FileHandle.standardOutput.write(Data(output.utf8))
    exit(EXIT_SUCCESS)
}

func rawCommandLineArguments() -> [[UInt8]] {
    (0..<Int(CommandLine.argc)).map { index in
        guard let pointer = CommandLine.unsafeArgv[index] else { return [] }
        let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: strlen(pointer)))
    }
}

/// Writes `text` on stderr as rofi's dialogs would show it.
func report(_ text: String) {
    FileHandle.standardError.write(Data("rofi: \(text)".utf8))
}

/// Script modes that could not start, worded as their error dialogs.
func reportFailedModes(_ modes: [any Mode]) -> Bool {
    let errors = modes.compactMap { ($0 as? ScriptMode)?.error }
    for error in errors { report(error + "\n") }
    return !errors.isEmpty
}

func reportWarnings(_ warnings: [RasiDiagnostic]) {
    for warning in warnings {
        report("warning: \(warning.source):\(warning.line):\(warning.column): \(warning.message)\n")
    }
}

/// `-show` from configuration to exit status, for this process or for a
/// resident server's client (ADR 0003).
@MainActor func showCommand(_ args: Arguments) -> Int32 {
    let configuration: RasiConfiguration
    do {
        configuration = try RasiConfigurationLoader().load(arguments: args)
    } catch {
        report("\(error)\n")
        return EXIT_FAILURE
    }
    reportWarnings(configuration.warnings)
    let (style, styleWarnings) = PanelStyle.theme(configuration.resolution)
    reportWarnings(styleWarnings)
    return runShow(args, style: style, configuration: configuration.resolution)
}

/// Everything outside dmenu: startup errors, then `-show`
/// (source/rofi.c:1243-1250, 869-958). Only dmenu sets a return code, so
/// accepting and cancelling both exit 0 (source/rofi.c:151).
/// ponytail: `-e`, `-help` and the other actions are not implemented and
/// leave rofi unsure what to show.
@MainActor func runShow(_ args: Arguments, style: PanelStyle, configuration: RasiResolution) -> Int32 {
    let options: ShowOptions
    do {
        options = try ShowOptions(arguments: args, configuration: configuration)
    } catch {
        report("\(error)\n")
        return (error as? InvalidModeConfiguration)?.exitStatus ?? EXIT_FAILURE
    }
    if isatty(STDOUT_FILENO) == 1 {
        for warning in options.warnings { FileHandle.standardError.write(Data(warning.utf8)) }
    }
    guard let start = options.startIndex else {
        report(options.unsureWhatToShow)
        return EXIT_SUCCESS
    }
    // Discovery for the listed modes runs in the background while AppKit
    // connects. ProcessInfo is not thread-safe, so the environment is read here.
    let specs = withCombined(options.modes)
    let path = ProcessInfo.processInfo.environment["PATH"]
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    // get_apps reads $PATH when the mode is built (source/modes/run.c:251, 273).
    let readPath: @Sendable () -> [String]? = { discoverExecutables(path: path, home: home, list: listDirectoryOnDisk) }
    let readApplications: @Sendable () -> [ApplicationRecord] = { NativeApplicationCatalog().applications() }
    var scanPath = readPath
    var scanApplications = readApplications
    // A resident server reuses both until their directories change (ADR 0003 §7).
    if let cache = residentDiscovery {
        let directories = executableDirectories(path: path, home: home)
        let roots = NativeApplicationCatalog().rootPaths
        scanPath = { cache.value("run\0\(home)\0\(path ?? "")", watching: directories, read: readPath) }
        scanApplications = { cache.value("drun", watching: roots, read: readApplications) }
    }
    let applications =
        specs.contains { if case .drun = $0 { true } else { false } } ? prefetched(scanApplications) : { [] }
    let executables = specs.contains { if case .run = $0 { true } else { false } } ? prefetched(scanPath) : scanPath
    prepareApplication()
    let applicationCatalog = NativeApplicationCatalog()
    let modes = makeModes(
        options.modes, applications: applications, launcher: applicationCatalog.launch, executables: executables,
        commandLauncher: launchWithProcess, scriptWriter: writeTemporaryScript,
        listGenerator: { generateWithProcess($0) }, sshFiles: .disk, windowSystem: NativeWindowSystem().system)
    // run_mode_index: a script that cannot start shows an error dialog in
    // place of the view (source/rofi.c:201-216, source/modes/script.c:242-246).
    if reportFailedModes(modes) { return EXIT_SUCCESS }
    let switcher = ModeSwitcher(
        modes: modes, displayNames: options.displayNames, start: start, match: options.match,
        sort: options.sort, sortingMethod: options.sortingMethod, cycle: options.cycle)
    runModePanel(
        switcher: switcher, sidebar: options.sidebarMode, icons: options.showIcons, keymap: options.keymap,
        style: style, placement: PanelPlacement(arguments: args))
    // A later run that cannot start ends its mode with no rows; its dialog
    // would show after the view closes.
    _ = reportFailedModes(modes)
    return EXIT_SUCCESS
}

let args = Arguments(rawArgv: rawCommandLineArguments())

if ["-help", "-h", "--help"].contains(where: args.has) {
    let help = """
        Usage:
          rofi [options]
          rofi -show <mode> [options]
          rofi -dmenu [options]

        General options:
          -help, -h, --help  Show this help and exit.
          -version, -v       Show version and exit.
          -e <message>       Show a native error dialog and exit.
          -markup            Render supported Pango markup in -e.
          -show <mode>       Show an enabled mode.
          -modes <list>      Set enabled modes.
          -dmenu             Read menu entries from standard input.
          -dump-config       Print resolved configuration and exit.
          -resident          Serve -show for later rofi calls until killed.

        Configuration options:
          -config <path>     Load configuration from a file.
          -no-config         Skip configuration loading.
          -theme <theme>     Load a theme by name or path.
          -theme-str <rasi>  Apply an inline Rasi theme fragment.

        Built-in modes:
          run, ssh, drun, combi, keys, filebrowser
        """
    finishAction(help + "\n")
}

if ["-version", "-v"].contains(where: args.has) {
    finishAction("Version: \(rofiVersion)\n")
}

if let message = args.string("-e") {
    runErrorDialog(message, markup: args.has("-markup"))
    exit(EXIT_SUCCESS)
}

if args.has("-resident") {
    runResident()
}

// source/rofi.c:1043-1057.
let invokedAsDmenu = args.argv.first?.split(separator: "/").last == "dmenu"
if !args.has("-dmenu"), !invokedAsDmenu, !args.has("-dump-config") {
    exit(forwardToResident(rawCommandLineArguments()) ?? showCommand(args))
}

let configuration: RasiConfiguration
do {
    configuration = try RasiConfigurationLoader().load(arguments: args)
} catch {
    fail("\(error)")
}

reportWarnings(configuration.warnings)
// One style for both panels (ADR 0001 §3). Built before -dump-config so its
// warnings reach stderr there too (ADR 0001 §2).
let (style, styleWarnings) = PanelStyle.theme(configuration.resolution)
reportWarnings(styleWarnings)

if args.has("-dump-config") {
    FileHandle.standardOutput.write(Data(configuration.canonicalRasi.utf8))
    exit(EXIT_SUCCESS)
}

let pipeline: DmenuPipeline
do {
    pipeline = try DmenuPipeline(arguments: args)
} catch {
    fail(
        "\(error)",
        status: (error as? InvalidMatchingConfiguration)?.exitStatus ?? (error as? InvalidModeConfiguration)?.exitStatus
            ?? EXIT_FAILURE)
}

// `-dump` reads synchronously here; async input is opened on the reader thread,
// and `-input` is opened as given (source/modes/dmenu.c:536-542, 609-638, 639-656).
// `access` reports failures before the panel: opening a FIFO just to probe it
// would release a blocked writer and then leave it with no reader.
// ponytail: a path that stops being readable after this check fails with the
// panel already up.
let path = args.bytes("-input")
if pipeline.isAsync, let path, access(cString(path), R_OK) != 0 { failToOpen(path) }

let rows = pipeline.isAsync ? [] : readRows(fileDescriptor: openInput(path), separator: pipeline.separator)
if args.has("-dump") {
    FileHandle.standardOutput.write(Data(pipeline.dump(rows: rows).joined().utf8))
    exit(0)
}

switch pipeline.start(rows: rows) {
case .completed(let completion):
    finish(completion)
case .session(let session):
    // The reader dies with the process when `finish` exits.
    finish(
        runDmenuPanel(
            session: session, style: style, placement: PanelPlacement(arguments: args),
            streaming: pipeline.isAsync ? ({ [path] in openInput(path) }, pipeline.separator) : nil))
}
