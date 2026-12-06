import Foundation

/// The MCP server built into every toolset image at `/opt/minions/mcp/server.py` (toolsets,
/// D-043). Standard-library Python 3 only (the toolchain image has it), stdio JSON-RPC 2.0, one
/// message per line: `initialize`, `ping`, `tools/list`, `tools/call`. It serves every toolset
/// under `/opt/minions/toolsets/` (or `$MINIONS_TOOLSETS`). A tool runs its manifest command with
/// the JSON arguments on standard input, in the current directory (the task's workspace), with a
/// time limit; a command item naming a file in the toolset's folder is given its full path.
/// The app calls it inside the task's offline sandbox; any MCP client can run the image the same
/// way: `container run -i <image> python3 /opt/minions/mcp/server.py`.
public enum ToolsetMCPServer {
    public static let path = "/opt/minions/mcp/server.py"
    public static let toolsetsRoot = "/opt/minions/toolsets"
    public static let protocolVersion = "2025-06-18"

    public static let python = #"""
        #!/usr/bin/env python3
        # MLX-Minions toolset MCP server (stdio, JSON-RPC 2.0). Standard library only.
        import json, os, subprocess, sys

        ROOT = os.environ.get("MINIONS_TOOLSETS", "/opt/minions/toolsets")
        PROTOCOL = "2025-06-18"
        TIMEOUT = int(os.environ.get("MINIONS_TOOL_TIMEOUT", "120"))
        CAP = 64 * 1024

        def load():
            tools = {}
            if not os.path.isdir(ROOT):
                return tools
            for entry in sorted(os.listdir(ROOT)):
                folder = os.path.join(ROOT, entry)
                try:
                    with open(os.path.join(folder, "toolset.json"), encoding="utf-8") as f:
                        manifest = json.load(f)
                except Exception:
                    continue
                prefix = manifest["name"].replace("-", "_")
                for tool in manifest.get("tools", []):
                    tools[prefix + "__" + tool["name"]] = (folder, tool)
            return tools

        def call(tools, name, arguments):
            if name not in tools:
                return {"content": [{"type": "text", "text": "No tool named " + name}], "isError": True}
            folder, tool = tools[name]
            argv = [os.path.join(folder, a) if os.path.isfile(os.path.join(folder, a)) else a for a in tool["command"]]
            try:
                done = subprocess.run(argv, input=json.dumps(arguments or {}).encode(), capture_output=True,
                                      timeout=TIMEOUT, env=dict(os.environ, TOOLSET_DIR=folder))
            except subprocess.TimeoutExpired:
                return {"content": [{"type": "text", "text": "The tool timed out after %d s" % TIMEOUT}], "isError": True}
            except OSError as error:
                return {"content": [{"type": "text", "text": "The tool could not start: %s" % error}], "isError": True}
            text = done.stdout[:CAP].decode("utf-8", "replace")
            if done.returncode != 0:
                text += "\n[exit %d] %s" % (done.returncode, done.stderr[:CAP].decode("utf-8", "replace"))
            return {"content": [{"type": "text", "text": text}], "isError": done.returncode != 0}

        def handle(tools, message):
            method, params = message.get("method"), message.get("params") or {}
            if method == "initialize":
                return {"protocolVersion": params.get("protocolVersion", PROTOCOL),
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "mlx-minions-toolsets", "version": "1"}}
            if method == "ping":
                return {}
            if method == "tools/list":
                return {"tools": [{"name": n, "description": t["description"], "inputSchema": t["inputSchema"]}
                                  for n, (_, t) in sorted(tools.items())]}
            if method == "tools/call":
                return call(tools, params.get("name", ""), params.get("arguments"))
            raise LookupError(method)

        def main():
            tools = load()
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                try:
                    message = json.loads(line)
                except ValueError:
                    reply = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}
                    print(json.dumps(reply), flush=True)
                    continue
                if "id" not in message:
                    continue  # a notification, e.g. notifications/initialized
                try:
                    reply = {"jsonrpc": "2.0", "id": message["id"], "result": handle(tools, message)}
                except LookupError as error:
                    reply = {"jsonrpc": "2.0", "id": message["id"],
                             "error": {"code": -32601, "message": "Method not found: %s" % error}}
                print(json.dumps(reply), flush=True)

        main()
        """#

    /// The JSON-RPC lines for one tool call: initialize, initialized, then tools/call (id 2).
    public static func callRequest(tool: String, argumentsJSON: String) -> String {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) ?? [String: Any]()
        let messages: [[String: Any]] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": [
                    "protocolVersion": protocolVersion, "capabilities": [String: Any](),
                    "clientInfo": ["name": "mlx-minions", "version": "1"],
                ],
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": tool, "arguments": arguments],
            ],
        ]
        return messages.compactMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n") + "\n"
    }

    /// The tool result from the server's output: its text and whether it is an error.
    public static func parseCall(_ output: String) -> (text: String, isError: Bool) {
        for line in output.split(separator: "\n") {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                object["id"] as? Int == 2
            else { continue }
            if let error = object["error"] as? [String: Any] {
                let why = error["message"] as? String ?? "unknown error"
                return ("The toolset server refused the call: \(why)", true)
            }
            let result = object["result"] as? [String: Any] ?? [:]
            let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                .joined(separator: "\n")
            return (text, result["isError"] as? Bool ?? false)
        }
        return ("The toolset server gave no answer.", true)
    }
}
