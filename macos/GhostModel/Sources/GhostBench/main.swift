import Foundation
import GhostEngine

// Development only: times the engine the service uses. GhostBench <model folder> <files.tsv> <mlx.metallib> < prompts.jsonl
// Each line: {"prompt": …, "fresh": true to drop the cache first}, plus anything else, which is copied to the answer.
let a = CommandLine.arguments
guard a.count == 4 else { fatalError("GhostBench <model folder> <files.tsv> <mlx.metallib>") }
GhostEngine.useKernels(URL(fileURLWithPath: a[3]))
let clock = ContinuousClock()
func ms(_ d: Duration) -> Double { d / .milliseconds(1) }

var begin = clock.now
let engine = try GhostEngine(folder: URL(fileURLWithPath: a[1]), files: URL(fileURLWithPath: a[2]))
let load = ms(clock.now - begin)
begin = clock.now
try engine.warm()
FileHandle.standardError.write(Data("load \(load) ms, warm \(ms(clock.now - begin)) ms\n".utf8))

while let line = readLine() {
    guard var row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let prompt = row["prompt"] as? String else { continue }
    if row["fresh"] as? Bool == true { engine.forget() }
    // The pause of someone typing; without it the GPU never slows down and the times come out too good.
    Thread.sleep(forTimeInterval: 0.15)
    begin = clock.now
    let r = try engine.complete(prompt, cancelled: { false })
    row["ms"] = ms(clock.now - begin)
    row["text"] = r?.text
    row["reused"] = r?.reused
    row["footprintMB"] = GhostEngine.footprintMB
    row["prompt"] = nil
    print(String(decoding: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
}
