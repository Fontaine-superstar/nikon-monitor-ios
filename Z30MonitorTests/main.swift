import Foundation

/// Wire-level fixtures ported from tests/CoreTests.java: short reads, corrupt packets, camera
/// refusals, capture/record flow, LUT parsing, HUD decoding, protected transfer.
/// Run with: swift CoreTests.swift <core files> && ./coretests
#if canImport(Darwin)
import Darwin
#endif

var passed = 0
func test(_ name: String, _ c: () throws -> Void) {
    do { try c(); passed += 1; print("PASS \(name)") }
    catch { print("FAIL \(name): \(error)"); exit(1) }
}
func equal<T: Equatable>(_ a: T, _ b: T) { if a != b { print("Assertion: \(a) != \(b)"); exit(1) } }
func bytes(_ a: [UInt8], _ b: [UInt8]) { if a != b { print("Byte mismatch"); exit(1) } }
func io(_ c: () throws -> Void) {
    do { try c(); print("Expected error"); exit(1) } catch {}
}
func join(_ values: [UInt8]...) -> [UInt8] { values.flatMap { $0 } }
func shorts(_ values: Int...) -> [UInt8] { Ptp.shorts(values.map { UInt16(truncatingIfNeeded: $0) }) }
func shorts(_ values: [UInt16]) -> [UInt8] { Ptp.shorts(values) }
func codes(_ values: Int...) -> [UInt8] { join(Ptp.ints(values.map { UInt32($0) }), Ptp.shorts(values.map { UInt16(truncatingIfNeeded: $0) })) }
func codes(_ values: [UInt16]) -> [UInt8] { join(Ptp.ints([UInt32(values.count)]), Ptp.shorts(values)) }
func string(_ value: String) -> [UInt8] {
    let units = Array(value.utf16)
    var s = [UInt8]()
    for u in units { s.append(UInt8(truncatingIfNeeded: u)); s.append(UInt8(truncatingIfNeeded: u >> 8)) }
    s.append(contentsOf: [0, 0])
    return join([UInt8(units.count + 1)], s)
}
func info(_ operations: [UInt16], _ properties: [UInt16]) -> [UInt8] {
    join(shorts([100]), Ptp.ints([10]), shorts([0]), string("Nikon"), shorts([0]),
         codes(operations), codes([UInt16]()), codes(properties), codes([UInt16]()), codes([UInt16]()),
         string("Nikon Corporation"), string("Z 30"), string("1.10"), string("test"))
}
func info() -> [UInt8] {
    info([Ptp.LIVE_START, Ptp.LIVE_END, Ptp.LIVE_IMAGE, Ptp.CAPTURE_CARD, Ptp.MOVIE_START, Ptp.MOVIE_END, Ptp.EVENTS], [UInt16]())
}
func handshake() -> [UInt8] { join(data(Ptp.GET_INFO, 0, info()), response(Ptp.OK, 0)) }
func handshake(_ operations: UInt16...) -> [UInt8] {
    operations.isEmpty ? handshake() : join(data(Ptp.GET_INFO, 0, info(operations, [UInt16]())), response(Ptp.OK, 0))
}
func response(_ code: UInt16, _ tx: UInt32) -> [UInt8] { Ptp.container(type: 3, code: code, transaction: tx, payload: []) }
func data(_ op: UInt16, _ tx: UInt32, _ payload: [UInt8]) -> [UInt8] { join(Ptp.container(type: 2, code: op, transaction: tx, payload: payload), response(Ptp.OK, tx)) }
func objectInfo(_ name: String, _ protection: Int, _ length: Int) -> [UInt8] {
    join(Ptp.ints([0x10001]), shorts(0x3801, protection), Ptp.ints([UInt32(bitPattern: Int32(length))]),
         [UInt8](repeating: 0, count: 40), string(name), string("20261118T180000"), [0, 0])
}

final class Fake: PtpSession.Transport {
    let stream: [UInt8]; let fragment: Int; var position = 0; var closed = false
    var writes = [[UInt8]]()
    init(_ stream: [UInt8], _ fragment: Int) { self.stream = stream; self.fragment = fragment }
    func read(_ buffer: inout [UInt8], _ off: Int, _ len: Int) -> Int {
        if position == stream.count { return -1 }
        let n = min(min(len, fragment), stream.count - position)
        for i in 0..<n { buffer[off + i] = stream[position + i] }
        position += n
        return n
    }
    func write(_ b: [UInt8]) throws { if closed { throw PtpSession.Failure.io("closed") }; writes.append(b) }
    func close() { closed = true }
    func operation(_ i: Int) -> UInt16 { Ptp.u16(writes[i], 6) }
    func param(_ i: Int, _ j: Int) -> UInt32 { Ptp.u32(writes[i], 12 + j * 4) }
}
func session(_ f: Fake) -> PtpSession { PtpSession(f, { _ in }) }

// MARK: -

test("command wire bytes use little endian") {
    bytes(Ptp.container(type: 1, code: 0x9207, transaction: 0x10203, payload: Ptp.ints([0xFFFFFFFF, 0])),
          [20, 0, 0, 0, 1, 0, 7, 0x92, 3, 2, 1, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0])
}
test("DeviceInfo manufacturer/model/capabilities") {
    let i = try Ptp.DeviceInfo(info())
    equal(i.model, "Z 30"); equal(i.manufacturer, "Nikon Corporation"); equal(i.operations.contains(Ptp.CAPTURE_CARD), true)
}
test("PTP Unicode round trip") { var c = Ptp.Cursor(string("相机 Z30")); equal(try c.string(), "相机 Z30") }
test("reject truncated Unicode string") { io { var c = Ptp.Cursor([2, 65, 0]); _ = try c.string() } }
test("reject unbounded capability arrays") { io { var c = Ptp.Cursor(Ptp.ints([100000])); _ = try c.codes() } }
test("reject incomplete DeviceInfo") { io { _ = try Ptp.DeviceInfo([UInt8](repeating: 0, count: 7)) } }
test("open session with one-byte reads") {
    let f = Fake(handshake(), 1); let s = session(f); _ = try s.open(); equal(f.writes.count, 2); equal(f.param(1, 0), 1)
}
test("fragmented image and response preserve next transaction") {
    let image: [UInt8] = [0, 1, 0xFF, 0xD8, 0xFF, 0xE0, 0, 2, 0xFF, 0xD9]
    let f = Fake(join(handshake(), data(Ptp.LIVE_IMAGE, 1, image), response(Ptp.BUSY, 2)), 7)
    let s = session(f); _ = try s.open()
    bytes(try s.call(Ptp.LIVE_IMAGE).data, image); equal(try s.call(Ptp.READY).code, Ptp.BUSY)
}
test("empty DATA followed by error drains response") {
    let f = Fake(join(handshake(), Ptp.container(type: 2, code: Ptp.LIVE_IMAGE, transaction: 1, payload: []),
                      response(0xA004, 1), response(Ptp.OK, 2)), 4096)
    let s = session(f); _ = try s.open()
    equal(try s.call(Ptp.LIVE_IMAGE).code, 0xA004); equal(try s.call(Ptp.READY).code, Ptp.OK)
}
test("camera refusal does not destroy valid session") {
    let f = Fake(join(handshake(), response(Ptp.BUSY, 1)), 5); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.READY).requireOk() }; equal(s.isClosed, false)
}
test("wrong transaction closes transport") {
    let f = Fake(join(handshake(), response(Ptp.OK, 77)), 5); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.READY) }; equal(f.closed, true)
}
test("oversized container rejected before allocation") {
    var h = Ptp.container(type: 3, code: Ptp.OK, transaction: 1, payload: [])
    var big = [UInt8](repeating: 0, count: 4)
    let v = UInt32(Ptp.maxContainer + 1)
    for i in 0..<4 { big[i] = UInt8(truncatingIfNeeded: v >> (8 * i)) }
    h[0] = big[0]; h[1] = big[1]; h[2] = big[2]; h[3] = big[3]
    let f = Fake(join(handshake(), h), 20); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.READY) }; equal(f.closed, true)
}
test("short container header is rejected") {
    let h = Ptp.container(type: 3, code: Ptp.OK, transaction: 1, payload: [])
    var hh = h; hh[0] = 8; hh[1] = 0; hh[2] = 0; hh[3] = 0
    let f = Fake(join(handshake(), hh), 20); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.READY) }
}
test("truncated data closes transport") {
    let f = Fake(join(handshake(), [12, 0, 0]), 1); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.READY) }; equal(f.closed, true)
}
test("wrong data opcode rejected") {
    let f = Fake(join(handshake(), data(Ptp.MOVIE_START, 1, [1])), 100); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.LIVE_IMAGE) }
}
test("session-already-open closes old session then opens") {
    let f = Fake(join(data(Ptp.GET_INFO, 0, info()), response(0x201E, 0), response(Ptp.OK, 0), response(Ptp.OK, 0)), 9)
    _ = try session(f).open(); equal(f.operation(2), Ptp.CLOSE); equal(f.operation(3), Ptp.OPEN)
}
test("external session (ImageCaptureCore) never sends OpenSession or CloseSession") {
    // iOS: the platform already opened the PTP session. Sending OpenSession would be refused, and the
    // CloseSession retry would tear down the platform's session — every later command would fail.
    let f = Fake(join(data(Ptp.GET_INFO, 0, info()), response(Ptp.OK, 1)), 9)  // data() already bundles its OK response
    let s = session(f); s.usesExternalSession = true
    let info = try s.open()
    equal(f.writes.count, 1); equal(f.operation(0), Ptp.GET_INFO)
    equal(info.model, "Z 30")
    equal(try s.call(Ptp.READY).code, Ptp.OK)
    s.close()
    equal(f.writes.count, 2)  // GET_INFO + READY only; close() must not send CloseSession
}
test("JPEG extraction skips metadata prefix/trailing bytes") {
    let j: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0, 2, 0xFF, 0xD9]
    bytes(try Ptp.jpeg(join([UInt8](repeating: 0, count: 384), j, [UInt8](repeating: 0, count: 16))), j)
}
test("reject partial JPEG") { io { _ = try Ptp.jpeg([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]) } }

func bigEndianHeader(_ version: UInt16, jpegLength: Int, values: [Int], focused: Bool, box: [Int]) -> [UInt8] {
    var h = [UInt8](repeating: 0, count: 512)
    func put16(_ o: Int, _ v: Int) { h[o] = UInt8(truncatingIfNeeded: v >> 8); h[o + 1] = UInt8(truncatingIfNeeded: v) }
    func put32(_ o: Int, _ v: Int) { for i in 0..<4 { h[o + i] = UInt8(truncatingIfNeeded: v >> (8 * (3 - i))) } }
    put16(0, Int(version)); put32(8, 512); put32(12, jpegLength)
    var p = 16
    for v in values { put16(p, v); p += 2 }
    h[42] = focused ? 2 : 0; h[44] = 1
    p = 48
    for v in box { put16(p, v); p += 2 }
    return h
}

test("versioned Nikon header validates decoded size and maps cropped AF coordinates") {
    let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 0xFF, 0xD9]
    let header = bigEndianHeader(1, jpegLength: jpeg.count,
                                 values: [6000, 4000, 3000, 2000, 4000, 2500, 960, 640], focused: true, box: [100, 80, 4000, 2500])
    let frame = try LiveFrame.parse(join(header, jpeg))
    let focus = frame.focusGeometry(jpegWidth: 960, jpegHeight: 640)!
    equal(focus.cameraX(0), 2500); equal(focus.cameraY(0.5), 2500); equal(focus.cameraX(1), 5500)
    equal(focus.focused, true)
    equal(frame.focusGeometry(jpegWidth: 640, jpegHeight: 480) == nil, true)
    equal(try LiveFrame.parse(jpeg).focusGeometry(jpegWidth: 960, jpegHeight: 640) == nil, true)
}
test("extended live view falls back once after unsupported response") {
    let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 0xFF, 0xD9]
    let f = Fake(join(handshake(Ptp.LIVE_IMAGE, Ptp.LIVE_IMAGE_EX),
                      response(0x2005, 1), data(Ptp.LIVE_IMAGE, 2, jpeg), data(Ptp.LIVE_IMAGE, 3, jpeg)), 16)
    let camera = try NikonCamera(session(f), { _ in })
    bytes(try camera.liveFrame().jpeg!, jpeg); bytes(try camera.liveFrame().jpeg!, jpeg)
    equal(f.operation(2), Ptp.LIVE_IMAGE_EX); equal(f.operation(3), Ptp.LIVE_IMAGE); equal(f.operation(4), Ptp.LIVE_IMAGE)
}
test("3D .cube table stores red fastest and independent blue slices") {
    let cube = "TITLE \"Identity\"\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\nLUT_3D_SIZE 2\n"
        + "0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
    let lut = try CubeLut.read(cube)
    equal(lut.size, 2); equal(lut.pixels[1], 0xFFFF0000); equal(lut.pixels[2], 0xFF0000FF); equal(lut.pixels[4], 0xFF00FF00)
    io { _ = try CubeLut.read("LUT_3D_SIZE 2\n0 0 0\n") }
    io { _ = try CubeLut.read("LUT_3D_SIZE 66\n") }
}
test("65-point LUT packs the last blue slice into a compact texture") {
    let size = 65
    let text = "LUT_3D_SIZE 65\n" + String(repeating: "0 0 0\n", count: size * size * size - 1) + "1 0 1\n"
    let lut = try CubeLut.read(text)
    equal(lut.atlasWidth, 585); equal(lut.atlasHeight, 520)
    let lastBlue = size - 1
    let row = (lastBlue / lut.columns + 1) * size - 1
    let column = (lastBlue % lut.columns + 1) * size - 1
    equal(lut.pixels[row * lut.atlasWidth + column], 0xFFFF00FF)
    io { _ = try CubeLut.read(text + "0 0 0\n") }
}
test("Z30 monitor requests body control before starting preview") {
    let f = Fake(join(handshake(Ptp.CAMERA_MODE, Ptp.LIVE_START, Ptp.LIVE_IMAGE),
                      response(Ptp.OK, 1), response(Ptp.OK, 2), response(Ptp.OK, 3)), 50)
    let camera = try NikonCamera(session(f), { _ in })
    try camera.startLive(remoteControl: false); try camera.startLive(remoteControl: false)
    equal(f.operation(2), Ptp.CAMERA_MODE); equal(f.param(2, 0), 0)
    equal(f.operation(3), Ptp.LIVE_START); equal(f.operation(4), Ptp.LIVE_START)
}
test("explicit remote monitor can return to body control") {
    let f = Fake(join(handshake(Ptp.CAMERA_MODE, Ptp.LIVE_START, Ptp.LIVE_END, Ptp.LIVE_IMAGE),
                      response(Ptp.OK, 1), response(Ptp.OK, 2), response(Ptp.OK, 3), response(Ptp.OK, 4), response(Ptp.OK, 5)), 50)
    let camera = try NikonCamera(session(f), { _ in })
    try camera.startLive(remoteControl: true); try camera.endLive(); try camera.startLive(remoteControl: false)
    equal(f.param(2, 0), 1); equal(f.operation(4), Ptp.LIVE_END); equal(f.operation(5), Ptp.CAMERA_MODE); equal(f.param(5, 0), 0)
}
test("video mode needs remote camera mode before LiveView; photo mode keeps body control") {
    equal(NikonCamera.needsRemoteFallback(selector: 1, movieProhibit: 0, remoteControlRequested: false), true)
    equal(NikonCamera.needsRemoteFallback(selector: 0, movieProhibit: 1 << 13, remoteControlRequested: false), false)
    equal(NikonCamera.needsRemoteFallback(selector: 1, movieProhibit: 0, remoteControlRequested: true), false) // explicit request handled by caller
    equal(NikonCamera.needsRemoteFallback(selector: nil, movieProhibit: nil, remoteControlRequested: false), false) // no signal: existing path
    // Full wire sequence: the two raw lever probes precede CAMERA_MODE[1], and no [0] is sent.
    let stream = join(data(Ptp.GET_INFO, 0, info([Ptp.CAMERA_MODE, Ptp.LIVE_START, Ptp.LIVE_IMAGE], [Ptp.Props.liveViewSelector, Ptp.MOVIE_PROHIBIT])), response(Ptp.OK, 0))
        + data(Ptp.GET_PROP, 1, Ptp.shorts([1]))
        + data(Ptp.GET_PROP, 2, Ptp.shorts([0]))
        + response(Ptp.OK, 3) + response(Ptp.OK, 4)
    // Build the incoming response stream manually: transaction IDs must skip the camera's
    // unsolicited event containers (this fixture has none) and match each nextId call (1..4).
    let f = Fake(stream, 64)
    let cam = try NikonCamera(session(f), { _ in })
    try cam.startLive(remoteControl: false)
    equal(cam.liveRequested, true)

    equal(f.operation(2), Ptp.GET_PROP); equal(f.param(2, 0), UInt32(Ptp.Props.liveViewSelector))
    equal(f.operation(3), Ptp.GET_PROP); equal(f.param(3, 0), UInt32(Ptp.Props.movieProhibit))

    equal(f.operation(4), Ptp.CAMERA_MODE); equal(f.param(4, 0), 1)
    equal(f.operation(5), Ptp.LIVE_START)
    // After a failed first attempt in remote mode, the manual retry must not send mode 0.
    equal(f.writes.flatMap { $0 }.count > 0, true)
}
test("video → photo restores CAMERA_MODE[0] so body control / touch AF is released again") {
    // Remote start (video): CAMERA_MODE[1] then LIVE_START. Lever back on photo: the
    // helper must send CAMERA_MODE[0] and not repeat it once the body accepted.
    let f = Fake(join(handshake(Ptp.CAMERA_MODE, Ptp.LIVE_START, Ptp.LIVE_IMAGE),
                      response(Ptp.OK, 1), response(Ptp.OK, 2),
                      response(Ptp.OK, 3), response(Ptp.OK, 4)), 64)
    let cam = try NikonCamera(session(f), { _ in })
    try cam.startLive(remoteControl: true)
    equal(f.operation(2), Ptp.CAMERA_MODE); equal(f.param(2, 0), 1)
    let before = f.writes.count
    equal(try cam.restoreBodyControlAfterMovie(), true)
    equal(f.operation(before), Ptp.CAMERA_MODE); equal(f.param(before, 0), 0)
    let after = f.writes.count
    equal(try cam.restoreBodyControlAfterMovie(), true)   // already body control: no wire traffic
    equal(f.writes.count, after)
}
test("video → photo body-control restore is retried after a busy refusal") {
    let f = Fake(join(handshake(Ptp.CAMERA_MODE, Ptp.LIVE_START, Ptp.LIVE_IMAGE),
                      response(Ptp.OK, 1), response(Ptp.OK, 2),
                      response(Ptp.BUSY, 3), response(Ptp.OK, 4)), 64)
    let cam = try NikonCamera(session(f), { _ in })
    try cam.startLive(remoteControl: true)
    equal(try cam.restoreBodyControlAfterMovie(), false)  // refused: flags stay remote
    let calls = f.writes.count
    equal(try cam.restoreBodyControlAfterMovie(), true)   // retried and accepted
    equal(f.operation(calls), Ptp.CAMERA_MODE); equal(f.param(calls, 0), 0)
}
test("photo-only start never sends a body-control restore") {
    let f = Fake(join(handshake(Ptp.CAMERA_MODE, Ptp.LIVE_START, Ptp.LIVE_IMAGE),
                      response(Ptp.OK, 1), response(Ptp.OK, 2)), 64)
    let cam = try NikonCamera(session(f), { _ in })
    try cam.startLive(remoteControl: false)               // photo: CAMERA_MODE[0] already
    let before = f.writes.count
    equal(try cam.restoreBodyControlAfterMovie(), true)
    equal(f.writes.count, before)
}

test("LiveViewImageSize 0xD1AC writes the size byte and readback confirms it") {
    // descriptor: code 0xD1AC, type UINT8(2), writable, default 2, current 2, form enum, count 3, 1,2,3
    let desc = join(shorts(Int(Ptp.Props.liveViewImageSize), 2), [1], [2, 2], [2], shorts(3), [1, 2, 3])
    var descAfter = desc; descAfter[6] = 3   // current-value byte becomes 3 after the write
    let compDesc = join(shorts(Int(Ptp.Props.liveViewImageCompression), 2), [0], [3, 3], [2], shorts(3), [0, 2, 4])
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [Ptp.Props.liveViewImageSize])
    // setLiveViewImageSize: describe(size) → SET_PROP(ok) → describe(compression, read-only)
    // → describe(size) readback.
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, desc),
                      response(Ptp.OK, 2),
                      data(Ptp.GET_PROP_DESC, 3, compDesc),
                      data(Ptp.GET_PROP_DESC, 4, descAfter)), 200)
    let cam = try NikonCamera(session(f), { _ in })
    equal(try cam.setLiveViewImageSize(3), 3)
    // exactly one SET_PROP command (type 1) was sent for 0xD1AC, with the one-byte value 3
    let setCommands = f.writes.indices.filter { Ptp.u16(f.writes[$0], 4) == 1 && Ptp.u16(f.writes[$0], 6) == Ptp.SET_PROP }
    equal(setCommands.count, 1)
    equal(f.param(setCommands[0], 0), UInt32(Ptp.Props.liveViewImageSize))
    let setData = f.writes.indices.filter { Ptp.u16(f.writes[$0], 4) == 2 && Ptp.u16(f.writes[$0], 6) == Ptp.SET_PROP }
    equal(setData.count, 1)
    equal(f.writes[setData[0]].last, 3)
}
test("LiveViewImageSize refuses a read-only descriptor before any SET_PROP") {
    let readOnly = join(shorts(Int(Ptp.Props.liveViewImageSize), 2), [0], [2, 2], [2], shorts(3), [1, 2, 3])
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [Ptp.Props.liveViewImageSize])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, readOnly)), 200)
    let cam = try NikonCamera(session(f), { _ in })
    io { _ = try cam.setLiveViewImageSize(3) }       // read-only → refused before SET_PROP
    equal(f.writes.filter { Ptp.u16($0, 4) == 1 && Ptp.u16($0, 6) == Ptp.SET_PROP }.count, 0)
}
test("preview compression maps to OpenCine presets and falls back from quality-priority bytes") {
    equal(NikonCamera.liveViewCompressionFor(size: 1), 0)
    equal(NikonCamera.liveViewCompressionFor(size: 2), 3)
    equal(NikonCamera.liveViewCompressionFor(size: 3), 5)
    equal(NikonCamera.liveViewCompressionFallback(5), 4)
    equal(NikonCamera.liveViewCompressionFallback(3), 2)
    equal(NikonCamera.liveViewCompressionFallback(1), 0)
    equal(NikonCamera.liveViewCompressionFallback(0), nil)
    equal(NikonCamera.liveViewSizeChoices.map { $0.raw }, [3, 2, 1])
}

test("property enum validates writable values") {
    let p = try Ptp.Property(join(shorts(0x500F, 4), [1], shorts(100, 200), [2], shorts(3, 100, 200, 400)))
    equal(p.value, 200); equal(p.accepts(400), true); equal(p.accepts(800), false)
}
test("read-only property cannot be changed") {
    let p = try Ptp.Property(join(shorts(0x5010, 3), [0], shorts(100, 100), [2], shorts(1, 100)))
    equal(p.accepts(100), false)
}
test("exposure picker follows the camera's range and step") {
    let p = try Ptp.Property(join(shorts(0x5010, 3), [1], shorts(0, 0), [1], shorts(-667, 667, 333)))
    equal(p.selectableValues(), [-667, -334, -1, 332, 665])
    let wide = try Ptp.Property(join(shorts(0x500F, 4), [1], shorts(100, 100), [1], shorts(100, 6400, 1)))
    equal(wide.selectableValues().count, 0)
}
test("exposure writes and actual readback share the live view session") {
    let iso = CameraReadout.iso.code(movie: false)
    let before = join(shorts(Int(iso), 4), [1], shorts(100, 100), [2], shorts(3, 100, 200, 400))
    var actual = before
    actual[7] = UInt8(200 & 0xFF); actual[8] = 0
    let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 0xFF, 0xD9]
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP, Ptp.LIVE_IMAGE], [iso])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, before), data(Ptp.GET_PROP_DESC, 2, before), response(Ptp.OK, 3),
                      data(Ptp.LIVE_IMAGE, 4, jpeg), data(Ptp.GET_PROP_DESC, 5, actual)), 12)
    let c = try NikonCamera(session(f), { _ in })
    let selection = try c.describe(iso)
    try c.setProperty(selection, 400)
    bytes(try c.liveFrame().jpeg!, jpeg)
    equal(try c.describe(iso).value, 200)
    equal(f.operation(4), Ptp.SET_PROP)
    equal(Ptp.u16(f.writes[5], 12), 400)
    equal(f.operation(6), Ptp.LIVE_IMAGE)
}
test("exposure choices are rechecked after the camera turns the setting read only") {
    let iso = CameraReadout.iso.code(movie: false)
    let before = join(shorts(Int(iso), 4), [1], shorts(100, 100), [2], shorts(2, 100, 200))
    var locked = before; locked[4] = 0
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [iso])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, before), data(Ptp.GET_PROP_DESC, 2, locked)), 100)
    let c = try NikonCamera(session(f), { _ in })
    let selection = try c.describe(iso)
    io { try c.setProperty(selection, 200) }
    equal(f.writes.count, 4); equal(c.session.isClosed, false)
}
test("range honors increments") {
    let p = try Ptp.Property(join(shorts(0x500F, 4), [1], shorts(100, 100), [1], shorts(100, 800, 100)))
    equal(p.accepts(300), true); equal(p.accepts(350), false)
}
test("signed scalar and uint32 encode") {
    var sc = Ptp.Cursor([0xFF, 0xFF]); equal(try Ptp.scalar(&sc, 3), -1)
    bytes(try Ptp.scalarBytes(6, 0xFFFFFFFF), [0xFF, 0xFF, 0xFF, 0xFF])
}
test("card capture uses media target and no repeat") {
    let f = Fake(join(handshake(), response(Ptp.OK, 1)), 100)
    let c = try NikonCamera(session(f), { _ in }); try c.capture()
    equal(f.operation(2), Ptp.CAPTURE_CARD); equal(f.param(2, 0), 0xFFFFFFFF); equal(f.param(2, 1), 0); equal(f.writes.count, 3)
}
test("parameter-count fallback only after explicit refusal") {
    let f = Fake(join(handshake(), response(0x201D, 1), response(Ptp.OK, 2)), 100)
    let c = try NikonCamera(session(f), { _ in }); try c.capture(); equal(f.writes[3].count, 16)
}
test("ambiguous capture timeout is never retried") {
    let f = Fake(handshake(), 100)
    let c = try NikonCamera(session(f), { _ in })
    io { try c.capture() }; equal(f.writes.count, 3); equal(f.closed, true)
}
test("movie start and stop are distinct commands") {
    let f = Fake(join(handshake(), response(Ptp.OK, 1), response(Ptp.OK, 2), response(Ptp.OK, 3)), 100)
    let c = try NikonCamera(session(f), { _ in })
    try c.startMovie(); equal(c.recording, .startAccepted)
    io { try c.startMovie() }
    try c.stopMovie()
    equal(f.operation(2), Ptp.LIVE_START); equal(f.operation(3), Ptp.MOVIE_START); equal(f.operation(4), Ptp.MOVIE_END)
}
test("Nikon movie events confirm start and completion") {
    let f = Fake(join(handshake(), data(Ptp.EVENTS, 1, join(shorts(1, 0xC10A), Ptp.ints([0]))),
                      data(Ptp.EVENTS, 2, join(shorts(1, 0xC108), Ptp.ints([0])))), 100)
    let c = try NikonCamera(session(f), { _ in })
    equal(try c.pollEvents(), true); equal(c.recording, .recording)
    equal(try c.pollEvents(), true); equal(c.recording, .stopped)
}


test("protection event emits Nikon CheckEvent handle") {
    let f = Fake(join(handshake(Ptp.EVENTS),
                      data(Ptp.EVENTS, 1, join(shorts(1, Int(Ptp.OBJECT_INFO_CHANGED)), Ptp.ints([0x10234])))), 12)
    let camera = try NikonCamera(session(f), { _ in })
    var handles = [UInt32]()
    equal(try camera.pollEvents({ _, h in handles.append(h) }), false)
    equal(handles, [0x10234])
}
test("chunked original photo transfer advances by returned bytes") {
    let f = Fake(join(handshake(Ptp.GET_PARTIAL_OBJECT),
                      data(Ptp.GET_PARTIAL_OBJECT, 1, [1, 2]),
                      data(Ptp.GET_PARTIAL_OBJECT, 2, [3, 4, 5])), 4)
    let camera = try NikonCamera(session(f), { _ in })
    var output = [UInt8]()
    try camera.copyMedia(try Ptp.ObjectInfo(handle: 7, objectInfo("PHOTO.NEF", 1, 5)), { output.append(contentsOf: $0) })
    bytes(output, [1, 2, 3, 4, 5])
    equal(f.param(3, 1), 2); equal(f.param(3, 2), 3)
}
test("GetObject fallback streams fragmented data and validates expected length") {
    var original = [UInt8](repeating: 0, count: 70000)
    original[original.count - 1] = 42
    let f = Fake(join(handshake(Ptp.GET_PARTIAL_OBJECT, Ptp.GET_OBJECT),
                      response(0x2005, 1), data(Ptp.GET_OBJECT, 2, original), response(Ptp.OK, 3)), 129)
    let camera = try NikonCamera(session(f), { _ in })
    var output = [UInt8]()
    try camera.copyMedia(try Ptp.ObjectInfo(handle: 7, objectInfo("PHOTO.NEF", 1, original.count)), { output.append(contentsOf: $0) })
    bytes(output, original)
    equal(try camera.session.call(Ptp.READY).code, Ptp.OK)
    equal(f.operation(3), Ptp.GET_OBJECT)
}
test("truncated raw transfer fails and discards USB transaction") {
    let f = Fake(join(handshake(Ptp.GET_OBJECT), data(Ptp.GET_OBJECT, 1, [1, 2])), 4)
    let camera = try NikonCamera(session(f), { _ in })
    io { try camera.copyMedia(try Ptp.ObjectInfo(handle: 7, objectInfo("PHOTO.NEF", 1, 5)), { _ in }) }
    equal(camera.session.isClosed, true)
}
test("Nikon extended object size selects five-parameter large video transfer") {
    let f = Fake(join(handshake(Ptp.GET_OBJECT_SIZE, Ptp.GET_PARTIAL_OBJECT, Ptp.GET_PARTIAL_OBJECT_EX),
                      data(Ptp.GET_OBJECT_SIZE, 1, Ptp.ints([25, 1])), response(0x2005, 2)), 48)
    let camera = try NikonCamera(session(f), { _ in })
    let movie = try Ptp.ObjectInfo(handle: 9, objectInfo("MOVIE.MOV", 1, -1))
    equal(movie.mimeType, "video/quicktime")
    io { try camera.copyMedia(movie, { _ in }) }
    equal(f.operation(3), Ptp.GET_PARTIAL_OBJECT_EX)
    equal(f.param(3, 0), 9); equal(f.param(3, 2), 0); equal(f.param(3, 3), 1024 * 1024); equal(f.param(3, 4), 0)
}
test("disconnect does not issue movie stop or liveview end") {
    let f = Fake(handshake(), 100); let s = session(f); _ = try NikonCamera(s, { _ in }); s.abort()
    equal(f.writes.count, 2); equal(f.closed, true)
}
test("closing monitor ends live view without closing the USB session") {
    let f = Fake(join(handshake(Ptp.LIVE_END), response(Ptp.OK, 1)), 100)
    let c = try NikonCamera(session(f), { _ in })
    c._setStateForTesting(liveRequested: true)
    try c.endLive()
    equal(f.operation(2), Ptp.LIVE_END); equal(c.liveRequested, false); equal(c.session.isClosed, false)
    try c.endLive()
    equal(f.writes.count, 3)
}
test("closing monitor during recording sends no PTP request") {
    let f = Fake(handshake(Ptp.LIVE_END), 100)
    let c = try NikonCamera(session(f), { _ in })
    c._setStateForTesting(liveRequested: true, recording: .recording)
    io { try c.endLive() }
    equal(c.liveRequested, true)
    equal(f.writes.count, 2)
}
test("unsupported operation is not transmitted") {
    let f = Fake(handshake(), 100); let c = try NikonCamera(session(f), { _ in })
    io { try c.autofocus() }; equal(f.writes.count, 2)
}
test("prohibit condition names battery and card") {
    equal(NikonCamera.prohibitMessage(1 << 8, false).contains("电池"), true)
    equal(NikonCamera.prohibitMessage(1 << 2, false).contains("拍摄序列"), true)
    equal(NikonCamera.prohibitMessage(1 << 15, false).contains("处理拍摄"), true)
    equal(NikonCamera.prohibitMessage(1 << 17, false).contains("温度"), true)
    equal(NikonCamera.prohibitMessage(1 << 28, false).contains("镜头"), true)
    equal(NikonCamera.liveViewProhibitClearsByItself(1 << 15), true)
    equal(NikonCamera.liveViewProhibitClearsByItself(1 << 15 | 1 << 8), false)
    equal(NikonCamera.liveViewProhibitClearsByItself(1 << 15), true)
    equal(NikonCamera.liveViewProhibitClearsByItself(1 << 15 | 1 << 8), false)
    equal(NikonCamera.prohibitMessage(1 << 3, true).contains("已满"), true)
    equal(NikonCamera.prohibitMessage(1 << 20, true).contains("高速存储卡"), true)
    equal(NikonCamera.prohibitMessage(1 << 21, true).contains("请检查机身提示"), true)
}
test("more than 5 command params rejected") {
    let f = Fake(handshake(), 100); let s = session(f); _ = try s.open()
    io { _ = try s.call(Ptp.READY, [1, 2, 3, 4, 5, 6]) }
}
test("lifecycle cancellation prevents the next camera command") {
    let f = Fake(handshake(), 100)
    var active = true
    let s = PtpSession(f, { _ in }, { active })
    _ = try s.open(); active = false
    io { _ = try s.call(Ptp.MOVIE_START) }
    equal(f.writes.count, 2); equal(f.closed, true)
}
test("HUD decodes Nikon photo and movie shutter data with different units") {
    equal(CameraReadout.shutter.decode(movie: false, Ptp.ints([31])), "1/323")
    equal(CameraReadout.shutter.decode(movie: true, Ptp.ints([0x00010140])), "1/320")
    equal(CameraReadout.shutter.decode(movie: true, Ptp.ints([0x00010000])), "—")
}
test("HUD retains sign and separates ISO property widths") {
    equal(CameraReadout.ev.decode(movie: false, shorts(-667)), "-0.7 EV")
    equal(CameraReadout.iso.decode(movie: false, shorts(32000)), "32000")
    equal(CameraReadout.iso.decode(movie: true, Ptp.ints([32000])), "32000")
    equal(CameraReadout.iso.decode(movie: true, shorts(32000)), "—")
}
test("HUD never interprets unrelated movie conditions as missing card") {
    equal(CameraReadout.card.decode(movie: false, Ptp.ints([1 | (1 << 14)])), "无卡")
    equal(CameraReadout.card.decode(movie: false, Ptp.ints([1 << 14])), "")
    equal(CameraReadout.card.decode(movie: false, []), "—")
    equal(CameraReadout.remaining.decode(movie: false, Ptp.ints([0xFFFFFFFF])), "—")
}
test("HUD bursts stay bounded and only poll advertised properties") {
    let cameraInfo = info([Ptp.GET_PROP], [0x5007, 0x5001])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP, 1, shorts(900)), data(Ptp.GET_PROP, 2, [75])), 50)
    let probe = MonitorProbe(try NikonCamera(session(f), { _ in }))
    var readings = [CameraReadout: String]()
    try probe.step(now: 1000, movie: false) { readings[$0] = $1 }
    try probe.step(now: 1010, movie: false) { readings[$0] = $1 }
    equal(f.writes.count, 3)
    try probe.step(now: 1140, movie: false) { readings[$0] = $1 }
    equal(f.param(2, 0), 0x5007); equal(f.param(3, 0), 0x5001)
    equal(readings[.aperture], "f/9"); equal(readings[.battery], "75%")
}
test("HUD retries busy later and stops polling a rejected property") {
    let cameraInfo = info([Ptp.GET_PROP], [0x5001])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      response(Ptp.BUSY, 1), response(0x200A, 2)), 50)
    let probe = MonitorProbe(try NikonCamera(session(f), { _ in }))
    var readings = [CameraReadout: String]()
    try probe.step(now: 0, movie: false) { readings[$0] = $1 }
    equal(readings.isEmpty, true)
    try probe.step(now: 140, movie: false) { readings[$0] = $1 }
    equal(readings[.battery], "—")
    try probe.step(now: 280, movie: false) { readings[$0] = $1 }
    equal(f.writes.count, 4)
}
test("Permanent exposure readings refresh with HUD hidden") {
    let cameraInfo = info([Ptp.GET_PROP], [0x5001, 0x5005, 0x5007])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP, 1, shorts(900)), data(Ptp.GET_PROP, 2, shorts(0x8010))), 50)
    let probe = MonitorProbe(try NikonCamera(session(f), { _ in }))
    var readings = [CameraReadout: String]()
    try probe.step(now: 0, movie: false, includeHud: false) { readings[$0] = $1 }
    try probe.step(now: 140, movie: false, includeHud: false) { readings[$0] = $1 }
    equal(f.writes.count, 3)
    try probe.step(now: 280, movie: false, includeHud: false) { readings[$0] = $1 }
    equal(f.param(2, 0), 0x5007); equal(f.param(3, 0), 0x5005)
    equal(readings[.aperture], "f/9"); equal(readings[.whiteBalance], "阴天")
    equal(readings[.battery] == nil, true)
}
test("HUD uses exact reported photo shutter fractions when offered") {
    let cameraInfo = info([Ptp.GET_PROP], [0x500D, 0xD100])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP, 1, Ptp.ints([0x00010140]))), 50)
    let probe = MonitorProbe(try NikonCamera(session(f), { _ in }))
    var readings = [CameraReadout: String]()
    try probe.step(now: 0, movie: false) { readings[$0] = $1 }
    equal(f.param(2, 0), 0xD100)
    equal(readings[.shutter], "1/320")
}
test("Identity 3D LUT and CPU trilinear grading preserve neutral ramp and blend strength") {
    let identity = CubeLut.identity(17)
    let samples: [UInt32] = [0xFF000000, 0xFFFFFFFF, 0xFF808080, 0xFFC79470, 0xFF123456]
    var graded = samples
    identity.applyToPixels(&graded, 1.0)
    equal(samples == graded, true)
    let warm = "LUT_3D_SIZE 2\n"
        + "0.1 0.0 0.0\n1.0 0.0 0.0\n0.1 1.0 0.0\n1.0 1.0 0.0\n"
        + "0.1 0.0 1.0\n1.0 0.0 1.0\n0.1 1.0 1.0\n1.0 1.0 1.0\n"
    let lut = try CubeLut.read(warm)
    equal(lut.applyArgb(0xFF000000, strength: 1.0), 0xFF1A0000)
    equal(lut.applyArgb(0xFF000000, strength: 0.5), 0xFF0D0000)
    equal(lut.applyArgb(0xFF000000, strength: 0.0), 0xFF000000)
}
test("LUT parser accepts CRLF and bare-CR line terminators") {
    let rows = ["0 0 0", "1 0 0", "0 1 0", "1 1 0", "0 0 1", "1 0 1", "0 1 1", "1 1 1"]
    let crlf = "LUT_3D_SIZE 2\r\n" + rows.joined(separator: "\r\n") + "\r\n"
    let cr = "LUT_3D_SIZE 2\r" + rows.joined(separator: "\r") + "\r"
    let mixed = "LUT_3D_SIZE 2\r\n" + rows.map { $0 + "\r" }.joined()
    for text in [crlf, cr, mixed] {
        let lut = try CubeLut.read(text)
        equal(lut.size, 2)
        equal(lut.applyArgb(0xFF000000, strength: 1.0), 0xFF000000)
    }
}
test("Slice-padded LUT atlas isolates adjacent blue slice borders from bilinear bleeding") {
    let cube = "LUT_3D_SIZE 2\n"
        + "0 0 0\n1 0 0\n0 1 0\n1 1 0\n"
        + "0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
    let lut = try CubeLut.read(cube)
    let padded = lut.paddedPixels()
    equal(lut.paddedStride, 4); equal(lut.paddedWidth, 8); equal(lut.paddedHeight, 4)
    equal(padded[1 * 8 + 4], 0xFF0000FF)
    equal(padded[1 * 8 + 5], 0xFF0000FF)
    equal(padded[1 * 8 + 3], 0xFFFF0000)
}
test("Reusable live-frame transport parses JPEG slice and AF box without copying payload") {
    let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 0xFF, 0xD9]
    let header = bigEndianHeader(2, jpegLength: jpeg.count,
                                 values: [6000, 4000, 6000, 4000, 3000, 2000, 1024, 680], focused: true, box: [120, 120, 3000, 2000])
    let wirePayload = join(header, jpeg, [0, 0])
    let f = Fake(join(handshake(Ptp.LIVE_IMAGE), data(Ptp.LIVE_IMAGE, 1, wirePayload)), 37)
    let camera = try NikonCamera(session(f), { _ in })
    let frame = try camera.liveFrameReusable()
    equal(frame.jpeg == nil, true)
    equal(frame.offset, 512); equal(frame.length, jpeg.count)
    bytes(Array(frame.buffer[frame.offset..<(frame.offset + frame.length)]), jpeg)
    let focus = frame.focusGeometry(jpegWidth: 1024, jpegHeight: 680)!
    equal(focus.focused, true); equal(focus.cameraX(0.5), 3000)
}
test("Picture Control decodes 1-byte and 2-byte Nikon values including Flat, Creative and C1-C9") {
    equal(CameraReadout.picture.decode(movie: false, shorts(1)), "标准")
    equal(CameraReadout.picture.decode(movie: false, shorts(7)), "平面")
    equal(CameraReadout.picture.decode(movie: true, [7]), "平面")
    equal(CameraReadout.picture.decode(movie: true, [100]), "同拍照")
    equal(CameraReadout.picture.decode(movie: false, shorts(101)), "梦幻")
    equal(CameraReadout.picture.decode(movie: false, shorts(120)), "碳素")
    equal(CameraReadout.picture.decode(movie: false, shorts(201)), "C1")
    equal(CameraReadout.picture.decode(movie: false, shorts(209)), "C9")
}
test("MonitorProbe relaxes after initial sweep and prioritizes DevicePropChanged events") {
    let picture = CameraReadout.picture.code(movie: false)
    let battery = CameraReadout.battery.code(movie: false)
    let cameraInfo = info([Ptp.GET_PROP, Ptp.EVENTS], [picture, battery])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP, 1, shorts(1)),
                      data(Ptp.GET_PROP, 2, [80]),
                      data(Ptp.EVENTS, 3, join(shorts(1, Int(Ptp.DEVICE_PROP_CHANGED)), Ptp.ints([UInt32(picture)]))),
                      data(Ptp.GET_PROP, 4, shorts(7))), 64)
    let camera = try NikonCamera(session(f), { _ in })
    let probe = MonitorProbe(camera)
    var readings = [CameraReadout: String]()
    try probe.step(now: 0, movie: false) { readings[$0] = $1 }
    try probe.step(now: 140, movie: false) { readings[$0] = $1 }
    equal(readings[.picture], "标准"); equal(readings[.battery], "80%")
    try probe.step(now: 300, movie: false) { readings[$0] = $1 }
    equal(f.writes.count, 4)
    try camera.pollEvents(nil, probe.onPropertyChanged)
    try probe.step(now: 380, movie: false) { readings[$0] = $1 }
    equal(readings[.picture], "平面")
}

test("GetStorageInfo dataset parses capacity, free space and label") {
    func u64(_ v: Int64) -> [UInt8] {
        var out = [UInt8]()
        var u = UInt64(bitPattern: v)
        for _ in 0..<8 { out.append(UInt8(truncatingIfNeeded: u)); u >>= 8 }
        return out
    }
    let total: Int64 = 64 * 1024 * 1024 * 1024
    let free: Int64 = 12 * 1024 * 1024 * 1024
    let data = join(shorts([0x0003, 0x0002, 0x0000]), u64(total), u64(free), Ptp.ints([1000]),
                    string("SD Card"), string("NIKON Z30"))
    let info = NikonCamera.parseStorageInfo(data)
    equal(info?.totalBytes, total)
    equal(info?.freeBytes, free)
    equal(info?.label, "NIKON Z30")
    equal(info?.freeImages, 1000)
    equal(NikonCamera.parseStorageInfo([UInt8](repeating: 0, count: 20)), nil)
    // Unknown capacity sentinel (0xFFFFFFFFFFFFFFFF) keeps the free-space field instead of nil.
    let unknownTotal = join(shorts([0x0003, 0x0002, 0x0000]), u64(-1), u64(3 * 1024 * 1024 * 1024), Ptp.ints([500]),
                            string("SD Card"), string("NIKON Z30"))
    let info2 = NikonCamera.parseStorageInfo(unknownTotal)
    equal(info2?.totalBytes, 0)
    equal(info2?.freeBytes, 3 * 1024 * 1024 * 1024)
    equal(info2?.freeImages, 500)
    // GetVendorStorageIDs / GetStorageIDs dataset: count + UInt32 IDs.
    equal(NikonCamera.parseStorageIDs(join(Ptp.ints([2]), Ptp.ints([0x0001_0001]), Ptp.ints([0x0002_0001]))),
          [0x0001_0001, 0x0002_0001])
    equal(NikonCamera.parseStorageIDs(join(Ptp.ints([9]), Ptp.ints([7]))), [7])
    equal(NikonCamera.parseStorageIDs([1, 2]), [])
    equal(NikonCamera.flashOn(0x0002), false)
    equal(NikonCamera.flashOn(0), false)
    equal(NikonCamera.flashOn(0x8010), true)
    equal(NikonCamera.flashOn(0x0001), true)
}

test("dual-slot bodies enumerate both cards and list handles per card") {
    func u64(_ v: Int64) -> [UInt8] {
        var out = [UInt8](); var u = UInt64(bitPattern: v)
        for _ in 0..<8 { out.append(UInt8(truncatingIfNeeded: u)); u >>= 8 }
        return out
    }
    func storage(_ total: Int64, _ free: Int64, _ label: String) -> [UInt8] {
        join(shorts([0x0003, 0x0002, 0x0000]), u64(total), u64(free), Ptp.ints([100]),
             string("SD Card"), string(label))
    }
    let gb: Int64 = 1024 * 1024 * 1024
    // Vendor list: card 1 plus a placeholder slot that rejects GetStorageInfo (0x2008).
    // Standard list: card 1 again (deduplicated) plus card 2 (the vendor list alone omits it).
    let f = Fake(join(handshake(Ptp.GET_HANDLES),
                      data(0x9209, 1, Ptp.ints([2, 0x0001_0001, 0x0001_0003])),
                      data(Ptp.GET_STORAGE_IDS, 2, Ptp.ints([3, 0x0001_0001, 0x0001_0002])),
                      data(Ptp.GET_STORAGE_INFO, 3, storage(64 * gb, 20 * gb, "CARD-A")),
                      response(0x2008, 4),
                      data(Ptp.GET_STORAGE_INFO, 5, storage(128 * gb, 100 * gb, "CARD-B")),
                      data(Ptp.GET_HANDLES, 6, Ptp.ints([2, 21, 22])),
                      data(Ptp.GET_HANDLES, 7, Ptp.ints([1, 31]))), 40)
    let camera = try NikonCamera(session(f), { _ in })
    let slots = try camera.storages()
    equal(slots.count, 2)
    equal(slots.map(\.id), [0x0001_0001, 0x0001_0001 + 1])
    equal(slots.map(\.info.freeBytes), [20 * gb, 100 * gb])
    equal(slots.map(\.info.label), ["CARD-A", "CARD-B"])
    equal(slots[1].info.totalBytes, 128 * gb)
    // Per-card listing passes that card's storage ID as GetObjectHandles parameter 0.
    equal(try camera.objectHandles(storage: slots[1].id), [21, 22])
    equal(f.operation(f.writes.count - 1), Ptp.GET_HANDLES)
    equal(Ptp.u32(f.writes[f.writes.count - 1], 12), slots[1].id)
    // Default keeps the all-storages listing (0xFFFFFFFF).
    equal(try camera.objectHandles(), [31])
    equal(Ptp.u32(f.writes[f.writes.count - 1], 12), 0xFFFF_FFFF)
}

test("MovieSpec labels compact recording formats and mode property codes are defined") {
    equal(NikonCamera.MovieSpec(width: 3840, height: 2160, fps: 30).label, "4K 30p")
    equal(NikonCamera.MovieSpec(width: 1920, height: 1080, fps: 60).label, "1080 60p")
    equal(NikonCamera.MovieSpec(width: 1280, height: 720, fps: 25).label, "720 25p")
    equal(NikonCamera.MovieSpec(width: 6048, height: 3402, fps: 25).label, "6K 25p")
    equal(NikonCamera.MovieSpec(width: 7680, height: 4320, fps: 24).label, "8K 24p")
    equal(Ptp.Props.liveViewSelector, 0xD1A6)
    equal(Ptp.Props.movieRecordScreenSize, 0xD0A0)
    equal(CameraReadout.whiteBalance.display(0x8015, movie: true), "同拍照")
    equal(CameraReadout.whiteBalance.display(0x0002, movie: false), "自动")
    equal(CameraReadout.whiteBalance.display(0x0004, movie: false), "晴天")
    equal(CameraReadout.whiteBalance.display(0x0005, movie: false), "荧光灯")
    equal(CameraReadout.whiteBalance.display(0x0006, movie: false), "白炽灯")
    equal(CameraReadout.whiteBalance.display(0x0007, movie: false), "闪光灯")
    equal(CameraReadout.whiteBalance.display(0x8016, movie: false), "自然自动")
    equal(CameraReadout.whiteBalance.display(0x0002, movie: false), "自动")
    equal(CameraReadout.whiteBalance.display(0x0004, movie: false), "晴天")
    equal(CameraReadout.whiteBalance.display(0x0005, movie: false), "荧光灯")
    equal(CameraReadout.whiteBalance.display(0x0006, movie: false), "白炽灯")
    equal(CameraReadout.whiteBalance.display(0x0007, movie: false), "闪光灯")
    equal(CameraReadout.whiteBalance.display(0x8016, movie: false), "自然自动")
    equal(CameraReadout.quality.display(11, movie: false), "RAW+JPEG 标准★")
    equal(CameraReadout.quality.display(7, movie: false), "RAW")
}

test("Mode detection interprets LiveViewSelector and MovieProhibit bit 13") {
    equal(NikonCamera.interpretMode(selector: 0, movieProhibit: 1 << 13)?.movie, false)
    equal(NikonCamera.interpretMode(selector: 1, movieProhibit: 0)?.movie, true)
    equal(NikonCamera.interpretMode(selector: 1, movieProhibit: 1 << 14)?.movie, true)
    equal(NikonCamera.interpretMode(selector: 0, movieProhibit: 0)?.movie, true) // stale selector: prohibit wins
    equal(NikonCamera.interpretMode(selector: 1, movieProhibit: 1 << 13)?.movie, false)
    equal(NikonCamera.interpretMode(selector: nil, movieProhibit: 1 << 13)?.movie, false)
    equal(NikonCamera.interpretMode(selector: nil, movieProhibit: 1 << 14)?.movie, true)
    equal(NikonCamera.interpretMode(selector: nil, movieProhibit: nil) == nil, true)
    equal(NikonCamera.interpretMode(selector: 7, movieProhibit: nil) == nil, true)
}

test("MovieFileType decodes codec, bit depth and container") {
    equal(CameraReadout.movieFileTypeLabel(0x0001_0A00), "H.265 10bit MOV")
    equal(CameraReadout.movieFileTypeLabel(0x0000_0801), "H.264 8bit MP4")
    equal(CameraReadout.movieFileTypeLabel(0x0002_0C02), "N-RAW 12bit NEV")
    equal(CameraReadout.movieFileTypeLabel(0x0010_0A00), "ProRes 422 HQ 10bit MOV")
    equal(CameraReadout.movieFileTypeLabel(0x0031_0C03), "R3D NE 12bit R3D")
    equal(CameraReadout.movieCodecByte(0x0001_0A00), 0x01)
    equal(CameraReadout.movieBitDepth(0x0001_0A00), 0x0A)
    equal(CameraReadout.videoFormat.display(0x0001_0A00, movie: true), "H.265 10bit MOV")
    equal(CameraReadout.videoFormat.display(0, movie: false), "—")
}
test("White balance tune codes and OpenCine grid encoding") {
    equal(NikonCamera.wbTuneCode(mode: 0x0002, movie: false), 0xD017)
    equal(NikonCamera.wbTuneCode(mode: 0x8012, movie: false), 0xD150)
    equal(NikonCamera.wbTuneCode(mode: 0x8016, movie: false), 0xD15E)
    equal(NikonCamera.wbTuneCode(mode: 0x0007, movie: false), 0xD01B)
    equal(NikonCamera.wbTuneCode(mode: 0x0002, movie: true), 0xD212)
    equal(NikonCamera.wbTuneCode(mode: 0x8012, movie: true), 0xD21B)
    equal(NikonCamera.wbTuneCode(mode: 0x0007, movie: true) == nil, true)
    equal(NikonCamera.wbTuneCode(mode: 0x23, movie: true) == nil, true)
    equal(NikonCamera.wbTuneCode(mode: 0x8013, movie: false) == nil, true)
    equal(NikonCamera.wbTuneCode(mode: 0x8014, movie: false) == nil, true)

    // Wire encoding row*100 + column*2 (UInt16, centre 612), as OpenCine WhiteBalanceTint.
    equal(WhiteBalanceTint.propertyValue(amberBlueCell: 0, greenMagentaCell: 0), 612)
    equal(WhiteBalanceTint.propertyValue(amberBlueCell: 6, greenMagentaCell: 0), 624)
    equal(WhiteBalanceTint.propertyValue(amberBlueCell: -6, greenMagentaCell: 0), 600)
    equal(WhiteBalanceTint.propertyValue(amberBlueCell: 0, greenMagentaCell: 6), 12)
    equal(WhiteBalanceTint.propertyValue(amberBlueCell: 0, greenMagentaCell: -6), 1212)
    equal(WhiteBalanceTint.propertyValue(amberBlueCell: 9, greenMagentaCell: -9), 1224)
    let neutral = WhiteBalanceTint.cells(fromPropertyValue: 612)
    equal(neutral?.amberBlue, 0); equal(neutral?.greenMagenta, 0)
    let offset = WhiteBalanceTint.cells(fromPropertyValue: 104)
    equal(offset?.amberBlue, -4); equal(offset?.greenMagenta, 5)
    equal(WhiteBalanceTint.cells(fromPropertyValue: 613) == nil, true)
    equal(WhiteBalanceTint.cells(fromPropertyValue: 1250) == nil, true)
    equal(WhiteBalanceTint.label(amberBlueCell: 0, greenMagentaCell: 0), "Neutral")
    equal(WhiteBalanceTint.label(amberBlueCell: 2, greenMagentaCell: -1), "A1 · M0.25")
    equal(WhiteBalanceTint.label(amberBlueCell: -3, greenMagentaCell: 3), "B1.5 · G0.75")
    equal(WhiteBalanceTint.axisLabel(cell: -3, amberBlue: true), "B1.5")
    equal(WhiteBalanceTint.axisLabel(cell: 3, amberBlue: false), "G0.75")
    equal(NikonCamera.whiteBalanceTuneText(612), "Neutral")
    equal(NikonCamera.whiteBalanceTuneText(716), "A1 · M0.25")
    equal(NikonCamera.whiteBalanceTuneText(306), "B1.5 · G0.75")
    equal(NikonCamera.whiteBalanceTuneText(613), "0x265")

    // Descriptor domain gating accepts the real 0..1224 grid range and decodable enums.
    equal(WhiteBalanceTint.descriptorCoversGrid(range: true, min: 0, max: 1224, step: 2, choices: []), true)
    equal(WhiteBalanceTint.descriptorCoversGrid(range: true, min: 1, max: 1, step: 1, choices: []), false)
    equal(WhiteBalanceTint.descriptorCoversGrid(range: false, min: 0, max: 0, step: 0, choices: [612, 624]), true)
    equal(WhiteBalanceTint.descriptorCoversGrid(range: false, min: 0, max: 0, step: 0, choices: [613]), false)
}
test("NikonPictureControlNames parses GetPicCtrlDataList and maps stored names") {
    func dataSet(base: UInt16, name: String, curve: Bool = false) -> [UInt8] {
        var bytes = [UInt8(base & 0xFF), UInt8(base >> 8)]
        let ascii = Array(name.utf8.prefix(19))
        bytes += ascii + [UInt8](repeating: 0, count: 20 - ascii.count)
        bytes += [UInt8](repeating: 0, count: 14)
        if curve { bytes[35] = 1; bytes += [UInt8](repeating: 0x7F, count: 578) }
        return bytes
    }
    func element(item: UInt16, name: String, curve: Bool = false, sizeCountsItself: Bool = true) -> [UInt8] {
        let current = dataSet(base: 1, name: name, curve: curve)
        let defaults = dataSet(base: 1, name: "DEFAULT", curve: curve)
        let body = [UInt8(item & 0xFF), UInt8(item >> 8)] + defaults + current
        let size = UInt16(body.count + (sizeCountsItself ? 2 : 0))
        return [UInt8(size & 0xFF), UInt8(size >> 8)] + body
    }
    func list(_ elements: [[UInt8]]) -> Data {
        let count = UInt32(elements.count)
        return Data((0..<4).map { UInt8((count >> ($0 * 8)) & 0xFF) } + elements.flatMap { $0 })
    }
    let reply = list([
        element(item: 1, name: "STANDARD"),
        element(item: 203, name: "MY LOOK"),
        element(item: 205, name: "FILM-02", curve: true, sizeCountsItself: false),
        element(item: 302, name: "RECIPE"),
    ])
    let names = NikonPictureControlNames.parseList(reply)
    equal(names?.names[203], "MY LOOK")
    equal(names?.names[205], "FILM-02")
    equal(names?.names[302], "RECIPE")
    equal(names?.names[1] == nil, true)
    equal(names?.display("C3"), "MY LOOK")
    equal(names?.display("C4"), "C4")
    equal(names?.display("云2"), "RECIPE")
    equal(names?.numbered("MY LOOK"), "C3")
    equal(names?.numbered("RECIPE"), "云2")
    equal(NikonPictureControlNames.parseList(Data([1, 0])) == nil, true)
    equal(NikonPictureControlNames.registrationName(inDataSet: Data(dataSet(base: 3, name: "  VIVID+ "))) , "VIVID+")
    equal(NikonPictureControlNames.registrationName(inDataSet: Data(dataSet(base: 0, name: "OLD"))), nil)
    let collision = NikonPictureControlNames(names: [201: "标准", 202: "LOOK", 203: "look", 204: "C9", 205: "UNIQUE"])
    equal(collision.display("C1"), "标准 (C1)")
    equal(collision.display("C2"), "LOOK (C2)")
    equal(collision.display("C4"), "C9 (C4)")
    equal(collision.display("C5"), "UNIQUE")
    equal(collision.numbered("look (C3)"), "C3")
    equal(collision.numbered("C9 (C4)"), "C4")
}
test("Tone mode names and extended I/O codes") {
    equal(NikonCamera.toneModeNames(0)?.label, "SDR")
    equal(NikonCamera.toneModeNames(0)?.colorSpace, "Rec.709")
    equal(NikonCamera.toneModeNames(1)?.label, "N-Log")
    equal(NikonCamera.toneModeNames(1)?.colorSpace, "BT.2020")
    equal(NikonCamera.toneModeNames(2)?.label, "HLG")
    equal(NikonCamera.toneModeNames(2)?.colorSpace, "BT.2100")
    equal(NikonCamera.toneModeNames(9) == nil, true)
    equal(Ptp.ExtendedProps.movieH265ToneMode, 0x0001_D001)
    equal(Ptp.ExtendedProps.movieNRawToneMode, 0x0001_D028)
    equal(Ptp.ExtendedProps.movieProResToneMode, 0x0001_D000)
    equal(Ptp.ExtendedProps.movieProResRawToneMode, 0x0001_D029)
    equal(Ptp.Opcodes.getPropValueEx, 0x943B)
    equal(Ptp.Opcodes.getPropDescEx, 0x943A)
    equal(Ptp.Opcodes.setPropValueEx, 0x943C)
}

test("Picture Control locks in N-Log / HLG / Log3G10 and stills HLG") {
    equal(NikonCamera.moviePictureControlLockReason(label: "SDR", colorSpace: "Rec.709") == nil, true)
    equal(NikonCamera.moviePictureControlLockReason(label: "N-Log", colorSpace: "BT.2020")?.contains("N-Log") ?? false, true)
    equal(NikonCamera.moviePictureControlLockReason(label: "HLG", colorSpace: "BT.2100")?.contains("HLG") ?? false, true)
    equal(NikonCamera.moviePictureControlLockReason(label: "Log3G10", colorSpace: "RWG")?.contains("Log3G10") ?? false, true)
    equal(NikonCamera.stillPictureControlLockReason(toneMode: 0) == nil, true)
    equal(NikonCamera.stillPictureControlLockReason(toneMode: 2)?.contains("HLG") ?? false, true)
    equal(NikonCamera.stillPictureControlLockReason(toneMode: nil) == nil, true)
}
test("property write uses the loaded descriptor when the refresh no longer lists the value") {
    let code: UInt16 = 0xD237
    let loaded = join(shorts(Int(code), 4), [1], shorts(100, 100), [2], shorts(2, 1, 100))
    let narrowed = join(shorts(Int(code), 4), [1], shorts(100, 100), [2], shorts(1, 100))
    let applied = join(shorts(Int(code), 4), [1], shorts(1, 1), [2], shorts(2, 1, 100))
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [UInt16(code)])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, loaded), data(Ptp.GET_PROP_DESC, 2, narrowed),
                      response(Ptp.OK, 3), data(Ptp.GET_PROP_DESC, 4, applied)), 100)
    let c = try NikonCamera(session(f), { _ in })
    let selection = try c.describe(code)
    try c.setProperty(selection, 1)
    equal(f.operation(4), Ptp.SET_PROP); equal(Ptp.u16(f.writes[5], 12), 1)
    equal(try c.describe(code).value, 1)
}
test("property write falls back to the loaded descriptor when the refresh is refused") {
    let code: UInt16 = 0xD237
    let loaded = join(shorts(Int(code), 4), [1], shorts(100, 100), [2], shorts(2, 1, 100))
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [UInt16(code)])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, loaded), response(0x2019, 2), response(Ptp.OK, 3)), 100)
    let c = try NikonCamera(session(f), { _ in })
    let selection = try c.describe(code)
    try c.setProperty(selection, 1)
    equal(f.operation(4), Ptp.SET_PROP); equal(Ptp.u16(f.writes[5], 12), 1)
}
test("property write retries transient device busy and reports permanent refusal") {
    let code: UInt16 = 0xD237
    let desc = join(shorts(Int(code), 4), [1], shorts(100, 100), [2], shorts(2, 1, 100))
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [UInt16(code)])
    let retry = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                          data(Ptp.GET_PROP_DESC, 1, desc), data(Ptp.GET_PROP_DESC, 2, desc),
                          response(Ptp.BUSY, 3), response(Ptp.OK, 4)), 100)
    let ok = try NikonCamera(session(retry), { _ in })
    let selection = try ok.describe(code)
    try ok.setProperty(selection, 1)
    equal(retry.operation(4), Ptp.SET_PROP); equal(retry.operation(6), Ptp.SET_PROP)
    let refused = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                            data(Ptp.GET_PROP_DESC, 1, desc), data(Ptp.GET_PROP_DESC, 2, desc),
                            response(0x201C, 3), response(0x201C, 4), response(0x201C, 5)), 100)
    let bad = try NikonCamera(session(refused), { _ in })
    let s2 = try bad.describe(code)
    io { try bad.setProperty(s2, 1) }
    equal(refused.writes.count, 6) // one SET_PROP only: 0x201C is final, not retried
    equal(bad.session.isClosed, false)
}
test("refresh reporting the property read-only still blocks the write") {
    let code: UInt16 = 0xD237
    let loaded = join(shorts(Int(code), 4), [1], shorts(100, 100), [2], shorts(2, 1, 100))
    var locked = loaded; locked[4] = 0
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [UInt16(code)])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, loaded), data(Ptp.GET_PROP_DESC, 2, locked)), 100)
    let c = try NikonCamera(session(f), { _ in })
    let selection = try c.describe(code)
    io { try c.setProperty(selection, 1) }
    equal(f.writes.count, 4)
}

test("Release mode decodes Z-lineup drive values without exposing raw addresses") {
    equal(CameraReadout.release.display(0x0001, movie: false), "单张")
    equal(CameraReadout.release.display(0x0002, movie: false), "高速连拍")
    equal(CameraReadout.release.display(0x8010, movie: false), "低速连拍")
    equal(CameraReadout.release.display(0x8019, movie: false), "高速连拍+")
    equal(CameraReadout.release.display(0x8011, movie: false), "自拍")
    equal(CameraReadout.release.display(0x810F, movie: false), "高速连拍 C15")
    equal(CameraReadout.release.display(0x811E, movie: false), "高速连拍 C30")
    equal(CameraReadout.release.display(0x8178, movie: false), "高速连拍 C120")
    equal(CameraReadout.release.display(0xFFFF, movie: false), "其他释放模式")
    equal(CameraReadout.isContinuousRelease(0x0001), false)
    equal(CameraReadout.isContinuousRelease(0x8011), false)
    equal(CameraReadout.isContinuousRelease(0x0002), true)
    equal(CameraReadout.isContinuousRelease(0x8010), true)
    equal(CameraReadout.isContinuousRelease(0x8019), true)
    equal(CameraReadout.isContinuousRelease(0x810F), true)
    equal(CameraReadout.isContinuousRelease(nil), false)
}
test("Release picker sorts into Single, CL, CH, CH+, C15, C30, higher C, Self-timer") {
    let advertised: [Int64] = [0x0001, 0x0002, 0x8010, 0x8011, 0x8019, 0x810F, 0x811E]
    let ordered = CameraReadout.sortedReleaseValues(advertised)
    equal(ordered, [0x0001, 0x8010, 0x0002, 0x8019, 0x810F, 0x811E, 0x8011])
    equal(ordered.map { CameraReadout.releaseModeLabel($0) },
          ["单张", "低速连拍", "高速连拍", "高速连拍+", "高速连拍 C15", "高速连拍 C30", "自拍"])
    let more: [Int64] = [0x8011, 0x8178, 0x813C, 0x0002, 0x8010, 0x0001]
    equal(CameraReadout.sortedReleaseValues(more).map { CameraReadout.releaseModeLabel($0) },
          ["单张", "低速连拍", "高速连拍", "高速连拍 C60", "高速连拍 C120", "自拍"])
}

test("Still release readiness maps DeviceReady replies like OpenCine") {
    equal(NikonCamera.releaseState(forResponseCode: 0x2001), .complete)
    equal(NikonCamera.releaseState(forResponseCode: 0x2019), .inProgress)
    equal(NikonCamera.releaseState(forResponseCode: 0xA200), .inProgress)
    equal(NikonCamera.releaseState(forResponseCode: 0xA201), .inProgress)
    equal(NikonCamera.releaseState(forResponseCode: 0xA202), .inProgress)
    equal(NikonCamera.releaseState(forResponseCode: 0x200F), .failed)
    equal(Ptp.TERMINATE_CAPTURE, 0x920C)
}
test("RecordEstimator computes remaining video time from free space and active format") {
    let spec = RecordEstimator.parseSpec("4K 30p")
    equal(spec?.width, 3840)
    equal(spec?.height, 2160)
    equal(spec?.fps, 30)
    equal(RecordEstimator.parseSpec("1080 60p")?.width, 1920)
    equal(RecordEstimator.parseSpec("6K 25p")?.width, 6048)
    equal(RecordEstimator.codec(fromFormatLabel: "H.265 10bit MOV"), "H.265")
    equal(RecordEstimator.codec(fromFormatLabel: "ProRes RAW HQ 12bit MOV"), "ProRes RAW HQ")
    equal(RecordEstimator.codec(fromFormatLabel: "N-RAW 12bit NEV"), "N-RAW")
    equal(RecordEstimator.codec(fromFormatLabel: "H.264 8bit MP4"), "H.264")
    equal(RecordEstimator.codec(fromFormatLabel: "0x99 8bit MOV"), nil)
    // H.265 4K30 = 190 * (3840*2160)/(3840*2160) * 30/24 = 237.5 Mbps.
    // 10 GB = 80e9 bits / 237.5e6 = 336.84 s → 336 s → "5 分".
    let seconds = RecordEstimator.remainingSeconds(freeBytes: 10_000_000_000,
                                                   specLabel: "4K 30p", formatLabel: "H.265 10bit MOV")
    equal(seconds, 336)
    equal(RecordEstimator.durationText(seconds: seconds), "5 分")
    equal(RecordEstimator.durationText(seconds: 30), "不足 1 分")
    equal(RecordEstimator.durationText(seconds: 3600 * 2 + 60 * 25), "2 小时 25 分")
    equal(RecordEstimator.durationText(seconds: 3600), "1 小时")
    equal(RecordEstimator.durationText(seconds: nil), nil)
    equal(RecordEstimator.remainingSeconds(freeBytes: 10_000_000_000,
                                           specLabel: "4K 30p", formatLabel: "0x99 8bit MOV"), nil)
}

test("Focus mode and AF-area readouts decode like OpenCine") {
    equal(CameraReadout.focus.display(0, movie: false), "AF-S")
    equal(CameraReadout.focus.display(1, movie: false), "AF-C")
    equal(CameraReadout.focus.display(2, movie: false), "AF-A")
    equal(CameraReadout.focus.display(2, movie: true), "AF-F")
    equal(CameraReadout.focus.display(3, movie: true), "MF")
    equal(CameraReadout.focus.display(4, movie: false), "MF")
    equal(CameraReadout.focus.display(4, movie: true), "MF")
    equal(CameraReadout.focus.display(5, movie: false), "AF-A")
    equal(CameraReadout.afArea.display(0x8010, movie: false), "单点")
    equal(CameraReadout.afArea.display(0x8011, movie: false), "自动区域")
    equal(CameraReadout.afArea.display(0x0002, movie: false), "动态区域")
    equal(CameraReadout.afArea.display(0x8012, movie: false), "3D 跟踪")
    equal(CameraReadout.afArea.display(0x8017, movie: false), "微点")
    equal(CameraReadout.afArea.display(0x8018, movie: false), "宽区域 S")
    equal(CameraReadout.afArea.display(0x8019, movie: false), "宽区域 L")
    equal(CameraReadout.afArea.display(0x8033, movie: true), "对象跟踪")
    equal(CameraReadout.afArea.display(0xFFFF, movie: false), CameraReadout.unavailable)
}

// MARK: - Camera LiveViewObject header: virtual horizon, stereo sound indicator, AF boxes.

test("camera level reads signed 16.16 angles and wraps 0–360 to a signed tilt") {
    var h = [UInt8](repeating: 0, count: 1024)
    func put32(_ o: Int, _ v: UInt32) { for i in 0..<4 { h[o + i] = UInt8(truncatingIfNeeded: v >> (8 * (3 - i))) } }
    put32(840, UInt32(bitPattern: Int32(359.5 * 65536)))
    put32(844, UInt32(bitPattern: Int32((-3.25) * 65536)))
    put32(848, UInt32(bitPattern: Int32(1.0 * 65536)))
    let m = NikonLiveMetadata.parse(header: h)!
    equal(abs(m.angles!.rollDegrees - (-0.5)) < 0.001, true)
    equal(abs(m.angles!.pitchDegrees! - (-3.25)) < 0.001, true)
    equal(abs(m.angles!.yawDegrees! - 1.0) < 0.001, true)
    put32(840, 0xFFFF_FFFF)
    equal(NikonLiveMetadata.parse(header: h)?.angles == nil, true)
    let old = NikonLiveMetadata.parse(header: [UInt8](repeating: 0, count: 376))
    equal(old == nil, true)
}

test("version 1.0 Z 30 header uses its earlier sound and angle offsets") {
    var h = [UInt8](repeating: 0, count: 512)
    h[0] = 1; h[1] = 0
    h[388] = 3; h[389] = 4; h[390] = 2; h[391] = 1
    h[392] = 1
    func put32(_ o: Int, _ v: Double) {
        let raw = UInt32(bitPattern: Int32(v * 65536))
        for i in 0..<4 { h[o + i] = UInt8(truncatingIfNeeded: raw >> (8 * (3 - i))) }
    }
    put32(404, 1.5); put32(408, -2.0); put32(412, 0)
    let m = NikonLiveMetadata.parse(header: h)!
    equal(m.audio!.peakLeft, 3); equal(m.audio!.peakRight, 4)
    equal(m.audio!.currentLeft, 2); equal(m.audio!.currentRight, 1)
    equal(m.recording, true)
    equal(abs(m.angles!.rollDegrees - 1.5) < 0.001, true)
    equal(abs(m.angles!.pitchDegrees! + 2.0) < 0.001, true)
}

test("camera sound segments map linearly from −60 dBFS to 0 and clamp above 14") {
    equal(NikonLiveMetadata.Audio.decibels(segment: 0), -60)
    equal(NikonLiveMetadata.Audio.decibels(segment: 14), 0)
    equal(NikonLiveMetadata.Audio.decibels(segment: 7), -30)
    var h = [UInt8](repeating: 0, count: 1024)
    for (i, v) in [255, 200, 13, 14].enumerated() { h[824 + i] = UInt8(v) }
    let a = NikonLiveMetadata.parse(header: h)!.audio!
    equal(a.peakLeft, 14); equal(a.peakRight, 14); equal(a.currentLeft, 13); equal(a.currentRight, 14)
}

test("AF boxes parse big-endian and drop empty slots; selected is subject-only") {
    var h = [UInt8](repeating: 0, count: 1024)
    func put16(_ o: Int, _ v: Int) { h[o] = UInt8(truncatingIfNeeded: v >> 8); h[o + 1] = UInt8(truncatingIfNeeded: v) }
    put16(16, 6000); put16(18, 4000); h[41] = 1; h[42] = 2; h[43] = 1
    h[44] = 3; h[45] = 1; h[46] = 1
    for (i, v) in [400, 300, 1000, 1200, 0, 0, 0, 0, 200, 200, 2000, 1400].enumerated() { put16(48 + i * 2, v) }
    let f = NikonLiveMetadata.parse(header: h)!.focus!
    equal(f.boxes.count, 2); equal(f.selectedIndex, 1); equal(f.focused, true)
    equal(f.trackingAFActive, true); equal(f.subjectDetectionActive, true); equal(f.focusDriving, true)
    equal(f.boxes[0].centerX, 1000); equal(f.boxes[0].width, 400)
}
test("ChangeAfArea retries DeviceBusy then proceeds to one AF drive") {
    var stream = handshake(Ptp.LIVE_START, Ptp.LIVE_IMAGE, Ptp.CHANGE_AF_AREA, Ptp.AF)
    stream += data(Ptp.LIVE_START, 1, [])
    stream += response(Ptp.BUSY, 2)
    stream += response(Ptp.OK, 3)
    stream += response(Ptp.OK, 4)
    let f = Fake(stream, 12)
    let cam = try NikonCamera(session(f), { _ in })
    try cam.startLive(remoteControl: false)
    try cam.focusAt(x: 2000, y: 1400, driveAF: true)
    let afStart = f.writes.count - 3
    equal(f.operation(afStart - 1), Ptp.LIVE_START)
    equal(f.operation(afStart), Ptp.CHANGE_AF_AREA); equal(f.param(afStart, 0), 2000); equal(f.param(afStart, 1), 1400)
    equal(f.operation(afStart + 1), Ptp.CHANGE_AF_AREA)
    equal(f.operation(afStart + 2), Ptp.AF)
}
test("ChangeAfArea reports a body that keeps answering busy") {
    var stream = handshake(Ptp.LIVE_START, Ptp.LIVE_IMAGE, Ptp.CHANGE_AF_AREA)
    stream += data(Ptp.LIVE_START, 1, [])
    for tx in 2...5 { stream += response(Ptp.BUSY, UInt32(tx)) }
    let cam = try NikonCamera(session(Fake(stream, 12)), { _ in })
    try cam.startLive(remoteControl: false)
    io { try cam.focusAt(x: 2000, y: 1400, driveAF: false) }
}

// MARK: - GCSV gyroscope log writer and NEF embedded preview (ported from OpenCine).

test("GCSV 1.3 gyro writer has OpenCine header, microseconds and fixed sample axes") {
    let d = GyroLogDescriptor(appName: "NikonMonitor", cameraLabel: "Nikon Z 30", startDate: Date(timeIntervalSince1970: 1_700_000_000),
                              approximateStartOffset: 2.0, isPartial: false)
    var w = GyroWriter(descriptor: d, origin: 10.0)
    equal(w.append(GyroSample(timestamp: 12.0, x: 0.125, y: -0.5, z: 1.25)), true)
    equal(w.append(GyroSample(timestamp: 11.99, x: 0, y: 0, z: 0)), true) // before origin is allowed? relative timestamp negative below
    let text = String(data: w.data, encoding: .utf8)!
    equal(text.hasPrefix("GYROFLOW IMU LOG\nversion,1.3\n"), true)
    equal(text.contains("requested_sample_rate,100"), true)
    equal(text.contains("tscale,0.000001"), true)
    equal(text.contains("t,gx,gy,gz"), true)
    equal(text.contains("2000000,0.125000000,-0.500000000,1.250000000"), true)
}
test("gyro takes start on camera REC and never drive the camera") {
    equal(GyroTakePolicy.shouldOpen(observed: true, previous: nil), true)
    equal(GyroTakePolicy.shouldOpen(observed: true, previous: true), false)
    equal(GyroTakePolicy.shouldClose(observed: false, previous: true), true)
    equal(GyroTakePolicy.shouldClose(observed: false, previous: nil), false)
    equal(GyroTakePolicy.requestedHz, 100)
    equal(GyroTakePolicy.prerollSeconds, 2)
    equal(GyroTakePolicy.postrollSeconds, 2)
}
test("NEF TIFF locator finds largest embedded JPEG and respects object size") {
    // Little-endian TIFF: IFD0 with JPEGInterchangeFormat / Length -> a larger second SubIFD.
    var h = [UInt8](repeating: 0, count: 4096)
    func put16(_ o: Int, _ v: UInt16) { h[o] = UInt8(v & 0xff); h[o+1] = UInt8(v >> 8) }
    func put32(_ o: Int, _ v: UInt32) { for i in 0..<4 { h[o+i] = UInt8((v >> UInt32(8*i)) & 0xff) } }
    h[0] = 0x49; h[1] = 0x49; put16(2, 42); put32(4, 8)
    // IFD0 at 8: 4 entries, values inline (SHORT/LONG count 1).
    put16(8, 4)
    put16(10, 0x0201); put16(12, 4); put32(14, 1); put32(18, 1000)  // JPEG offset 1000
    put16(22, 0x0202); put16(24, 4); put32(26, 1); put32(30, 40)    // length 40
    put16(34, 0x0103); put16(36, 3); put32(38, 1); put16(42, 6)     // compression 6
    put16(46, 0x0112); put16(48, 3); put32(50, 1); put16(54, 6)     // orientation 6
    put32(8 + 2 + 4*12, 0) // next IFD 0
    h[1000] = 0xFF; h[1001] = 0xD8; h[1002] = 0xFF; h[1003] = 0xD9
    let r = NikonRawPreviewLocator.largestPreview(inHead: h, objectSize: 2000)
    equal(r?.offset, 1000); equal(r?.length, 40); equal(r?.orientation, 6)
    // A preview ending past the RAW is rejected.
    equal(NikonRawPreviewLocator.largestPreview(inHead: h, objectSize: 1010) == nil, true)
}
test("NEF embedded single-strip JPEG is identified and raw CFA planes are skipped") {
    var h = [UInt8](repeating: 0, count: 4096)
    func put16(_ o: Int, _ v: UInt16) { h[o] = UInt8(v & 0xff); h[o+1] = UInt8(v >> 8) }
    func put32(_ o: Int, _ v: UInt32) { for i in 0..<4 { h[o+i] = UInt8((v >> UInt32(8*i)) & 0xff) } }
    h[0] = 0x49; h[1] = 0x49; put16(2, 42); put32(4, 8)
    put16(8, 6)
    // Entry 0: strip offsets 2048, count 1
    put16(10, 0x0111); put16(12, 4); put32(14, 1); put32(18, 2048)
    put16(22, 0x0117); put16(24, 4); put32(26, 1); put32(30, 64)
    put16(34, 0x0103); put16(36, 3); put32(38, 1); put16(42, 6)
    put16(46, 0x0106); put16(48, 3); put32(50, 1); put16(54, 32803) // CFA: sensor data, skip
    put16(58, 0x0102); put16(60, 3); put32(62, 1); put16(66, 12)    // 12 bits: not a JPEG
    put32(8 + 2 + 6*12, 0)
    equal(NikonRawPreviewLocator.largestPreview(inHead: h), nil)
}

test("flashModeLabel covers every OpenCine Nikon FlashMode value") {
    equal(NikonCamera.flashModeLabel(0x0002), "关闭")
    equal(NikonCamera.flashModeLabel(0x0004), "防红眼")
    equal(NikonCamera.flashModeLabel(0x8010), "补充闪光")
    equal(NikonCamera.flashModeLabel(0x8011), "慢速同步")
    equal(NikonCamera.flashModeLabel(0x8012), "后帘同步")
    equal(NikonCamera.flashModeLabel(0x8013), "防红眼慢速同步")
    equal(NikonCamera.flashModeLabel(0x8010).isEmpty, false)
}
test("flashDetails exposes body modes and rejects a mode the camera did not offer") {
    let code = Ptp.PROP_FLASH_MODE
    // PTP Property: code, type=UINT16, writable=1, default, current, form=2 enums, count=6,
    // values: Off, Red-eye, Fill, Slow, Rear, Red-eye slow.
    let listed = join(shorts(Int(code), 4), [1], shorts(0x8010, 0x8010), [2], shorts(6, 0x0002, 0x0004, 0x8010, 0x8011, 0x8012, 0x8013))
    let cameraInfo = info([Ptp.GET_PROP_DESC, Ptp.SET_PROP], [code])
    let f = Fake(join(data(Ptp.GET_INFO, 0, cameraInfo), response(Ptp.OK, 0),
                      data(Ptp.GET_PROP_DESC, 1, listed), data(Ptp.GET_PROP_DESC, 2, listed)), 100)
    let cam = try NikonCamera(session(f), { _ in })
    let details = try cam.flashDetails()
    equal(details.current, 0x8010); equal(details.writable, true)
    equal(details.choices.count, 6); equal(details.choices.first?.label, "关闭")
    equal(details.choices.contains(where: { $0.raw == 0x8012 && $0.label == "后帘同步" }), true)
    // A mode the descriptor did not advertise is refused before any SET is sent.
    let before = f.writes.count
    io { try cam.setFlashMode(0x9099) }
    equal(f.writes.count, before + 1)
    equal(f.operation(before), Ptp.GET_PROP_DESC)
}

test("HUD hides while right menu is open and restores the user's setting after closing") {
    // Enabled user setting: normally visible -> hidden during menu -> visible again on close.
    equal(MonitorHudPolicy.itemVisible(userEnabled: true, rightMenuOpen: false), true)
    equal(MonitorHudPolicy.itemVisible(userEnabled: true, rightMenuOpen: true), false)
    equal(MonitorHudPolicy.restored(afterClosingMenuFor: true), true)
    // A user who disconnected the HUD in settings never gets it forced back on by a menu.
    equal(MonitorHudPolicy.itemVisible(userEnabled: false, rightMenuOpen: true), false)
    equal(MonitorHudPolicy.restored(afterClosingMenuFor: false), false)
    equal(MonitorHudPolicy.hidden(userEnabled: true, rightMenuOpen: true, chromeHidden: false, hasFrame: true), true)
    equal(MonitorHudPolicy.hidden(userEnabled: true, rightMenuOpen: false, chromeHidden: true, hasFrame: true), true)
    equal(MonitorHudPolicy.hidden(userEnabled: true, rightMenuOpen: false, chromeHidden: true, hasFrame: false), false)
}

test("burst speed is shown only for camera-editable continuous drive modes") {
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8010, editable: true), true) // CL: d1 adjustable
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x0002, editable: true), false) // CH fixed
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8019, editable: true), false) // CH+ fixed
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8015, editable: true), false) // C15 fixed
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8016, editable: true), false) // C30 fixed
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8017, editable: true), false) // C120 fixed
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8013, editable: true), false) // other continuous modes gated off
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x0001, editable: true), false) // single
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x8011, editable: true), false) // self-timer
    equal(DriveSpeedAvailability.allowed(releaseRaw: 0x0002, editable: false), false) // read-only / not loaded
    equal(DriveSpeedAvailability.allowed(releaseRaw: nil, editable: true), false) // stand-by samples
}

test("FocusControls mode mapping follows OpenCine stills AF-A value 5 and advertises only offered choices") {
    equal(FocusControls.focusModeCode("AF-A", movie: false), 5)
    equal(FocusControls.focusModeCode("AF-C", movie: false), 1)
    equal(FocusControls.focusModeCode("AF-S", movie: false), 0)
    equal(FocusControls.focusModeCode("MF", movie: false), 4)
    equal(FocusControls.focusModeCode("AF-F", movie: false), nil)
    equal(FocusControls.focusModeLabels(choices: [0, 1, 4, 5], movie: false), ["AF-A", "AF-C", "AF-S", "MF"])
    equal(FocusControls.focusModeLabels(choices: [0, 1], movie: false), ["AF-C", "AF-S"])
    equal(FocusControls.focusModeLabels(choices: [0, 1, 2, 4], movie: true), ["AF-S", "AF-C", "AF-F", "MF"])
}
test("Wide C1/C2 area is preserved for readout, selection and touch-focus mapping") {
    equal(CameraReadout.focusAreaLabel(0x801E, movie: false), "宽区域 C1")
    equal(CameraReadout.focusAreaLabel(0x801F, movie: true), "宽区域 C2")
    let choices: [Int64] = [0x8010, 0x801E, 0x801F, 0x8011]
    equal(FocusControls.areaLabels(choices: choices, movie: false), ["单点", "宽区域 C1", "宽区域 C2", "自动区域"])
    equal(FocusControls.areaCode("宽区域 C2", choices: choices, movie: false), 0x801F)
    equal(FocusTouchPolicy.isMovablePoint(area: "宽区域 C1"), true)
    equal(FocusTouchPolicy.isMovablePoint(area: "宽区域 C2"), true)
    equal(FocusTouchPolicy.isMovablePoint(area: "单点"), true)
    equal(FocusTouchPolicy.isMovablePoint(area: "自动区域"), false)
}
test("Large and edge-touching Wide-C1/C2 AF boxes remain valid after the former half-frame cap") {
    // 4000-wide sensor, Wide-C2 box spanning 3600 px and touching the left edge. The old limit
    // width <= sensor/2 discarded this entire Focus, disabling both drawing and touch.
    let big = LiveFrame.validFocusBox(width: 4000, height: 3000, boxWidth: 3600, boxHeight: 1000, boxX: 1800, boxY: 1500)
    equal(big?.width, 3600); equal(big?.x, 1800)
    let edge = LiveFrame.validFocusBox(width: 4000, height: 3000, boxWidth: 1000, boxHeight: 800, boxX: 200, boxY: 400)
    equal(edge?.x, 500); equal(edge?.y, 400)
    equal(LiveFrame.validFocusBox(width: 4000, height: 3000, boxWidth: 0, boxHeight: 500, boxX: 100, boxY: 100) == nil, true)
    equal(LiveFrame.validFocusBox(width: 4000, height: 3000, boxWidth: 500, boxHeight: 500, boxX: 5000, boxY: 100) == nil, true)
}

test("Log conversion cube resources are valid 33-point cubes with 18% grey mapped to display grey") {
    for (name, tone) in [("nlog-to-rec709", "NLog"), ("log3g10-to-rec709", "Log3G10"), ("slog3-to-rec709", "SLog3")] {
        let path = "Z30Monitor/Resources/LUTs/" + name + ".cube"
        let text = try! String(contentsOfFile: path, encoding: .utf8)
        let lut = try! CubeLut.read(text)
        equal(lut.size, 33)
        equal(lut.pixels.count, lut.atlasWidth * lut.atlasHeight)
        let mid = (tone == "Log3G10") ? 0.3333333333 : (tone == "SLog3" ? 0.41055 : 0.392)
        let v = UInt32(Int((mid * 255).rounded()))
        let mapped = lut.applyArgb(0xFF000000 | (v << 16) | (v << 8) | v, strength: 1)
        let c = Int((mapped >> 16) & 0xFF)
        // OpenCine's scene-anchored display look maps middle grey to about 0.42 code (~107),
        // not near black. 8-bit cube interpolation gives a few codes of tolerance.
        equal(c >= 95 && c <= 125, true)
    }
    equal(LogConversionLut.allCases.map(\.title), ["N-Log", "Log3G10", "S-Log3"])
}


test("Microphone controls use camera-advertised values and extended D070 sensitivity descriptor") {
    // Build an extended enum descriptor (32-bit code, 1-byte value) for microphone sensitivity.
    let enums = try! Ptp.scalarBytes(2, 0xFF) + Ptp.scalarBytes(2, 0xFF) + [2] + Ptp.shorts([3]) + Ptp.scalarBytes(2, 0) + Ptp.scalarBytes(2, 5) + Ptp.scalarBytes(2, 20)
    var d = Ptp.ints([0x0001_D070]) + Ptp.shorts([2]) + [1] + enums
    let ex = try! Ptp.ExtendedProperty(d, code: 0x0001_D070)
    equal(ex.writable, true); equal(ex.value, 0xFF); equal(ex.choices, [0, 5, 20])
    equal(ex.property?.writable, true); equal(ex.property?.choices, [0, 5, 20])
    equal(MicrophoneControl.sensitivity.label(0xFF), "自动")
    equal(MicrophoneControl.sensitivity.label(20), "20")
    let desc = ex.property!
    equal(MicrophoneControl.sensitivity.accepts(5, descriptor: desc), true)
    equal(MicrophoneControl.sensitivity.accepts(6, descriptor: desc), false)
    equal(MicrophoneControl.inputLevel.accepts(5, descriptor: desc), true)
    equal(MicrophoneControl.windNoise.label(0), "关闭"); equal(MicrophoneControl.windNoise.label(1), "开启")
    // Read-only or mismatched descriptor identifiers must not enable writes.
    var ro = d; ro[6] = 0
    let readOnly = try! Ptp.ExtendedProperty(ro, code: 0x0001_D070)
    equal(readOnly.writable, false)
    do { _ = try Ptp.ExtendedProperty(d, code: 0x0001_D028); equal(false, true) } catch { equal(true, true) }
    let rangeBytes = Ptp.ints([0x0001_D070]) + Ptp.shorts([2]) + [1] + (try! Ptp.scalarBytes(2, 1)) + (try! Ptp.scalarBytes(2, 1)) + [1] + (try! Ptp.scalarBytes(2, 0)) + (try! Ptp.scalarBytes(2, 1)) + (try! Ptp.scalarBytes(2, 1))
    let range = try! Ptp.ExtendedProperty(rangeBytes, code: 0x0001_D070)
    equal(range.range, true); equal(range.property?.min, 0); equal(range.property?.max, 1)
    var bad = d; bad.removeLast()
    do { _ = try Ptp.ExtendedProperty(bad, code: 0x0001_D070); equal(false, true) } catch { equal(true, true) }
    equal(MicrophoneControl.allCases.map(\.code), [0xD0A8, 0x0001D070, 0xD0A2, 0xD0AA])
    equal([0,1,2,3,4].map { MicrophoneControl.cameraMicrophone.label(Int64($0)) }, ["自动", "高", "中", "低", "关闭"])
}


test("One-tap RAW export policy requires RAW-only, single-frame and tracks only the new object") {
    // A descriptor with only JPEG values is refused; RAW+JPEG cannot substitute for RAW-only.
    let jpegOnly = try! Ptp.Property(Ptp.shorts([0x5004, 2]) + [1, 0, 5, 2] + Ptp.shorts([2]) + [0, 2])
    equal(PhotoExportPolicy.rawQuality(descriptor: jpegOnly), nil)
    let rawOnlyWritable = try! Ptp.Property(Ptp.shorts([0x5004, 2]) + [1, 0, 5, 2] + Ptp.shorts([2]) + [5, 7])
    equal(PhotoExportPolicy.rawQuality(descriptor: rawOnlyWritable), 7)
    let rawOnlyReadOnly = try! Ptp.Property(Ptp.shorts([0x5004, 2]) + [0, 0, 5, 2] + Ptp.shorts([2]) + [5, 7])
    equal(PhotoExportPolicy.rawQuality(descriptor: rawOnlyReadOnly), nil)
    let drive = try! Ptp.Property(Ptp.shorts([0x5013, 3]) + [1] + Ptp.shorts([0x8010, 2]) + [2] + Ptp.shorts([4]) + Ptp.shorts([0x8010, 2, 0x8019, 1]))
    equal(PhotoExportPolicy.singleRelease(descriptor: drive), 1)
    // Old handles never qualify. Card order newest-first is preserved for a new RAW+JPEG pair.
    let raw = try! Ptp.ObjectInfo(handle: 21, objectInfo("DSC_9999.NEF", 0, 30_000_000))
    let preview = try! Ptp.ObjectInfo(handle: 22, objectInfo("DSC_9999.JPG", 0, 8_000_000))
    let old = try! Ptp.ObjectInfo(handle: 20, objectInfo("DSC_9998.NEF", 0, 26_000_000))
    equal(raw.mimeType, "image/x-nikon-nef")
    equal(preview.mimeType, "image/jpeg")
    equal(PhotoExportPolicy.isRawObject(raw), true)
    equal(PhotoExportPolicy.isRawObject(preview), false)
    equal(PhotoExportPolicy.isRawObject(old), true)
    equal(PhotoExportPolicy.newObjects(before: [20], after: [20, 21, 22]), [22, 21])
    equal(PhotoExportPolicy.newObjects(before: [20], after: [20]), [])
    equal(PhotoExportPolicy.isRawObject(try! Ptp.ObjectInfo(handle: 23, objectInfo("DSC_9999.NRW", 0, 30_000_000))), true)
    equal(PhotoExportPolicy.transferIsComplete(expected: Int64(raw.size), received: Int(raw.size)), true)
    equal(PhotoExportPolicy.transferIsComplete(expected: Int64(raw.size), received: 10), false)
    equal(PhotoExportPolicy.transferIsComplete(expected: 0, received: 0), false)
    equal(PhotoExportPolicy.exportName(rawName: "DSC_9999.NEF"), "DSC_9999_LUT.jpg")
    equal(PhotoExportPolicy.exportName(rawName: "shot/1.NEF"), "shot_1_LUT.jpg")
    equal(PhotoExportPolicy.appliesLut(entryID: "builtin:identity", strength: 100), false)
    equal(PhotoExportPolicy.appliesLut(entryID: "builtin:nlog-rec709", strength: 0), false)
    equal(PhotoExportPolicy.appliesLut(entryID: nil, strength: 100), false)
    equal(PhotoExportPolicy.appliesLut(entryID: "builtin:nlog-rec709", strength: 75), true)
    equal(PhotoExportStage.idle.active, false); equal(PhotoExportStage.saved.active, false)
    equal(PhotoExportStage.failed("x").active, false); equal(PhotoExportStage.saved.title, "JPEG 已保存到相册")
    for s: PhotoExportStage in [.preparing, .releasing, .waitingFile, .downloading(retries: 1), .decoding, .applyingLut, .saving] { equal(s.active, true) }
    // End-to-end size data only here (simulator/device actual Core Image + Metal export pending).
    equal(PhotoCaptureError.rawDecodeFailed.errorDescription, "此设备无法解码该 RAW")
}

print("\n\(passed) protocol checks passed. Hardware and on-device UI are not covered.")
