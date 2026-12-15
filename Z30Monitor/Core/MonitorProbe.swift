import Foundation

/// One opportunistic read on the existing USB worker. Exposure gets a shorter refresh interval.
/// Ported from the Java `MonitorProbe`: event-driven dirty set first, then alternating exposure/other
/// sweeps, and the cadence relaxes to 650 ms once the initial full sweep has completed.
public final class MonitorProbe {
    static let spacingMs: Int64 = 140
    static let eventSpacingMs: Int64 = 80
    static let steadySpacingMs: Int64 = 650

    static let exposure: [CameraReadout] = [.shutter, .aperture, .iso, .ev, .whiteBalance, .picture]
    static let other: [CameraReadout] = [
        .program, .battery, .release, .focus, .afArea, .quality,
        .crop, .size, .metering, .videoFormat, .adl, .vr, .remaining, .autoIso, .silent, .card
    ]

    private let camera: NikonCamera
    private var rejected = Set<UInt16>()
    private var initialized = Set<UInt16>()
    private var dirty = [UInt16]()
    private var nextRead: Int64 = 0
    private var exposureIndex = 0
    private var otherIndex = 0
    private var exposureTurn = true
    private var lastMovie = false
    private var lastIncludeHud = true

    public init(_ camera: NikonCamera) { self.camera = camera }

    public func onPropertyChanged(_ code: UInt16) {
        if code == 0 || rejected.contains(code) { return }
        if camera.properties.contains(code) { dirty.append(code) }
        if code == 0x500D && isAvailable(CameraReadout.exactPhotoShutter) { dirty.append(CameraReadout.exactPhotoShutter) }
        if nextRead > MonitorProbe.eventSpacingMs { nextRead = 0 }
    }

    public func resetSweep() {
        initialized.removeAll()
        nextRead = 0
    }

    /// Called when the body switches between photo and movie mode: property availability depends
    /// on the mode (e.g. stills properties are rejected in movie mode), so codes rejected in the
    /// previous mode must be tried again.
    public func resetAfterModeChange() {
        rejected.removeAll()
        initialized.removeAll()
        dirty.removeAll()
        nextRead = 0
    }

    /// One opportunistic read. Returns true when a GET_PROP was actually sent (counted against the
    /// caller's per-frame control budget), false when nothing was due.
    @discardableResult
    public func step(now: Int64, movie: Bool, includeHud: Bool = true, _ publish: (CameraReadout, String) -> Void) throws -> Bool {
        if movie != lastMovie || (includeHud && !lastIncludeHud) {
            lastMovie = movie
            lastIncludeHud = includeHud
            initialized.removeAll()
            nextRead = 0
        } else {
            lastIncludeHud = includeHud
        }
        if now < nextRead || !camera.supports(Ptp.GET_PROP) { return false }
        var field = nextDirty(movie: movie, includeHud: includeHud)
        let fromEvent = field != nil
        if field == nil {
            let fast = exposureTurn
            exposureTurn = !exposureTurn
            if !fast && !includeHud {
                nextRead = now + (isSweepComplete(movie: movie, includeHud: false) ? MonitorProbe.steadySpacingMs : MonitorProbe.spacingMs)
                return false
            }
            field = nextSupported(movie: movie, fast: fast)
            if field == nil && includeHud { field = nextSupported(movie: movie, fast: !fast) }
            if field == nil { return false }
        }
        let code = readCode(field!, movie: movie)
        let response = try camera.session.call(Ptp.GET_PROP, [UInt32(code)])
        if response.code == Ptp.BUSY || response.code == 0xA004 {
            if fromEvent { dirty.append(code) }
            nextRead = now + MonitorProbe.spacingMs
            return true
        }
        if response.code == 0x2005 || response.code == 0x200A || response.code == 0x201D { rejected.insert(code) }
        initialized.insert(code)
        let sweepComplete = !fromEvent && isSweepComplete(movie: movie, includeHud: includeHud)
        nextRead = now + (fromEvent ? MonitorProbe.eventSpacingMs : sweepComplete ? MonitorProbe.steadySpacingMs : MonitorProbe.spacingMs)
        publish(field!, response.code == Ptp.OK ? field!.decodeProperty(code, movie: movie, response.data) : CameraReadout.unavailable)
        return true
    }

    private func nextDirty(movie: Bool, includeHud: Bool) -> CameraReadout? {
        while !dirty.isEmpty {
            let code = dirty.removeFirst()
            for field in MonitorProbe.exposure where readCode(field, movie: movie) == code { return field }
            if includeHud {
                for field in MonitorProbe.other where readCode(field, movie: movie) == code { return field }
            }
        }
        return nil
    }

    private func isSweepComplete(movie: Bool, includeHud: Bool) -> Bool {
        for field in MonitorProbe.exposure {
            let code = readCode(field, movie: movie)
            if code != 0 && !initialized.contains(code) { return false }
        }
        if includeHud {
            for field in MonitorProbe.other {
                let code = readCode(field, movie: movie)
                if code != 0 && !initialized.contains(code) { return false }
            }
        }
        return true
    }

    private func nextSupported(movie: Bool, fast: Bool) -> CameraReadout? {
        let fields = fast ? MonitorProbe.exposure : MonitorProbe.other
        for _ in 0..<fields.count {
            let index = fast ? exposureIndex : otherIndex
            if fast { exposureIndex += 1 } else { otherIndex += 1 }
            let field = fields[index % fields.count]
            if readCode(field, movie: movie) != 0 { return field }
        }
        return nil
    }

    private func readCode(_ field: CameraReadout, movie: Bool) -> UInt16 {
        // Exact photo shutter (0xD100) is optional: only use it when the body advertises it.
        let exact = CameraReadout.exactPhotoShutter
        if field == .shutter && !movie && camera.properties.contains(exact) && isAvailable(exact) { return exact }
        let code = field.code(movie: movie)
        return isAvailable(code) ? code : 0
    }

    /// Nikon movie / video-mode properties that Z bodies accept over GET_PROP even when
    /// GetDeviceInfo + GetVendorPropCodes never list them (movie shutter 0xD1A8, aperture
    /// 0xD1A9, ISO 0xD1AA, exposure bias 0xD1AB, movie focus 0xD1FA, AF area 0xD1F8, WB 0xD23A,
    /// D-Lighting 0xD23B, picture control 0xD237, image area 0xD20F, VR 0xD1F9, auto ISO 0xD0AD,
    /// file type 0xD0AF). They are probed anyway; a refused read lands
    /// in `rejected` once and is skipped afterwards.
    static let movieVendorCodes: Set<UInt16> = [
        0xD0AD, 0xD0AF, 0xD1A8, 0xD1A9, 0xD1AA, 0xD1AB, 0xD1F8, 0xD1F9, 0xD1FA,
        0xD20F, 0xD237, 0xD23A, 0xD23B
    ]

    private func isAvailable(_ code: UInt16) -> Bool {
        code != 0 && !rejected.contains(code)
            && (camera.properties.contains(code) || MonitorProbe.movieVendorCodes.contains(code))
    }
}
