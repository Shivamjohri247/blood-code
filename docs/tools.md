# Adding a tool

blood-code dispatches tools through a static compile-time registry in `agent/tools/`.

1. **Implement the tool** — add a `pub fn tool_<name>(input: str) -> str fails { ToolError } needs { ... }` in `agent/tools/<name>.blood` (same `namespace agent` as `mod.blood`, so `execute_tool` calls it by bare name).

2. **Declare its spec** — push a `ToolSpec { pub name: str, pub description: str, pub schema: str }` (defined in `agent/events.blood`) into the `Vec` returned by `tool_specs()` in `agent/tools/mod.blood`.

3. **Wire dispatch** — add an arm `if name == "<name>" { return tool_<name>(input) }` to `execute_tool()` in `agent/tools/mod.blood`, and grow its `needs { ... }` clause (and the app member's cap union in `blood-code/package.blood`) with every capability the tool uses (`std.sys.Fs`, `std.sys.Net`, `std.sys.Process`, `std.regex`, `std.tasks`, …).

4. **Test** — add `agent/tools/<name>_tests.blood` exercising the tool through `execute_tool` (use `std.sys.MemFs()` + `provide` for filesystem tools).

5. **Finish gate** — `blood check && blood lint && blood test`.
