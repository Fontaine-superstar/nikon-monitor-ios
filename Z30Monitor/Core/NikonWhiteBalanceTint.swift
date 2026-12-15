import Foundation

/// Nikon white-balance fine-tune ("tint") grid and wire encoding.
///
/// Reused from OpenCineNikon `WhiteBalanceTint` (erik-sutton95/OpenCine, the Nikon SDK behind
/// OpenZCine). Axes follow Nikon's fine-tune grid: **x = amber (+) ↔ blue (−)**, **y = green
/// (+) ↔ magenta (−)**. The camera exposes a 13×13 grid of positions (cell index −6…+6 per
/// axis): one A–B step is 0.5 units (about 5 mired) and one G–M step is 0.25 units, so the
/// body's whole range is B3…A3 by M1.5…G1.5.
///
/// Wire encoding (`WbTune*` / `MovieWbTune*`, UINT16): a grid coordinate `row·100 + column·2`
/// with rows running top (G) → bottom (M) and columns left (B) → right (A); neutral centre =
/// **612**. The advertised 0–1224 range is sparse: only the 169 grid points are valid values
/// (Nikon MTP spec, "White Balance Fine Tuning Coordinates"). The earlier local guess
/// (`col + 13·row`, 0…168, 1 byte) did not match what Z bodies accept.
public enum WhiteBalanceTint {
    /// Grid cell index range on each axis (13 positions per side).
    public static let cellRange: ClosedRange<Int> = -6...6
    /// Operator units per grid cell on the amber↔blue axis.
    public static let amberBlueUnitsPerCell = 0.5
    /// Operator units per grid cell on the green↔magenta axis.
    public static let greenMagentaUnitsPerCell = 0.25
    /// Wire value for the neutral centre cell (row 6, column 6).
    public static let neutralPropertyValue: UInt16 = 612

    /// Encodes a grid position to the wire value (clamping both cells to ``cellRange``).
    public static func propertyValue(amberBlueCell: Int, greenMagentaCell: Int) -> UInt16 {
        let column = 6 + clamp(amberBlueCell)
        let row = 6 - clamp(greenMagentaCell)
        return UInt16(row * 100 + column * 2)
    }

    /// Decodes a wire value back to grid cells; nil for values off the 169-point grid.
    public static func cells(fromPropertyValue value: UInt16) -> (amberBlue: Int, greenMagenta: Int)? {
        let row = Int(value) / 100
        let columnValue = Int(value) % 100
        guard (0...12).contains(row), columnValue % 2 == 0 else { return nil }
        let column = columnValue / 2
        guard (0...12).contains(column) else { return nil }
        return (amberBlue: column - 6, greenMagenta: 6 - row)
    }

    /// Decodes a scalar property read (`Int64`) into grid cells; nil when out of UInt16 range or
    /// not a valid grid coordinate.
    public static func cells(fromRawValue value: Int64) -> (amberBlue: Int, greenMagenta: Int)? {
        guard value >= 0, value <= Int64(UInt16.max) else { return nil }
        return cells(fromPropertyValue: UInt16(value))
    }

    /// Operator-facing readout in the body's own units: "A1.5 · G0.75", or "Neutral".
    public static func label(amberBlueCell: Int, greenMagentaCell: Int) -> String {
        let ab = clamp(amberBlueCell)
        let gm = clamp(greenMagentaCell)
        var parts: [String] = []
        if ab != 0 {
            parts.append((ab > 0 ? "A" : "B") + trimmed(Double(abs(ab)) * amberBlueUnitsPerCell))
        }
        if gm != 0 {
            parts.append((gm > 0 ? "G" : "M") + trimmed(Double(abs(gm)) * greenMagentaUnitsPerCell))
        }
        return parts.isEmpty ? "Neutral" : parts.joined(separator: " · ")
    }

    /// Operator readout for one wire value; nil when the value is not on the grid.
    public static func label(forPropertyValue value: Int) -> String? {
        guard value >= 0, value <= Int(UInt16.max),
              let cells = cells(fromPropertyValue: UInt16(value)) else { return nil }
        return label(amberBlueCell: cells.amberBlue, greenMagentaCell: cells.greenMagenta)
    }

    /// Single-axis readout for the slider rows: "A1.5" / "B3", "G0.75" / "M1.5", "0".
    public static func axisLabel(cell: Int, amberBlue: Bool) -> String {
        let c = clamp(cell)
        if c == 0 { return "0" }
        let units = Double(abs(c)) * (amberBlue ? amberBlueUnitsPerCell : greenMagentaUnitsPerCell)
        let prefix: String
        if amberBlue { prefix = c > 0 ? "A" : "B" } else { prefix = c > 0 ? "G" : "M" }
        return prefix + trimmed(units)
    }

    /// Whether a property descriptor's value domain intersects the 169-point grid: an enum must
    /// list at least one valid grid value, a range must contain at least one grid value on its
    /// step grid (matching OpenCine's Android descriptor filter).
    public static func descriptorCoversGrid(
        range: Bool, min: Int64, max: Int64, step: Int64, choices: [Int64]
    ) -> Bool {
        if !choices.isEmpty {
            return choices.contains { cells(fromRawValue: $0) != nil }
        }
        guard range, min <= max else { return false }
        if step <= 0 {
            for gm in cellRange {
                for ab in cellRange {
                    let value = Int64(propertyValue(amberBlueCell: ab, greenMagentaCell: gm))
                    if value >= min && value <= max { return true }
                }
            }
            return false
        }
        for gm in cellRange {
            for ab in cellRange {
                let value = Int64(propertyValue(amberBlueCell: ab, greenMagentaCell: gm))
                if value >= min && value <= max && (value - min).isMultiple(of: step) {
                    return true
                }
            }
        }
        return false
    }

    private static func trimmed(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    private static func clamp(_ value: Int) -> Int {
        min(max(value, cellRange.lowerBound), cellRange.upperBound)
    }
}
