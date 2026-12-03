import Foundation
@testable import CollabDockCore

/// 按子命令回放输出的假 `lody`：同一次派发里会依次调用 `session show` / `session restore` / `session chat` /
/// `session create`，每个子命令可以预设一串响应（第 n 次调用取第 n 个，超出时重复最后一个），
/// 并按调用顺序记录每次的参数、工作目录和环境变量。没有预设响应的子命令以退出码 97 失败。
struct ScriptedLodyCLI {
    struct Response: Sendable {
        var stdout: [String]
        var exitCode: Int32 = 0
        var stderr: String = ""
    }

    struct Call {
        let argv: [String]
        let workingDirectory: String?
        let environmentKeys: Set<String>

        /// 前两个参数，如 `session show`
        var subcommand: String { argv.prefix(2).joined(separator: " ") }

        func value(after flag: String) -> String? {
            guard let idx = argv.firstIndex(of: flag), idx + 1 < argv.count else { return nil }
            return argv[idx + 1]
        }
    }

    let executable: URL
    let recordDir: URL

    /// - Parameter responses: 键为子命令（如 `"session show"`），值为依次使用的响应
    init(in directory: URL, responses: [String: [Response]]) throws {
        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        recordDir = directory.appendingPathComponent("record-scripted-lody", isDirectory: true)
        let calls = recordDir.appendingPathComponent("calls", isDirectory: true)
        let counters = recordDir.appendingPathComponent("counters", isDirectory: true)
        for dir in [bin, calls, counters] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        executable = bin.appendingPathComponent("lody")

        for (subcommand, list) in responses {
            let key = subcommand.replacingOccurrences(of: " ", with: "-")
            let dir = recordDir.appendingPathComponent("responses/\(key)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (offset, response) in list.enumerated() {
                let n = offset + 1
                try (response.stdout.joined(separator: "\n") + "\n")
                    .write(to: dir.appendingPathComponent("\(n).out"), atomically: true, encoding: .utf8)
                try response.stderr.write(to: dir.appendingPathComponent("\(n).err"), atomically: true, encoding: .utf8)
                try "\(response.exitCode)".write(to: dir.appendingPathComponent("\(n).exit"), atomically: true, encoding: .utf8)
            }
        }

        let rec = recordDir.path
        let script = """
        #!/bin/sh
        rec='\(rec)'
        n=$(( $(cat "$rec/count" 2>/dev/null || echo 0) + 1 ))
        echo $n > "$rec/count"
        printf '%s\\0' "$@" > "$rec/calls/$n.argv"
        env > "$rec/calls/$n.env"
        pwd -P > "$rec/calls/$n.cwd"
        sub="$1-$2"
        k=$(( $(cat "$rec/counters/$sub" 2>/dev/null || echo 0) + 1 ))
        echo $k > "$rec/counters/$sub"
        dir="$rec/responses/$sub"
        if [ -f "$dir/$k.exit" ]; then
          idx=$k
        else
          idx=$(ls "$dir" 2>/dev/null | grep '\\.exit$' | sed 's/\\.exit$//' | sort -n | tail -1)
        fi
        if [ -z "$idx" ]; then
          echo '{"ok":false,"error":"unscripted lody subcommand"}'
          exit 97
        fi
        cat "$dir/$idx.err" >&2
        cat "$dir/$idx.out"
        exit $(cat "$dir/$idx.exit")

        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    /// 按调用顺序返回所有调用
    var calls: [Call] {
        let count = (try? String(contentsOf: recordDir.appendingPathComponent("count"), encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        guard count > 0 else { return [] }
        return (1...count).map { n in
            let base = recordDir.appendingPathComponent("calls")
            let argv = (try? Data(contentsOf: base.appendingPathComponent("\(n).argv")))
                .map { $0.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) } } ?? []
            let cwd = (try? String(contentsOf: base.appendingPathComponent("\(n).cwd"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let env = (try? String(contentsOf: base.appendingPathComponent("\(n).env"), encoding: .utf8)) ?? ""
            let keys = Set(env.split(separator: "\n").compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
            return Call(argv: argv, workingDirectory: cwd, environmentKeys: keys)
        }
    }

    func environmentSnapshot() -> EnvironmentSnapshot {
        EnvironmentSnapshot(
            resolvedPATH: "\(executable.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin",
            git: CLIProbeStatus(name: "git", isInstalled: true, executablePath: "/usr/bin/git"),
            gh: CLIProbeStatus(name: "gh", isInstalled: false),
            engines: [.lody: CLIProbeStatus(name: "lody", isInstalled: true, executablePath: executable.path)],
            githubAuth: GitHubAuthSnapshot(isAuthenticated: true, username: "reviewer"),
            discoveredModels: [:]
        )
    }
}
