import Foundation

public enum RunCLI {
    private static let usage = """
    Usage
      highwater run [--bind-mcp] [--memory 6GiB] [--disk-growth 4GiB] -- command [arguments...]
      highwater mcp [--bind-run]
      highwater query <read-tool> --json [--offset N] [--limit 1...12] [--project UUID]
      highwater query preflight --json [--task build] [--workers N] [--memory-bytes N] [--disk-bytes N]
      highwater query events --json [--cursor CURSOR]
      highwater query compare_runs --json --session UUID --baseline UUID
      highwater status --json [--limit 1...200]
      highwater runs --json [--limit 1...200]
    Use --bind-mcp only with a dedicated client that passes the HIGHWATER_MCP_FD
    pipe to its direct mcp --bind-run child. Never bind a shared service.
    Limits are alerts only. Highwater installs no hard OS quota.
    Disk growth covers the whole project, including concurrent runs.
    """

    static func bytes(_ text: String) -> Int64? {
        let units: [(String, Int64)] = [("TiB", 1 << 40), ("GiB", 1 << 30), ("MiB", 1 << 20),
                                         ("KiB", 1 << 10), ("B", 1), ("", 1)]
        guard text.utf8.count <= 40, let (unit, scale) = units.first(where: { text.hasSuffix($0.0) }) else { return nil }
        let number = String(text.dropLast(unit.count))
        let parts = number.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let amount = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let value = amount * Decimal(scale)
        guard value >= 1, value <= Decimal(Int64.max) else { return nil }
        return NSDecimalNumber(decimal: value).int64Value
    }

    private static func warn(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    static func readRequest(_ arguments: [String]) -> AgentRequest? {
        guard arguments.count >= 2, arguments.count.isMultiple(of: 2),
              arguments[1] == "--json" else { return nil }
        let name = arguments[0].replacingOccurrences(of: "-", with: "_")
        guard let tool = AgentRequest.Tool(rawValue: name.hasPrefix("highwater_") ? name : "highwater_" + name),
              tool.isReadOnly, tool != .requestStatus else { return nil }
        let fields = tool.arguments.required + tool.arguments.optional
        var args = [String: Any]()
        for i in stride(from: 2, to: arguments.count, by: 2) {
            let flag = arguments[i]
            let raw = arguments[i + 1]
            guard let key = fields.first(where: {
                let name = $0.replacingOccurrences(of: "ID", with: "-id")
                    .replacingOccurrences(of: "Bytes", with: "-bytes")
                return flag == "--" + name || flag == "--" + $0
            }), args[key] == nil else { return nil }
            if AgentRequest.schema(key)["type"] as? String == "integer" {
                guard let value = Int64(raw) else { return nil }
                args[key] = value
            } else {
                args[key] = raw
            }
        }
        return AgentRequest.parse(tool, arguments: args)
    }

    public static func main() -> Never {
        let args = CommandLine.unsafeArgv
        let count = Int(CommandLine.argc)
        func option(_ index: Int) -> String? {
            guard index < count, let raw = args[index], strnlen(raw, 64) < 64 else { return nil }
            return String(validatingCString: raw)
        }
        func invalid() -> Never { warn(usage); exit(64) }
        switch option(1) {
        case "--help", "-h":
            print(usage)
            exit(0)
        case "mcp":
            guard count == 2 || (count == 3 && option(2) == "--bind-run") else { invalid() }
            var service = MCPServer()
            if count == 3, let proof = takeBinding() {
                service.query = { Wire.agentRequest($0, proof: proof) }
            }
            service.run()
        case "query":
            guard let input = readRequest(Array(CommandLine.arguments.dropFirst(2))) else { invalid() }
            let reply = Wire.agentRequest(input)
            guard var data = try? JSONSerialization.data(withJSONObject: reply.structuredContent,
                                                          options: [.sortedKeys, .withoutEscapingSlashes]) else { exit(70) }
            data.append(10)
            FileHandle.standardOutput.write(data)
            exit(reply.isError ? 69 : 0)
        case "run":
            var memory: Int64?
            var disk: Int64?
            var index = 2
            var bind = false
            while option(index) != "--" {
                if option(index) == "--bind-mcp", !bind {
                    bind = true
                    index += 1
                    continue
                }
                guard let value = option(index + 1), let limit = bytes(value) else { invalid() }
                switch option(index) {
                case "--memory" where memory == nil: memory = limit
                case "--disk-growth" where disk == nil: disk = limit
                default: invalid()
                }
                index += 2
            }
            index += 1
            guard index < count, let command = args[index], command.pointee != 0 else { invalid() }
            let deadline = Wire.deadline(milliseconds: 240)
            let proof = bind ? prepareBinding() : nil
            if bind && proof == nil { warn("Highwater could not prepare a dedicated client binding.") }
            let request = Wire.Request(operation: .register, memoryBytes: memory, diskGrowthBytes: disk,
                                       bindingProof: proof)
            if Wire.request(request, directory: Wire.directory, deadline: deadline) == nil {
                warn("Highwater could not register this run. Run monitoring and budgets are inactive.")
            } else if memory != nil || disk != nil {
                warn("Highwater budgets are alerts only. No hard OS quota is installed. Disk growth covers the whole project.")
            }
            // Keep the original argv bytes, descriptors, terminal, and process identity.
            execvp(command, args.advanced(by: index))
            let missing = errno == ENOENT
            warn(missing ? "Highwater could not find the command." : "Highwater could not start the command.")
            exit(missing ? 127 : 126)
        case "runs", "status":
            guard option(2) == "--json" else { invalid() }
            var limit = 20
            if count == 5, option(3) == "--limit", let raw = option(4), let value = Int(raw),
               (1...200).contains(value) {
                limit = value
            } else if count != 3 { invalid() }
            let operation: Wire.Operation = option(1) == "runs" ? .runs : .status
            guard let page = query(operation, limit: limit, directory: Wire.directory),
                  var data = try? page.data() else {
                warn("Highwater is unavailable.")
                exit(69)
            }
            data.append(10)
            FileHandle.standardOutput.write(data)
            exit(0)
        default:
            invalid()
        }
    }

    static func query(_ operation: Wire.Operation, limit: Int, directory: String) -> Wire.Page? {
        var result = Wire.Page()
        let deadline = Wire.deadline(milliseconds: 2000)
        repeat {
            let request = Wire.Request(operation: operation, cursor: result.nextCursor,
                                       limit: min(20, limit - result.rows.count))
            guard let page = Wire.request(request, directory: directory, deadline: deadline),
                  page.rows.count <= limit - result.rows.count,
                  page.nextCursor == nil || (!page.rows.isEmpty && page.nextCursor == result.rows.count + page.rows.count)
            else { return nil }
            result.rows += page.rows
            result.observedAt = page.observedAt
            result.nextCursor = page.nextCursor
            result.truncated = page.nextCursor != nil
            if page.coverage != "live" { result.coverage = "partial" }
        } while result.truncated && result.rows.count < limit
        return result
    }
}
