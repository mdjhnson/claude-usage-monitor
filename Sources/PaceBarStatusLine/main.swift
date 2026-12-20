import Foundation
import PaceBarCore

// pacebar-statusline: Claude Code's status line command for PaceBar's token-free mode.
//
//   pacebar-statusline            read Claude Code's status line JSON on stdin, save the usage
//                                 limits for PaceBar, print them ("5h 42% · 7d 18%")
//   pacebar-statusline --quiet    the same, printing nothing (for use inside another status line script)
//   pacebar-statusline --install  set this as Claude Code's status line, if none is set
//   pacebar-statusline --uninstall  remove it again, only if it is this command
//
// It never reads the Keychain, never opens a network connection and runs no other program.
// The only files it writes are ~/Library/Application Support/PaceBar/statusline-usage.json
// (four numbers and a date) and, for --install and --uninstall only, ~/.claude/settings.json
// (creating ~/.claude if Claude Code hasn't run yet).

func homeDirectory() -> URL { FileManager.default.homeDirectoryForCurrentUser }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Reads stdin up to one byte past the limit, so oversized input is noticed and ignored.
func readInput() -> Data {
    var data = Data()
    let limit = StatusLineUsage.maxInputSize + 1
    while data.count < limit {
        guard let chunk = try? FileHandle.standardInput.read(upToCount: limit - data.count), !chunk.isEmpty else { break }
        data.append(chunk)
    }
    return data
}

/// Saves the limits from Claude Code's status line input and returns what to print.
func recordUsage() -> String? {
    guard let usage = StatusLineUsage.parse(statusLineInput: readInput(), now: Date()) else { return nil }
    let url = StatusLineUsage.fileURL(home: homeDirectory())
    let existing = (try? Data(contentsOf: url)).flatMap(StatusLineUsage.decode)
    if usage.shouldReplace(existing) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Atomic: PaceBar never sees half a file, and a link put in its place is replaced, not followed.
        try? usage.encoded().write(to: url, options: .atomic)
    }
    return usage.statusText
}

/// This executable's path, quoted for the shell Claude Code runs status line commands with.
func ownCommand() -> String {
    guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path else {
        fail("Couldn't find pacebar-statusline's own path.")
    }
    if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
        fail("Move PaceBar to your Applications folder and open it from there, then try again.")
    }
    return StatusLineInstaller.shellQuoted(path)
}

func editClaudeSettings(install: Bool) {
    let claudeDirectory = homeDirectory().appendingPathComponent(".claude", isDirectory: true)
    var isDirectory: ObjCBool = false
    if !FileManager.default.fileExists(atPath: claudeDirectory.path, isDirectory: &isDirectory) {
        // Just installed and not started yet: Claude Code reads the setting on its first run.
        guard install else { return print("PaceBar isn't Claude Code's status line. Nothing to change.") }
        do {
            try FileManager.default.createDirectory(at: claudeDirectory, withIntermediateDirectories: false)
        } catch {
            fail("Couldn't create ~/.claude: \(error.localizedDescription)")
        }
    } else if !isDirectory.boolValue {
        fail("~/.claude isn't a folder, so Claude Code's settings were left alone.")
    }
    let settingsURL = claudeDirectory.appendingPathComponent("settings.json", isDirectory: false)
    let current = try? Data(contentsOf: settingsURL)
    let command = ownCommand()
    let outcome = install
        ? StatusLineInstaller.install(settings: current, command: command)
        : StatusLineInstaller.uninstall(settings: current, command: command)

    switch outcome {
    case .write(let data):
        do {
            try data.write(to: settingsURL, options: .atomic)
        } catch {
            fail("Couldn't save ~/.claude/settings.json: \(error.localizedDescription)")
        }
        print(install
              ? "Done. Claude Code now sends your usage limits to PaceBar. Start Claude Code (or keep using it) and send a message; PaceBar shows your usage after Claude replies."
              : "Removed PaceBar from Claude Code's status line.")
    case .unchanged:
        print(install ? "PaceBar is already Claude Code's status line. Nothing to change." : "PaceBar isn't Claude Code's status line. Nothing to change.")
    case .otherStatusLine(let existing):
        print("""
        Claude Code already has a status line, so it was left as it is:
          \(existing)
        To feed PaceBar too, have that script also send its input to PaceBar. For a script that
        starts with input=$(cat), add this line:
          printf '%s' "$input" | \(command) --quiet
        """)
    case .invalidSettings:
        fail("~/.claude/settings.json isn't valid JSON, so it was left as it is. Fix it, then try again.")
    }
}

let mode = CommandLine.arguments.dropFirst().first
switch mode {
case nil, "--quiet":
    let text = recordUsage()
    if mode == nil, let text { print(text) }
case "--install":
    editClaudeSettings(install: true)
case "--uninstall":
    editClaudeSettings(install: false)
default:
    fail("Usage: pacebar-statusline [--quiet | --install | --uninstall]")
}
