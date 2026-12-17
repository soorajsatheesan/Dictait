#!/bin/bash
# Run the pure Studio and speech rules in the Swift interpreter without packaging an app.
set -euo pipefail
cd "$(dirname "$0")/.."
{
  echo 'import Foundation'
  echo 'enum AppPaths { static let support = NSTemporaryDirectory() }'
  echo 'func writeAtomicFile(_ path: String, data: Data) throws { try data.write(to: URL(fileURLWithPath: path)) }'
  cat native/studio.swift
  sed -n '/^func soundKey(/,/^private func emitDictation(/{ /^private func emitDictation(/!p; }' native/speech.swift
  cat <<'SWIFT'
var state = Studio()
state.projects = "Atlas => app coordinator => AppCoordinator\nOther => app coordinator => Different"
let rules = state.rules(["document":"file:///src/Atlas/src/App.swift"])
precondition(rules.count == 1 && rules.first?["word"] == "AppCoordinator")
precondition(state.rules(["window":"Atlas", "secure":true]).isEmpty)
precondition(state.rules(["window":"Unknown"]).isEmpty)
let request: [String:Any] = ["vocabulary": rules + [["word":"Sooraj","alias":"Suraj"],["word":"Truffaire","alias":"Truffa"]], "phonetic": true]
precondition(personalSpelling("Surajj, Trufaire and app coordinator.", request) == "Sooraj, Truffaire and AppCoordinator.")
precondition(personalSpelling("surajj@example.org and Surajit", request) == "surajj@example.org and Surajit")
precondition(personalSpelling("Surajj", ["vocabulary":request["vocabulary"]!]) == "Surajj")
precondition(Studio.correction("Meet Suraj today", "Meet Sooraj today") == "suraj|Sooraj")
precondition(Studio.correction("Meet Suraj", "Meet Suraj tomorrow") == nil)
precondition(Studio.correction("Meet Suraj", "Met Sooraj") == nil)
for (speech, expected) in [
    ("Create a function called get user details.", "getUserDetails()"),
    ("file name app coordinator dot swift", "app_coordinator.swift"),
    ("Hex hash double F zero zero double F.", "#FF00FF"),
    ("localhost three thousand", "localhost:3000"), ("Local host 3,000.", "localhost:3000"),
    ("margin sixteen pixels", "margin: 16px;"), ("NPM run dev.", "npm run dev"),
    ("I said npm run dev.", "I said npm run dev."), ("camel case user settings","userSettings")
] { precondition(Studio.developerText(speech) == expected, speech) }
let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
try "func fetchUserDetails() {}".write(to:dir.appendingPathComponent("AppCoordinator.swift"),atomically:true,encoding:.utf8)
let names = Studio.importNames(dir)
precondition(names.contains("fetch user details => fetchUserDetails") && names.contains("app coordinator => AppCoordinator"))
state.blocks["Draft"] = state.appending("First", to: "Draft")
state.blocks["Draft"] = state.appending("Second", to: "Draft")
state.blocks["Context"] = state.appending("An app", to: "Context")
precondition(state.blocks["Draft"] == "First\n\nSecond" && state.blocks["Context"] == "An app")
let restored = try JSONDecoder().decode(Studio.self, from: JSONEncoder().encode(state))
precondition(restored.blocks == state.blocks)
print("Studio checks passed")
SWIFT
} | swift -
node <<'JS'
const assert = require('node:assert/strict')
const ts = require('typescript')
const source = require('node:fs').readFileSync('src/renderer/src/lib/prompt.ts', 'utf8')
const mod = {}
Function('exports', ts.transpile(source, { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }))(mod)
assert.equal(mod.composePrompt({Draft:'private', Context:' ', Task:'One\nTwo', Output:' A report ', Constraints:'Local only'}),
  'Task\nOne\nTwo\n\nConstraints\nLocal only\n\nOutput\nA report')
assert.equal(mod.composePrompt({Draft:'separate'}), '')
console.log('Prompt checks passed')
JS
