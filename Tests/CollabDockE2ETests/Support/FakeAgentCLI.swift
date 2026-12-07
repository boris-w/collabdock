import Foundation
@testable import CollabDockCore

/// 假的 CLI（默认 `lody`）：一个 /bin/sh 脚本，记录收到的参数、环境变量、工作目录和 PID，
/// 然后按预设回放 JSON 输出与退出码。用来验证宿主真实传给 CLI 的东西（派发参数、Token 剥离、Prompt 隔离），
/// 而不依赖任何真实服务。
struct FakeAgentCLI {
    let executable: URL
    let recordDir: URL

    /// - Parameters:
    ///   - name: 可执行文件名（决定 PATH 查找名，如 `lody`）
    ///   - stdoutLines: 回放到 stdout 的行（JSON）
    ///   - exitCode: 退出码
    ///   - stderr: 回放到 stderr 的内容
    ///   - hangSeconds: >0 时先启动一个子进程 sleep 并等待它，用来模拟长时间运行（以及会派生子进程的真实 CLI）
    ///   - leftoverChildSeconds: >0 时启动一个子进程 sleep 但**不等它**，CLI 自己照常输出并退出；
    ///     子进程继承 stdout，CLI 退出后仍占着输出管道（模拟 npx / node 留下的后代进程）
    init(
        in directory: URL,
        name: String = "lody",
        stdoutLines: [String],
        exitCode: Int32 = 0,
        stderr: String = "",
        hangSeconds: Int = 0,
        leftoverChildSeconds: Int = 0
    ) throws {
        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        recordDir = directory.appendingPathComponent("record-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recordDir, withIntermediateDirectories: true)
        executable = bin.appendingPathComponent(name)

        try (stdoutLines.joined(separator: "\n") + "\n")
            .write(to: recordDir.appendingPathComponent("stdout.jsonl"), atomically: true, encoding: .utf8)
        try stderr.write(to: recordDir.appendingPathComponent("stderr.txt"), atomically: true, encoding: .utf8)

        let rec = recordDir.path
        let hang: String
        if hangSeconds > 0 {
            hang = "sleep \(hangSeconds) &\necho $! > '\(rec)/child_pid'\nwait\n"
        } else if leftoverChildSeconds > 0 {
            hang = "sleep \(leftoverChildSeconds) &\necho $! > '\(rec)/child_pid'\n"
        } else {
            hang = ""
        }
        let script = """
        #!/bin/sh
        printf '%s\\0' "$@" > '\(rec)/argv'
        env > '\(rec)/env'
        pwd -P > '\(rec)/cwd'
        echo $$ > '\(rec)/pid'
        touch '\(rec)/started'
        \(hang)cat '\(rec)/stderr.txt' >&2
        cat '\(rec)/stdout.jsonl'
        exit \(exitCode)

        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    var argv: [String] {
        guard let data = try? Data(contentsOf: recordDir.appendingPathComponent("argv")) else { return [] }
        return data.split(separator: 0, omittingEmptySubsequences: false)
            .dropLast()
            .map { String(decoding: $0, as: UTF8.self) }
    }

    var environmentKeys: Set<String> {
        guard let text = try? String(contentsOf: recordDir.appendingPathComponent("env"), encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").compactMap { line in
            line.split(separator: "=", maxSplits: 1).first.map(String.init)
        })
    }

    var workingDirectory: String? {
        (try? String(contentsOf: recordDir.appendingPathComponent("cwd"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasStarted: Bool {
        FileManager.default.fileExists(atPath: recordDir.appendingPathComponent("started").path)
    }

    func recordedPID(_ file: String = "pid") -> pid_t? {
        (try? String(contentsOf: recordDir.appendingPathComponent(file), encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// 取某个参数后面紧跟的值（如 `--local-project` → 路径）
    func value(after flag: String) -> String? {
        let args = argv
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    /// 为假 CLI 构造一个环境快照：只登记这一个引擎
    func environmentSnapshot(engine: AgentEngine) -> EnvironmentSnapshot {
        EnvironmentSnapshot(
            resolvedPATH: "\(executable.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin",
            git: CLIProbeStatus(name: "git", isInstalled: true, executablePath: "/usr/bin/git"),
            gh: CLIProbeStatus(name: "gh", isInstalled: false),
            engines: [engine: CLIProbeStatus(name: executable.lastPathComponent, isInstalled: true, executablePath: executable.path)],
            githubAuth: GitHubAuthSnapshot(isAuthenticated: true, username: "reviewer"),
            discoveredModels: [:]
        )
    }
}

func isProcessAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0
}
