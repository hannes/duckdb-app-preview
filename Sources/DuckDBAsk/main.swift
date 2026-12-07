// `duckdb-ask`: the Ask agent of the DuckDB app as a command-line program, for where the app is
// not (a Linux host with a GPU, for the evaluation rounds; it builds on a Mac as well).
//
//   duckdb-ask "<question>" [--then "<follow-up>"]... [--database <file>] [--model <file.gguf>]
//                [--rows <n>] [--steps <n>] [--pipeline] [--json <file>] [--json-rows <n>]
//                [--llama-server <file>] [--knowledge <folder>] [--models <folder>] [--cache <folder>] [--gpu-layers <n>]
//
// It is the app's `DuckDB --ask` and nothing else: the same code (Sources/AskCommandLine),
// the same options, the same printed lines and the same JSON, so that an evaluation can drive
// either. `duckdb-ask --ask "<question>" ...`, the app's spelling, works too.
//
// What it needs and where it looks is at the head of Sources/AssistantLlama/LlamaRuntime.swift;
// docs/DEVELOPING.md, "duckdb-ask on Linux", has the build and the options.
import AskCommandLine
import Foundation

var arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == AskCommand.argument { arguments.removeFirst() }

// The home folder in effect, as the app has it (Surroundings.home): what the environment
// says, when it is a path; else the account's.
let environment = ProcessInfo.processInfo.environment
let home = ["CFFIXED_USER_HOME", "HOME"].lazy.compactMap { environment[$0] }.first { $0.hasPrefix("/") } ?? NSHomeDirectory()

AskCommand.run(arguments, home: home, program: "duckdb-ask")
