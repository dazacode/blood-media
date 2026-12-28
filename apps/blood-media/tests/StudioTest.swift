// End-to-end tests against a compiled CLI. Use deterministic patterns and
// explicitly constructed Y4M and PCM data, independent of the media codecs.
import Foundation
import Darwin
import CoreGraphics
import ImageIO

let fs = FileManager.default
let binary = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let root = fs.temporaryDirectory.appendingPathComponent("blood-studio-\(UUID())")
let hardware = CommandLine.arguments.contains("--hardware")

func path(_ file: String) -> URL { root.appendingPathComponent(file) }
func read(_ file: String) -> Data { try! Data(contentsOf: path(file)) }

func check(_ value: @autoclosure () -> Bool, _ reason: String, line: Int = #line) throws {
    if !value() { throw NSError(domain: "StudioTest", code: line, userInfo: [NSLocalizedDescriptionKey: reason]) }
}

@discardableResult
func run(_ args: [String], reject: Bool = false, optional: Bool = false) throws -> String {
    let task = Process()
    task.executableURL = binary
    task.currentDirectoryURL = root
    task.arguments = args
    let logs = Pipe()
    task.standardError = logs
    try task.run()
    let msg = String(decoding: logs.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    let label = args.joined(separator: " ")
    try check(task.terminationReason == .exit, "abnormal exit \(label)")
    if optional && task.terminationStatus != 0 && msg.contains("Unsupported") {
        print("SKIP unsupported device configuration \(label)")
        return msg
    }
    try check((task.terminationStatus == 0) != reject, "\(label)\n\(msg.prefix(360))")
    return msg
}

let width = 320, height = 180, area = width * height
let offsets = [0, 4, -3, 4, 0, -4, 0, 3, -2, 0, 4, 0]

func movie(_ file: String, _ w: Int, _ h: Int, _ format: String, _ frames: [Data],
           aspect: String = "1:1", cicp: String? = nil, scan: String = "p") throws {
    let tags = cicp.map { " XBMCICP=" + $0 } ?? ""
    var data = Data("YUV4MPEG2 W\(w) H\(h) F60:1 I\(scan) A\(aspect) C\(format)\(tags)\n".utf8)
    for pixels in frames {
        data.append(contentsOf: "FRAME\n".utf8)
        data.append(pixels)
    }
    try data.write(to: path(file), options: .withoutOverwriting)
}

func planes(_ file: String, _ w: Int = width, _ h: Int = height,
            size: Int? = nil, count: Int = 6) throws -> [[UInt8]] {
    let data = read(file)
    let header = String(decoding: data.prefix(while: { $0 != 10 }), as: UTF8.self)
    try check(header.hasPrefix("YUV4MPEG2 W\(w) H\(h) F60:1 Ip "), "\(file) header \(header)")
    let step = size ?? (w * h * 3 / 2)
    var pos = header.utf8.count + 1
    var frames = [[UInt8]]()
    for _ in 0..<count {
        try check(pos + 6 + step <= data.count && data[pos..<pos+6] == Data("FRAME\n".utf8), "\(file) framing")
        pos += 6
        frames.append(Array(data[pos..<pos+step]))
        pos += step
    }
    try check(pos == data.count, "\(file) unexpected trailing data")
    return frames
}

func fixtures() throws {
    var seed: UInt32 = 77
    func next() -> UInt8 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return 38 + UInt8((seed >> 20) % 182)
    }
    let cells = (0..<(area / 16)).map { _ in next() }
    let uv = Data((0..<area/2).map { i in UInt8(76 + i % 103) })
    var shake = [Data]()
    for delta in offsets {
        var data = Data(capacity: area * 3 / 2)
        for y in 0..<height {
            for x in 0..<width {
                let xx = (x + width - delta) % width
                data.append(cells[y / 4 * (width / 4) + xx / 4])
            }
        }
        data.append(uv)
        shake.append(data)
    }
    try movie("shake.y4m", width, height, "420mpeg2", shake)
    try movie("src.y4m", width, height, "420mpeg2", Array(shake.prefix(6)))
    let mask = Data((0..<area).map { i in i % width < width / 2 ? UInt8(0) : 255 })
    try movie("matte.y4m", width, height, "mono", Array(repeating: mask, count: 6))
    try movie("short.y4m", width, height, "mono", [mask])
    func constant(_ code: UInt8) -> Data {
        Data(repeating: code, count: 32 * 18) + Data(repeating: 128, count: 32 * 9)
    }
    try movie("cam.y4m", 32, 18, "420mpeg2", [145,18,18,18,160,170].map(constant))
    try movie("backup.y4m", 32, 18, "420mpeg2", [85,86,87,88,89,90].map(constant))
    try movie("early.y4m", 32, 18, "420mpeg2", [constant(45)])
    var pq = Data()
    for i in 0..<(area * 3 / 2) {
        let value = i < area ? 64 + (i % width) * 876 / (width - 1) : 512
        pq.append(UInt8(value & 255))
        pq.append(UInt8(value >> 8))
    }
    try movie("hdr.y4m", width, height, "420p10", [pq,pq])
    let lut = "LUT_1D_SIZE 705\n" + (0..<705).map { i -> String in
        let t = Double(704 - i) / 704
        return "\(t) \(t) \(t)\n"
    }.joined()
    try Data(lut.utf8).write(to: path("invert.cube"))
}

@discardableResult
func effect(_ spec: String, _ result: String, from src: String = "src.y4m") throws -> String {
    try run(["studio", "-i", src, "-vf", spec, result])
}

func testProgram() throws {
    try run(["studio", "-i", "cam.y4m", "-live", "[cam]null[out]", "-delay", "2", "clock.y4m"])
    try check(read("cam.y4m") == read("clock.y4m"), "delay changed the clip or lost its tail")
    let spec = "[cam][aux]autoswitch=on=dark:hold=2[out]"
    let cmd = ["studio", "-i", "cam.y4m", "-i", "backup.y4m", "-live", spec, "-delay", "2"]
    try run(cmd + ["program.y4m"])
    let ys = try planes("program.y4m", 32, 18).map { $0[0] }
    try check(ys == [145,86,87,88,89,170], "unexpected source selection \(ys)")
    try run(["studio", "-i", "cam.y4m", "-i", "early.y4m", "-live", spec, "unexpected.y4m"], reject:true)
    try check(!fs.fileExists(atPath: path("unexpected.y4m").path), "failed switch left a partial program")
    let frame = Data(repeating: 85, count: 32 * 18) + Data(repeating: 128, count: 32 * 9)
    for aspect in ["4:3", "0:0", "2:2"] {
        let aux = "backup-aspect-\(aspect.prefix(1)).y4m"
        try movie(aux, 32, 18, "420mpeg2", Array(repeating: frame, count: 6), aspect: aspect)
        let file = "program-\(aspect.prefix(1)).y4m"
        let args = ["studio", "-i", "cam.y4m", "-i", aux, "-live", spec, file]
        if aspect == "2:2" {
            try run(args)
            try check(read(file).starts(with: read("cam.y4m").prefix(while: { $0 != 10 })),
                      "equivalent source changed the program aspect")
            let program = try planes(file, 32, 18)
            try check(program[2][0] == 85, "backup never selected")
        } else {
            try run(args, reject:true)
            try check(!fs.fileExists(atPath: path(file).path), "aspect mismatch left a recording")
        }
    }
    // A Y4M stream declares the field order once, before the delayed queue drains.
    let dark = Data(repeating: 18, count: 32 * 18) + Data(repeating: 128, count: 32 * 9)
    for order in ["p","t","b","m","?"] {
        try movie("feed-\(order).y4m", 32, 18, "420mpeg2", [dark,dark,dark,dark,dark,dark], scan:order)
        try movie("other-\(order).y4m", 32, 18, "420mpeg2", Array(repeating: frame, count: 6), scan:order)
    }
    for (a,b) in [("p","t"),("b","p"),("t","b"),("p","m"),("m","m"),("?","p"),("t","t"),("b","b"),("?","?")] {
        let file = "fields-\(a)-\(b).y4m"
        let args = ["studio", "-i", "feed-\(a).y4m", "-i", "other-\(b).y4m", "-live", spec, "-delay", "2", file]
        if a == b && a != "m" {
            try run(args)
            try check(read(file) == read("other-\(b).y4m"), "field order changed after drain for \(a)")
        } else {
            try run(args, reject:true)
            try check(!fs.fileExists(atPath: path(file).path), "incompatible fields left a recording")
        }
    }
    try run(cmd + ["cam.y4m"], reject:true)
    try check(read("cam.y4m") == read("clock.y4m"), "existing file changed")
    try run(["studio", "-i", "src.y4m", "-live", "[a]colorscope=x=4:y=6:w=16:h=10[out]", "scope.y4m"])
    print("PASS switch, field order, delayed drain, portable scope and exclusive recording")
}

// Bound the wait for each read. Do not assume a frame fits in one pipe write.
func readStreaming(_ pipe: Pipe, _ count: Int) throws -> Data {
    let fd = pipe.fileHandleForReading.fileDescriptor
    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    var data = Data()
    while data.count < count {
        try check(poll(&pfd, 1, 8000) == 1, "live output waited for EOF")
        var chunk = [UInt8](repeating: 0, count: count - data.count)
        let got = Darwin.read(fd, &chunk, chunk.count)
        try check(got > 0, "stream stopped before a complete frame")
        data.append(contentsOf: chunk.prefix(got))
    }
    return data
}

func testPipes() throws {
    let reference = read("cam.y4m")
    let expected = read("clock.y4m")
    let process = Process()
    let input = Pipe(), output = Pipe(), logs = Pipe()
    process.executableURL = binary
    process.arguments = ["studio", "-i", "pipe:0", "-live", "[in]colorscope[out]", "-delay", "2", "pipe:1"]
    process.standardInput = input
    process.standardOutput = output
    process.standardError = logs
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    let split = reference.range(of: Data("FRAME\n".utf8))!.lowerBound + 3 * (32 * 18 * 3 / 2 + 6)
    for offset in stride(from:0,to:split,by:379) {
        try input.fileHandleForWriting.write(contentsOf: reference[offset..<min(split,offset+379)])
    }
    // Three ticks in, one frame out. Keep stdin open until the delayed
    // first frame has arrived. A reader that waits for EOF would hang here.
    let firstSize = expected.range(of: Data("FRAME\n".utf8))!.lowerBound + 32 * 18 * 3 / 2 + 6
    let first = try readStreaming(output, firstSize)
    try check(first == expected.prefix(firstSize), "wrong first frame while capture was active")
    try input.fileHandleForWriting.write(contentsOf: reference[split...])
    try input.fileHandleForWriting.close()
    let tail = output.fileHandleForReading.readDataToEndOfFile()
    let metadata = logs.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try check(process.terminationStatus == 0 && first + tail == expected, "binary output or delayed tail changed")
    try check(String(decoding:metadata, as:UTF8.self).contains("rgb128"), "missing stderr scope report")
    try run(["studio","-i","cam.y4m","-i","backup.y4m","-live"],reject:true)
    // Disconnect the consumer before the header is written. The writer
    // should unwind normally instead of dying on SIGPIPE.
    let child = Process(), closed = Pipe(), diagnostics = Pipe()
    child.executableURL = binary
    child.currentDirectoryURL = root
    child.arguments = ["studio", "-i", "cam.y4m", "-live", "[in]null[out]", "-"]
    child.standardOutput = closed.fileHandleForWriting
    child.standardError = diagnostics
    try closed.fileHandleForReading.close()
    try child.run()
    try closed.fileHandleForWriting.close()
    let error = diagnostics.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    try check(child.terminationStatus != 0 && child.terminationReason == .exit && !error.isEmpty,
              "disconnected stdout was ignored or killed the process")
    print("PASS nonseekable input, output before EOF and clean binary stdout")
}

func testMatte() throws {
    let args = ["studio", "-i", "src.y4m", "-depth"]
    try run(args + ["matte.y4m", "-vf", "depth=mode=cutout", "alpha.y4m"])
    let rgba = try planes("alpha.y4m", size: area * 4)
    for pixels in rgba {
        try check(pixels[area * 3] == 0 && pixels[area * 4 - 1] == 255, "inverted alpha")
    }
    try run(args + ["matte.y4m", "-vf", "depth=mode=blur:radius=12", "portrait.y4m"])
    let src = try planes("src.y4m")
    let bokeh = try planes("portrait.y4m")
    try check(bokeh[1][0..<width/2] != src[1][0..<width/2] &&
              bokeh[1][width/2..<width] == src[1][width/2..<width], "matte blur affected the wrong region")
    try run(args + ["short.y4m", "-vf", "depth=mode=heatmap", "unfinished.y4m"], reject:true)
    try check(!fs.fileExists(atPath: path("unfinished.y4m").path), "failed depth left a partial program")
    try run(args + ["matte.y4m", "-vf", "depth=model=local.mlpackage", "both.y4m"], reject:true)
    try movie("wrong-fields.y4m", width, height, "mono", [Data(repeating: 255, count: area)], scan:"t")
    let fields = try run(args + ["wrong-fields.y4m", "-vf", "depth=mode=cutout", "field-key.y4m"], reject:true)
    try check(fields.contains("InvalidArgument") && !fs.fileExists(atPath: path("field-key.y4m").path),
              "scan mismatch must fail before the first program frame")
    let absent = try run(["studio","-i","src.y4m","-vf","depth=model=missing.mlmodelc:mode=map",
                          "absent.y4m"], reject:true)
    try check(absent.contains("NotFound") && !fs.fileExists(atPath: path("absent.y4m").path),
              "a missing model silently substituted another mask")
    try check(!fs.fileExists(atPath: path("both.y4m").path), "two focus sources left a partial clip")
    try movie("depth-pq.y4m", width, height, "420mpeg2", [Data(src[0])], cicp:"9:16:9")
    let wrong = try run(["studio", "-i", "depth-pq.y4m", "-vf", "mtldepth=model=missing.mlmodelc",
                         "misgraded.y4m"], reject:true)
    try check(wrong.contains("Unsupported") && !fs.fileExists(atPath: path("misgraded.y4m").path),
              "the model must reject conflicting color tags before loading weights")
    print("PASS synchronized depth, matte coverage, model selection and timestamp failure")
}

// Each plane has a flat background and a checkerboard foreground. A
// normalized gather that gives any weight to a foreground sample would
// contaminate the flat area, including the final column of each UV pair.
func testDefocus() throws {
    var plane = Data()
    var focus = Data()
    for p in 0..<3 {
        let w = p == 0 ? width : width / 2, h = p == 0 ? height : height / 2
        for y in 0..<h {
            for x in 0..<w {
                let foreground = x >= w / 2
                let flat = [37, 86, 171][p]
                let sample = foreground ? (x + y) % 2 == 0 ? 233 : 190 : flat
                plane.append(UInt8(sample))
                if p == 0 { focus.append(foreground ? 255 : 0) }
            }
        }
    }
    try movie("contour.y4m", width, height, "420mpeg2", [plane, plane, plane])
    try movie("focus.y4m", width, height, "mono", [focus, Data(repeating:0,count:area), Data(repeating:255,count:area)])
    let args = ["studio", "-i", "contour.y4m", "-depth", "focus.y4m", "-vf"]
    try run(args + ["mtldepth=radius=12", "gpu-portrait.y4m"])
    let result = try planes("gpu-portrait.y4m", count:3)
    try check(result[0] == Array(plane), "a subject sample leaked into the background")
    try check(result[2] == Array(plane), "a fully focused image must be byte-exact")
    for start in [0,area,area+area/4] {
        let w = start == 0 ? width : width/2
        let sample = start + w/2 + 5
        try check(result[1][sample] != plane[sample], "the new focus map did not blur a plane")
    }
    try run(args + ["vtrotate=180,mtldepth=radius=16,vtrotate=180", "native-portrait.y4m"])
    let native = try planes("native-portrait.y4m", count:3)
    try check(native[2] == Array(plane) && native[1] != native[2], "texture chain lost its map")
    try run(["studio", "-i", "src.y4m", "-vf", "mtldepth=radius=4", "no-map.y4m"], reject:true)
    try effect("mtlperson=radius=12", "vision-portrait.y4m")
    _ = try planes("vision-portrait.y4m")
    print("PASS Metal mask changes, sharp contours, NV12 chroma and Vision foreground blur")
}

// The optional reference test uses a trusted local copy of Apple's Core ML
// Depth Anything V2 Small. The sphere changes sides on a perspective grid.
func testRelativeDepth(_ pathName: String) throws {
    let model = URL(fileURLWithPath: pathName).standardizedFileURL
    try check(["mlpackage", "mlmodelc"].contains(model.pathExtension), "unsupported depth model path")
    let alias = "predict.\(model.pathExtension)"
    try fs.createSymbolicLink(at: path(alias), withDestinationURL: model)
    let w = 640, h = 360, n = w * h
    var source = [Data]()
    for dx in [-88, 88] {
        var plane = Data()
        for j in 0..<h {
            for i in 0..<w {
                var y = 134 + Double(j - 80) / 5 + 4 * Double((i / 64 + j / 20) % 2)
                if j >= 145 {
                    let z = 155.0 / Double(j - 114)
                    let x = Double(i - 320) * z / 200
                    let cell = Int(floor(x * 0.95)) + Int(floor(4.4 * z))
                    y = 156 + 31 * Double(cell & 1)
                }
                let r = hypot(Double(i - 320 - dx + 21) / 116, Double(j - 292) / 12)
                if r < 1 { y *= 0.4 + r * 0.58 }
                let a = Double(i - 320 - dx) / 99, b = Double(j - 198) / 99
                let c = 1 - a*a - b*b
                if c > 0 { y = 46 + 167 * min(1, max(0, -0.31*a - 0.61*b + 0.71 * sqrt(c))) }
                plane.append(UInt8(clamping: Int(y.rounded()) + 7 * ((i + j) % 2) - 4))
            }
        }
        plane.append(Data(repeating: 128, count:n/2))
        source.append(plane)
    }
    try movie("room.y4m", w, h, "420mpeg2", source)
    let focus = "model=\(alias):far=34:near=67"
    try effect("depth=\(focus):mode=map", "map.y4m", from:"room.y4m")
    try effect("depth=\(focus):mode=cutout", "key.y4m", from:"room.y4m")
    try effect("depth=model=\(alias):mode=heatmap", "heat.y4m", from:"room.y4m")
    try effect("mtldepth=\(focus):radius=14", "inline.y4m", from:"room.y4m")
    try run(["studio","-i","room.y4m","-depth","map.y4m","-vf","mtldepth=radius=14","replayed.y4m"])
    // The linked stage must predict on its immediate input, including the flip.
    let before = "mtlclarity=amount=0.25:flip=true"
    try effect(before, "mirrored.y4m", from:"room.y4m")
    try effect("mtldepth=\(focus):radius=14", "split.y4m", from:"mirrored.y4m")
    try effect("\(before),mtldepth=\(focus):radius=14", "chain.y4m", from:"room.y4m")
    let header = String(decoding: read("map.y4m").prefix(while: { $0 != 10 }), as: UTF8.self)
    try check(header.hasSuffix(" Cmono XCOLORRANGE=FULL"),
              "relative depth must be an ungraded, full-range plane")
    let maps = try planes("map.y4m", w, h, size:n, count:2)
    let alpha = try planes("key.y4m", w, h, size:4*n, count:2)
    let direct = try planes("inline.y4m", w, h, count:2)
    let replay = try planes("replayed.y4m", w, h, count:2)
    let heat = try planes("heat.y4m", w, h, size:3*n, count:2)
    let linked = try planes("chain.y4m", w, h, count:2)
    let split = try planes("split.y4m", w, h, count:2)
    for i in 0..<2 {
        let cx = i == 0 ? 232 : 408
        try check(maps[i][198*w+cx] > 220 && maps[i][198*w+640-cx] < 90 && maps[i][67*w+90] < 32,
                  "wrong near/far direction, orientation or stale prediction")
        try check(heat[i][n..<2*n].contains(where: { $0 != 128 }), "heatmap did not acquire color")
        try check(direct[i] != Array(source[i]) && direct[i][198*w+cx] == source[i][198*w+cx],
                  "inferred background blur bypassed or blurred the foreground")
        // Different compute devices can round the same prediction differently.
        for (predicted, saved) in [(alpha[i].suffix(n), maps[i][...]), (direct[i][...], replay[i][...]),
                                   (linked[i][...], split[i][...])] {
            let total = zip(predicted,saved).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            try check(total < saved.count, "mean difference exceeded one code per sample")
        }
    }
    try run(["studio", "-i", "room.y4m", "-depth", "map.y4m", "-vf",
             "depth=model=\(alias):mode=map", "two-sources.y4m"], reject:true)
    print("PASS monocular focus tracks the near object, drives cutout and heatmap and replays through Metal")
}

func testScaleAndHdr() throws {
    let w = 96, h = 54
    let sw = w * 2, sh = h * 2
    let step = Data((0..<(w*h)).map { i in i % w < w/2 ? UInt8(36) : 208 })
    let chroma = Data(repeating:128, count:w*h/2)
    try movie("step.y4m", w,h,"420mpeg2", [step + chroma])
    try effect("mtledgescale=percent=200", "antiring.y4m", from:"step.y4m")
    try effect("edgescale=\(sw):\(sh)", "bounded.y4m", from:"step.y4m")
    let gpu = try planes("antiring.y4m",sw,sh,count:1)[0]
    let cpu = try planes("bounded.y4m",sw,sh,count:1)[0]
    try check(gpu == cpu, "2x reference and hardware disagree on a step")
    for y in 0..<sh {
        let row = gpu[y*sw..<(y+1)*sw]
        try check(row.min() == 36 && row.max() == 208 &&
                  zip(row, row.dropFirst()).allSatisfy { $0 <= $1 }, "ringing on a luma step")
    }

    var ramp = Data(capacity: w * h)
    for _ in 0..<h {
        for x in 0..<w {
            let level = 16 + (x * 219) / (w - 1)
            ramp.append(UInt8(level))
        }
    }
    try movie("ramp.y4m", w, h, "420mpeg2", [ramp + chroma])
    func words(_ b: [UInt8]) -> [Int] {
        stride(from:0,to:b.count,by:2).map { Int(b[$0]) + 256 * Int(b[$0+1]) }
    }
    for (kind, code, other) in [("pq",16,"hlg"),("hlg",18,"pq")] {
        let prepare = "autohdr=transfer=\(kind):peak=1000:white=203"
        let display = "citonemap=transfer=\(kind):peak=1000"
        let host = "metal-\(kind).y4m"
        let reference = "pure-\(kind).y4m"
        try effect("mtl" + prepare, host, from:"ramp.y4m")
        try effect(prepare, reference, from:"ramp.y4m")
        let label = " XBMCICP=9:\(code):9"
        try check(String(decoding:read(host).prefix(while: {$0 != 10}),as:UTF8.self).contains(label), "missing \(kind) CICP")
        let metal = try words(planes(host,w,h,size:w*h*3,count:1)[0])
        let pure = try words(planes(reference,w,h,size:w*h*3,count:1)[0])
        try check(zip(metal,pure).allSatisfy { abs($0 - $1) <= 1 }, "\(kind) neutral ramp parity")
        let row = metal[0..<w]
        try check(row.last! > row.first! + 300 && zip(row,row.dropFirst()).allSatisfy { $0 <= $1 }, "non-monotone \(kind)")
        try check(metal[(w*h)...].allSatisfy { $0 == 512 }, "colored neutral \(kind)")
        let failed = "bad-transfer-\(kind).y4m"
        try run(["studio","-i",host,"-vf","citonemap=transfer=\(other)",failed],reject:true)
        try check(!fs.fileExists(atPath:path(failed).path), "mislabelled HDR accepted")
        let matrix = "wrong-matrix-\(kind).y4m"
        var mislabelled = read(host)
        guard let field = mislabelled.range(of: Data(label.utf8)) else { throw NSError(domain:"CICP",code:1) }
        mislabelled[field.upperBound - 1] = 49
        try mislabelled.write(to: path(matrix),options:.withoutOverwriting)
        try run(["studio","-i",matrix,"-vf",display,"rejected-\(kind).y4m"],reject:true)
        let raw = try run(["studio","-i",host,"-vf",display,"sdr-\(kind).y4m"],optional:true)
        if raw.contains("Unsupported") { continue }
        try effect("mtl" + prepare + "," + display, "direct-\(kind).y4m", from:"ramp.y4m")
        try check(read("sdr-\(kind).y4m") == read("direct-\(kind).y4m"), "linked \(kind) lost P010 surface metadata")
    }
    print("PASS bounded Metal edges, 10-bit PQ/HLG expansion, color tags and direct tone mapping")
}

// Synchronize edits to output ticks through the pipe, independent of disk
// or GPU timing. The incomplete third edit must preserve the previous LUT.
func testLiveCurves() throws {
    let gray = Data(repeating: 65, count: 128 * 72) + Data(repeating: 128, count: 128 * 36)
    // A saturated BT.709 red is distinguishable from its BT.601 codes
    // even when a file happens to carry correct-looking output tags.
    try Data("LUT_1D_SIZE 2\n0 0 0\n1 0 0\n".utf8).write(to: path("red.cube"))
    let white = Data(repeating: 235, count: 128 * 72) + Data(repeating: 128, count: 128 * 36)
    try movie("white.y4m", 128, 72, "420mpeg2", [white], cicp:"1:1:1")
    try effect("cigrade=file=red.cube", "red.y4m", from:"white.y4m")
    let red = try planes("red.y4m", 128, 72, count:1)[0]
    for (offset, expected) in [(0,63), (128*72,102), (128*90,240)] {
        try check(abs(Int(red[offset]) - expected) <= 2, "grade used a different YUV matrix")
    }
    let grade = "cigrade=file=invert.cube"
    for code in ["9:1:1", "1:13:1", "1:1:6", "1:1:1", "2:1:2"] {
        let src = "tagged-\(code).y4m", dst = "result-\(code).y4m"
        try movie(src, 128, 72, "420mpeg2", [gray], cicp:code)
        if code == "1:1:1" || code == "2:1:2" {
            try effect(grade, dst, from:src)
            let line = String(decoding: read(dst).prefix(while: { $0 != 10 }), as:UTF8.self)
            try check(line.hasSuffix(" C420mpeg2 XCOLORRANGE=LIMITED XBMCICP=1:1:1"), "grade color \(line)")
        } else {
            try run(["studio","-i",src,"-vf",grade,dst],reject:true)
            try check(!fs.fileExists(atPath:path(dst).path), "grade relabeled \(code)")
        }
    }
    let task = Process()
    let input = Pipe(), output = Pipe(), logs = Pipe()
    task.executableURL = binary
    task.currentDirectoryURL = root
    task.arguments = ["studio", "-i", "-", "-vf", "cigrade=file=edit.cube:reload=true", "-"]
    task.standardInput = input
    task.standardOutput = output
    task.standardError = logs
    try task.run()
    defer { if task.isRunning { task.terminate() } }
    let normal = "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n"
    let invert = "LUT_1D_SIZE 2\n1 1 1\n0 0 0\n"
    let header = Data("YUV4MPEG2 W128 H72 F60:1 Ip A1:1 C420mpeg2\n".utf8)
    let frame = Data("FRAME\n".utf8)
    let pixels = 128 * 72
    let graded = Data("YUV4MPEG2 W128 H72 F60:1 Ip A1:1 C420mpeg2 XCOLORRANGE=LIMITED XBMCICP=1:1:1\n".utf8)
    var levels = [UInt8]()
    for (i, table) in [normal, invert, "LUT_1D_SIZE 705\n0 0 0\n", normal].enumerated() {
        try Data(table.utf8).write(to: path("edit.cube"), options: .atomic)
        if i == 0 { try input.fileHandleForWriting.write(contentsOf: header) }
        try input.fileHandleForWriting.write(contentsOf: frame + gray)
        if i == 0 {
            let echoed = try readStreaming(output, graded.count)
            try check(echoed == graded, "grade omitted its output color space")
        }
        let tick = try readStreaming(output, frame.count + gray.count)
        try check(tick.starts(with: frame), "grade lost frame marker")
        let level = tick[frame.count]
        try check(tick[frame.count..<(frame.count + pixels)].allSatisfy { $0 == level }, "torn grade")
        levels.append(level)
    }
    try input.fileHandleForWriting.close()
    let tail = output.fileHandleForReading.readDataToEndOfFile()
    let log = logs.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    try check(task.terminationStatus == 0 && tail.isEmpty, "live grade did not drain")
    try check(String(decoding: log, as: UTF8.self).contains("skipped invalid LUT"), "bad edit was not reported")
    try check(levels[0] < 80 && levels[1] > 170 && levels[1] == levels[2] && levels[3] == levels[0],
              "grade replacement, rollback or recovery failed \(levels)")
    print("PASS BT.709 grading, per-frame RGB edits, partial table rollback and recovery")
}

// Exercise the same-frame gate, partial tiles, varying chroma, cuts and
// state across an IOSurface handoff to a second Metal kernel.
func testMetalHistory() throws {
    let w = 34, h = 18, pixels = w * h
    let levels = [106, 111, 109, 194, 190, 187, 54, 56]
    var frames = [Data]()
    for (tick, level) in levels.enumerated() {
        var frame = Data(capacity: pixels * 3 / 2)
        for i in 0..<(pixels * 3 / 2) {
            let code = i < pixels ? level : (i < pixels * 5 / 4 ? 105 : 156)
            let jitter = (i * 17 + tick * 5) % 13 - 6
            frame.append(UInt8(code + jitter))
        }
        frames.append(frame)
    }
    try movie("history.y4m", w, h, "420mpeg2", frames)
    for (index, weight) in ["0", "0.65", "1"].enumerated() {
        let spec = "temporaldenoise=strength=\(weight):threshold=32"
        let ref = "history-cpu-\(index).y4m", gpu = "history-gpu-\(index).y4m"
        try run(["studio", "-i", "history.y4m", "-live", "[in]\(spec)[out]", ref])
        try effect("mtl" + spec, gpu, from:"history.y4m")
        let result = try planes(gpu, w, h, count:levels.count)
        let scalar = try planes(ref, w, h, count:levels.count)
        try check(result == scalar, "Metal Y/U/V history differs from Blood at \(weight)")
        for j in [0,3,6] {
            try check(Data(result[j]) == frames[j], "stale chroma or luma on first frame or cut")
        }
        if index == 0 {
            try check(read(gpu) == read("history.y4m"), "zero-strength history must be dry")
        } else {
            try check(Data(result[1].prefix(pixels)) != frames[1].prefix(pixels), "dry luma on noisy patch")
            try check(Data(result[1].dropFirst(pixels)) != frames[1].dropFirst(pixels), "dry chroma on noisy patch")
        }
    }
    let noise = "temporaldenoise=strength=0.75:threshold=24"
    let detail = "clarity=amount=1.125:peak=22:flip=true"
    try run(["studio", "-i", "src.y4m", "-live", "[cam]\(noise),\(detail)[out]", "filtered-ref.y4m"])
    try effect("mtl" + noise + ",mtl" + detail, "filtered.y4m")
    try check(read("filtered.y4m") == read("filtered-ref.y4m"), "denoise, detail and flip mismatch")
    print("PASS Metal YUV temporal parity with Blood, partial tiles, scene gates and detail chain")
}

func testApple() throws {
    var kernel = Array(repeating: "0", count: 135)
    kernel[15] = "512"
    kernel[67] = "4096"
    kernel[82] = "-512"
    let specs = ["clarity=amount=1.125:peak=22:flip=true", "fir15x9=taps='\(kernel.joined(separator: " "))'"]
    for (i, spec) in specs.enumerated() {
        try effect(spec, "cpu-\(i).y4m")
        try effect("mtl" + spec, "gpu-\(i).y4m")
        try check(read("cpu-\(i).y4m") == read("gpu-\(i).y4m"), "Metal parity \(spec)")
    }
    // The dimensions deliberately leave a partial final 32×32 stripe.
    for (strength, seed) in [(43,59), (255,65535)] {
        let spec = "filmgrain=strength=\(strength):seed=\(seed)"
        try effect(spec, "cpu-grain-\(seed).y4m")
        try effect("mtl" + spec, "gpu-grain-\(seed).y4m")
        let accelerated = try planes("gpu-grain-\(seed).y4m")
        let portable = try planes("cpu-grain-\(seed).y4m")
        let untreated = try planes("src.y4m")
        try check(accelerated == portable && accelerated != untreated, "AV1 grain parity \(spec)")
        for i in 0..<accelerated.count {
            try check(accelerated[i][area...] == untreated[i][area...], "synthetic luma grain changed UV")
        }
    }
    for move in ["identity", "mirror", "flip", "180", "90", "270", "transpose", "transverse"] {
        try effect("orient=\(move)", "cpu-\(move).y4m")
        try effect("vtrotate=\(move)", "vt-\(move).y4m")
        try check(read("cpu-\(move).y4m") == read("vt-\(move).y4m"), "orientation \(move)")
    }
    try effect("mtl" + specs[0] + ",vtrotate=90,cigrade=file=invert.cube",
               "chain.y4m")
    try effect("cigrade=file=invert.cube:reload=true", "split.y4m", from: "vt-90.y4m")
    try effect("vtrotate=90", "split-rot.y4m", from: "gpu-0.y4m")
    try effect("cigrade=file=invert.cube:reload=true", "split-grade.y4m", from: "split-rot.y4m")
    // The integer stages must stay bit-exact. Core Image can round a chroma
    // code differently after its render pipeline warms up on Apple silicon.
    try effect("mtl" + specs[0] + ",vtrotate=90", "direct-rot.y4m")
    try check(read("direct-rot.y4m") == read("split-rot.y4m"), "linked detail and rotation changed samples")
    let graded = try planes("chain.y4m", height, width)
    let reference = try planes("split-grade.y4m", height, width)
    for (index, pair) in zip(graded, reference).enumerated() {
        for (a, b) in zip(pair.0, pair.1) {
            try check(abs(Int(a) - Int(b)) <= 1, "grade chain frame \(index) differed by more than one code")
        }
    }
    let negative = try planes("split.y4m", height, width)
    let source = try planes("vt-90.y4m", height, width)
    try check(negative[0][0..<area] != source[0][0..<area], "LUT left luma unchanged")
    print("PASS Metal clarity, FIR, seeded AV1 grain, 8 transforms and 705-knot Core Image chain")

    let roi = "=x=3:y=7:w=73:h=51"
    for name in ["cihistogram", "colorscope", "cihistogram" + roi, "colorscope" + roi] {
        let pixels = name.contains(roi) ? 73 * 51 : area
        let text = try effect(name, name + ".y4m")
        let rows = text.split(separator:"\n").filter { $0.first == "{" }
        try check(rows.count == 6, "\(name) missing report")
        for (i, line) in rows.enumerated() {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            let bins = obj["rgb128"] as! [Int]
            try check(obj["tick"] as? Int == i && bins.count == 384, "\(name) invalid tick or shape")
            for offset in [0,128,256] {
                try check(bins[offset..<(offset+128)].reduce(0,+) == pixels, "\(name) count")
            }
        }
        let scoped = try planes(name + ".y4m")
        let clean = try planes("src.y4m")
        try check(scoped == clean, "scope modified source")
    }
    for t in ["pq", "hlg"] {
        let msg = try run(["studio", "-i", "hdr.y4m", "-vf", "citonemap=transfer=\(t):peak=1000", t + ".y4m"], optional:true)
        if msg.contains("Unsupported") { continue }
        let data = try planes(t + ".y4m", count:2)[0]
        let row = data[..<width]
        try check(row.last! > row.first! + 48 && row.min()! >= 15 && row.max()! <= 236, "\(t) SDR ramp")
    }
    print("PASS RGB scope conservation and HDR ramps on supported configurations")

    try effect("stabilize=zoom=1.25:smoothing=0:search=12", "fixed.y4m", from:"shake.y4m")
    try effect("visionstab=zoom=1.25:smoothing=0.92:search=12", "smooth.y4m", from:"shake.y4m")
    func residual(_ file: String) throws -> Int {
        let frames = try planes(file, count:offsets.count)
        var sum = 0
        for i in 1..<frames.count {
            for j in stride(from:0, to:area, by:19) {
                sum += abs(Int(frames[i][j]) - Int(frames[i-1][j]))
            }
        }
        return sum
    }
    let still = try residual("fixed.y4m")
    let smooth = try residual("smooth.y4m")
    try check(still > 0 && smooth * 2 < still, "camera motion \(still) -> \(smooth)")
    try effect("visionflow=strength=0.75:threshold=32", "flow.y4m")
    let motion = try planes("flow.y4m")
    let original = try planes("src.y4m")
    try check(motion[0] == original[0], "denoiser must prime on the original frame")
    try effect("saliency=size=90x160", "shorts.y4m")
    _ = try planes("shorts.y4m", 90, 160)
    try effect("person=mode=cutout", "person.y4m")
    _ = try planes("person.y4m", size:area * 4)
    print("PASS Vision flow, shake, 9:16 framing and person mask")

    let frame = Data(original[0])
    // A 4x4 mosaic with explicit plane order, at a supported processor size.
    var big = Data()
    for plane in [0,1,2] {
        let start = plane == 0 ? 0 : area + (plane - 1) * area / 4
        let w = plane == 0 ? width : width / 2
        let h = plane == 0 ? height : height / 2
        for y in 0..<(h * 4) {
            let base = start + (y % h) * w
            for _ in 0..<4 { big.append(frame[base..<base+w]) }
        }
    }
    try movie("hd.y4m", 1280, 720, "420mpeg2", Array(repeating:big, count:3))
    for (processor, w, h) in [("vtdenoise=strength=70",1280,720), ("vtupscale=percent=150",1920,1080)] {
        let dest = String(processor.prefix(6)) + ".y4m"
        let msg = try run(["studio","-i","hd.y4m","-vf",processor,dest], optional:true)
        if msg.contains("Unsupported") { continue }
        print("  processed \(processor) at \(w)x\(h)")
        let frames = try planes(dest, w, h, count:3)
        try check(frames[0].prefix(w * h).contains(where: { $0 > 90 }), "empty hardware output")
    }
    print("PASS available VideoToolbox processors")
}

// Deterministic luma noise, then two abrupt steps. A processor that
// silently passes frames through or holds the old scene fails this test.
func testTemporalQuality() throws {
    let w = 1280, h = 720, pixels = w * h
    let levels = Array(repeating:128,count:16) + Array(repeating:184,count:8) + Array(repeating:54,count:8)
    var state: UInt64 = 159
    func next() -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 59)
    }
    var noisy = [Data]()
    for code in levels {
        var frame = Data(repeating:128,count:pixels * 3 / 2)
        for i in 0..<pixels {
            frame[i] = UInt8(code + next() + next() - 31)
        }
        noisy.append(frame)
    }
    try movie("noise.y4m", w, h, "420mpeg2", noisy)
    func metrics<S: Collection>(_ frame:S, _ level:Int) -> (mean:Double, psnr:Double) where S.Element == UInt8 {
        var sum:Int64 = 0, squared:Int64 = 0
        for v in frame.prefix(pixels) {
            let e = Int64(v) - Int64(level)
            sum += e
            squared += e * e
        }
        let mse = Double(squared) / Double(pixels)
        return (Double(sum)/Double(pixels), 10.0 * log10(255.0 * 255.0 / max(mse, 1e-9)))
    }
    let baseline = zip(noisy,levels).map { metrics($0, $1) }
    let presets = [(0, "mtltemporaldenoise=strength=0:threshold=48"),
                   (70, "mtltemporaldenoise=strength=0.7:threshold=48"),
                   (100, "mtltemporaldenoise=strength=1:threshold=48"),
                   (0, "vtdenoise=strength=0"), (70, "vtdenoise=strength=70"), (100, "vtdenoise=strength=100")]
    for (strength, spec) in presets {
        let dest = "quiet-\(spec.prefix(3))-\(strength).y4m"
        let message = try run(["studio","-i","noise.y4m","-vf",spec,dest],optional:spec.hasPrefix("vt"))
        if message.contains("Unsupported") { continue }
        let processed = try planes(dest,w,h,count:levels.count)
        let stats = zip(processed,levels).map { metrics($0, $1) }
        var gain = 0.0
        for j in 4..<16 { gain += (stats[j].psnr - baseline[j].psnr) / 12.0 }
        for j in [16,24] {
            try check(abs(stats[j].mean) < 2.0, "temporal history bled across a luma step")
        }
        if strength == 0 {
            try check(processed.indices.allSatisfy { Data(processed[$0]) == noisy[$0] },
                      "strength zero must be dry")
        } else {
            try check(gain > 0.0, "temporal processor did not reduce stationary noise")
        }
        let value = String(format:"%+.3f", gain)
        print("  \(spec) mean Y-PSNR change \(value) dB on static synthetic frames 4–15")
    }
    print("PASS causal denoise on 720p synthetic luma and both hard cuts")
}

func testSnapshots() throws {
    let w = 3840, h = 2160
    func picture(_ code: UInt8) -> Data {
        Data(repeating:code, count:w*h) + Data(repeating:128, count:w*h/2)
    }
    try movie("ultra.y4m", w, h, "420mpeg2", [40,84,128,172,216].map(picture))
    let args = ["studio", "-i", "ultra.y4m", "-vf", "null", "-snapshots", "1", "still"]
    let log = try run(args, optional:true)
    if log.contains("Unsupported") { return }
    var last = -40
    for i in 0..<5 {
        let src = CGImageSourceCreateWithURL(path("still-\(i).jpg") as CFURL, nil)!
        let frame = CGImageSourceCreateImageAtIndex(src,0,nil)!
        try check(frame.width == w && frame.height == h, "wrong JPEG dimensions")
        let ctx = CGContext(data:nil, width:1, height:1, bitsPerComponent:8, bytesPerRow:4,
                            space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(frame,in:CGRect(x:0,y:0,width:1,height:1))
        let current = Int(ctx.data!.assumingMemoryBound(to:UInt8.self)[0])
        try check(current > last + 20, "snapshot reordering or stale session data")
        last = current
    }
    let first = read("still-0.jpg")
    try run(args,reject:true)
    try check(read("still-0.jpg") == first, "existing snapshot changed")
    print("PASS five ordered 4K JPEGs and exclusive create")
}

func testVoice() throws {
    // A partial render hop at EOF and different levels in the two channels.
    let n = 48_067
    var pcm = Data()
    func word(_ x: Int) -> Data {
        Data([UInt8(x & 255), UInt8((x >> 8) & 255)])
    }
    func dword(_ x: Int) -> Data { word(x) + word(x >> 16) }
    for i in 0..<n {
        let a = i % 160
        let envelope = min(12, min(i / 300, (n-i) / 300))
        let dry = (abs(a - 80) - 40) * 16 * envelope
        pcm.append(word(dry + ((i * 1567 % 317) - 158)))
        pcm.append(word(dry / 3 - ((i * 947 % 157) - 78)))
    }
    var file = Data("RIFF".utf8) + dword(36 + pcm.count) + Data("WAVEfmt ".utf8)
    file.append(dword(16))
    file.append(word(1) + word(2) + dword(48_000) + dword(192_000) + word(4) + word(16))
    file.append(Data("data".utf8) + dword(pcm.count) + pcm)
    try file.write(to:path("voice.wav"))
    func audio(_ path: String) throws -> Data {
        let data = read(path)
        let marker = data.range(of:Data("data".utf8))!
        let begin = marker.upperBound + 4
        try check(data.count - begin == pcm.count, "\(path) dropped or padded PCM samples")
        return data[begin...]
    }
    let shape = "broadcast=presence=3:deess=6"
    try run(["convert","-i","voice.wav","-af",shape,"-c:a","pcm_s16le","scalar.wav"])
    try run(["studio","-i","voice.wav","-af",shape,"accelerate.wav"])
    let host = try audio("accelerate.wav")
    let scalar = try audio("scalar.wav")
    try check(host == scalar && host != pcm, "spectral processor bypassed or disagreed with Blood")
    let dry = try run(["studio","-i","voice.wav","-af","voiceisolation=mix=0","dry.wav"], optional:true)
    if dry.contains("Unsupported") { return }
    let bypass = try audio("dry.wav")
    try check(bypass == pcm, "dry pass changed the samples or moved the clock")
    let wet = try run(["studio","-i","voice.wav","-af","voiceisolation=mix=100:hq=true," + shape,"wet.wav"], optional:true)
    if wet.contains("Unsupported") { return }
    let wetPCM = try audio("wet.wav")
    try check(wetPCM != host && wetPCM.contains(where: { $0 != 0 }), "voice processor did not produce wet audio")
    print("PASS 48,067 stereo frames, dry alignment, wet isolation and broadcast parity")
}


func suite() throws {
    try fs.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fs.removeItem(at: root) }
    try fixtures()
    try testProgram()
    try testPipes()
    try testMatte()
    if let pos = CommandLine.arguments.firstIndex(of: "--depth-model") {
        try check(pos + 1 < CommandLine.arguments.count, "supply the local model path")
        try testRelativeDepth(CommandLine.arguments[pos+1])
    }
    if hardware {
        try testDefocus()
        try testScaleAndHdr()
        try testLiveCurves()
        try testMetalHistory()
        try testApple()
        try testTemporalQuality()
        try testVoice()
        try testSnapshots()
    }
}

do {
    try suite()
} catch {
    FileHandle.standardError.write(Data("FAIL \(error) \((error as NSError).localizedDescription)\n".utf8))
    exit(1)
}
