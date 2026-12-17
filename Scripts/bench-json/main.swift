import Foundation
import JavaScriptCore

// Times Hop's JSON index on the files given: parsing, then getting the
// viewer's folding ready. --compare also times Foundation's
// JSONSerialization and JavaScriptCore's JSON.parse, for scale (files under
// 1 GB only). Built by Scripts/bench-json.sh with full optimisation.

func seconds(_ body: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Double(info.phys_footprint) / 1_048_576
}

let compare = CommandLine.arguments.contains("--compare")
let files = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
guard !files.isEmpty else {
    FileHandle.standardError.write(Data("usage: Scripts/bench-json.sh <file.json> [more.json ...] [--compare]\n".utf8))
    exit(2)
}
print("file                         MB      values   parse ms    MB/s  index MB  folding ms  footprint MB", compare ? "  JSONSerialization ms   JSC ms" : "")
for path in files {
    // Mapped, as Hop maps a large file: pages come in as the parser reaches them.
    let data = try! Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
    let mb = Double(data.count) / 1_048_576
    var doc: JSONDocument?
    var best = Double.infinity
    let runs = data.count > 1 << 30 ? 2 : data.count > 200 << 20 ? 3 : 7
    for _ in 0..<runs {
        doc = nil
        let t = seconds {
            switch JSONDocument.parse(data) {
            case .success(let d): doc = d
            case .failure(let e): fatalError("\(path): \(e.message) at \(e.offset)")
            }
        }
        best = min(best, t)
    }
    var folding: JSONFolding?
    let foldTime = seconds {
        var f = JSONFolding(document: doc!)
        f.expandToFit()
        folding = f
    }
    let nodes = doc!.nodes.count
    var line = String(format: "%@ %8.1f %11d %10.1f %7.0f %9.1f %11.1f %13.0f",
                      (path as NSString).lastPathComponent.padding(toLength: 24, withPad: " ", startingAt: 0),
                      mb, nodes, best * 1000, mb / best, Double(doc!.nodes.bytes) / 1_048_576, foldTime * 1000, footprintMB())
    _ = folding?.rowCount
    if compare, data.count < 1 << 30 {
        doc = nil
        folding = nil
        let foundation = seconds { _ = try! JSONSerialization.jsonObject(with: data) }
        let context = JSContext()!
        let jsc = seconds {
            let text = String(decoding: data, as: UTF8.self)
            context.setObject(text, forKeyedSubscript: "text" as NSString)
            context.exception = nil
            context.evaluateScript("JSON.parse(text).length")
            if let exception = context.exception {
                fatalError("\(path): JavaScriptCore JSON.parse failed: \(exception)")
            }
        }
        line += String(format: " %18.0f %8.0f", foundation * 1000, jsc * 1000)
    }
    print(line)
}
