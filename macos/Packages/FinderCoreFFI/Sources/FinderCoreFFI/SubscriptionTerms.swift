import Foundation

/// The wording the paywall uses for prices and introductory offers, built from plain values so it
/// can be tested without StoreKit. The paywall maps StoreKit's offer types onto these.
public enum SubscriptionTerms {
    public enum Unit: Sendable {
        case day, week, month, year
    }

    public enum OfferMode: Sendable {
        /// Free for the offer's duration.
        case freeTrial
        /// A reduced price every period, for a number of periods.
        case payAsYouGo
        /// One reduced payment covering the offer's whole duration.
        case payUpFront
    }

    /// "1 year", "2 weeks", "3 months".
    public static func duration(_ value: Int, _ unit: Unit) -> String {
        let name: String
        switch unit {
        case .day: name = "day"
        case .week: name = "week"
        case .month: name = "month"
        case .year: name = "year"
        }
        return "\(value) \(name)\(value == 1 ? "" : "s")"
    }

    /// The period a price applies to: "year" for one year, "3 months" otherwise.
    static func per(_ value: Int, _ unit: Unit) -> String {
        value == 1 ? String(duration(1, unit).dropFirst(2)) : duration(value, unit)
    }

    /// "$19.99 / year", "$9.99 / 3 months".
    public static func priceLine(price: String, value: Int, unit: Unit) -> String {
        "\(price) / \(per(value, unit))"
    }

    /// The introductory offer followed by the regular price, e.g. "2 weeks free, then $19.99 / year",
    /// "$0.99 / month for 3 months, then $2.99 / month" or "$4.99 for 3 months, then $19.99 / year".
    public static func offerLine(
        mode: OfferMode, offerPrice: String, offerValue: Int, offerUnit: Unit, periodCount: Int,
        regularPrice: String, regularValue: Int, regularUnit: Unit
    ) -> String {
        let count = max(periodCount, 1)
        let total = duration(offerValue * count, offerUnit)
        let then = "then \(priceLine(price: regularPrice, value: regularValue, unit: regularUnit))"
        switch mode {
        case .freeTrial:
            return "\(total) free, \(then)"
        case .payAsYouGo:
            return "\(priceLine(price: offerPrice, value: offerValue, unit: offerUnit)) for \(total), \(then)"
        case .payUpFront:
            return "\(offerPrice) for \(total), \(then)"
        }
    }
}
