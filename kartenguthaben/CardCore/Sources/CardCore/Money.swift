import Foundation

/// An amount of money kept in the card's own unit, so nothing is lost to rounding.
/// InterCard purses count in 1/1000 EUR (`unitsPerEuro` 1000), others in cents (100).
public struct Money: Codable, Sendable, Hashable {
    public var units: Int
    public var unitsPerEuro: Int

    public init(units: Int, unitsPerEuro: Int) {
        precondition(unitsPerEuro > 0, "unitsPerEuro must be positive")
        self.units = units
        self.unitsPerEuro = unitsPerEuro
    }

    public init(cents: Int) {
        self.init(units: cents, unitsPerEuro: 100)
    }

    /// Whole cents, rounded half away from zero.
    public var cents: Int {
        let scaled = abs(units) * 100
        let rounded = (scaled + unitsPerEuro / 2) / unitsPerEuro
        return units < 0 ? -rounded : rounded
    }

    public var euros: Decimal {
        Decimal(units) / Decimal(unitsPerEuro)
    }

    /// German notation that does not depend on the device locale, e.g. `12,34 €` or `−0,50 €`.
    public var formatted: String {
        let cents = self.cents
        let magnitude = abs(cents)
        let fraction = magnitude % 100
        let sign = cents < 0 ? "−" : ""
        return "\(sign)\(magnitude / 100),\(fraction < 10 ? "0" : "")\(fraction) €"
    }

    /// Reads what a person types for an amount: `12,34`, `12.34`, `12`, `12,3 €`.
    /// Returns cents, or nil if the text is not a non-negative amount with at most two decimals.
    public static func parseCents(_ text: String) -> Int? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasSuffix("€") { cleaned.removeLast() }
        if cleaned.uppercased().hasSuffix("EUR") { cleaned.removeLast(3) }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let isDigits: (Substring) -> Bool = { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
        guard isDigits(parts[0]), parts[0].count <= 6, let whole = Int(parts[0]) else { return nil }
        var fraction = 0
        if parts.count == 2 {
            guard isDigits(parts[1]), parts[1].count <= 2, let digits = Int(parts[1]) else { return nil }
            fraction = parts[1].count == 1 ? digits * 10 : digits
        }
        return whole * 100 + fraction
    }
}
