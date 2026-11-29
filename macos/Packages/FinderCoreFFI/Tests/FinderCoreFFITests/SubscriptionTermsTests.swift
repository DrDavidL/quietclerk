import XCTest
@testable import FinderCoreFFI

final class SubscriptionTermsTests: XCTestCase {
    func testDurationsAndPricePeriods() {
        XCTAssertEqual(SubscriptionTerms.duration(1, .year), "1 year")
        XCTAssertEqual(SubscriptionTerms.duration(2, .week), "2 weeks")
        XCTAssertEqual(SubscriptionTerms.duration(1, .day), "1 day")
        XCTAssertEqual(SubscriptionTerms.duration(6, .month), "6 months")
        XCTAssertEqual(SubscriptionTerms.priceLine(price: "$19.99", value: 1, unit: .year), "$19.99 / year")
        XCTAssertEqual(SubscriptionTerms.priceLine(price: "$2.99", value: 1, unit: .month), "$2.99 / month")
        XCTAssertEqual(SubscriptionTerms.priceLine(price: "$9.99", value: 3, unit: .month), "$9.99 / 3 months")
    }

    func testFreeTrialWording() {
        XCTAssertEqual(
            SubscriptionTerms.offerLine(
                mode: .freeTrial, offerPrice: "$0.00", offerValue: 2, offerUnit: .week, periodCount: 1,
                regularPrice: "$19.99", regularValue: 1, regularUnit: .year),
            "2 weeks free, then $19.99 / year")
        XCTAssertEqual(
            SubscriptionTerms.offerLine(
                mode: .freeTrial, offerPrice: "$0.00", offerValue: 1, offerUnit: .month, periodCount: 1,
                regularPrice: "$2.99", regularValue: 1, regularUnit: .month),
            "1 month free, then $2.99 / month")
    }

    func testPaidOffersStateTheChargeAndTiming() {
        XCTAssertEqual(
            SubscriptionTerms.offerLine(
                mode: .payAsYouGo, offerPrice: "$0.99", offerValue: 1, offerUnit: .month, periodCount: 3,
                regularPrice: "$2.99", regularValue: 1, regularUnit: .month),
            "$0.99 / month for 3 months, then $2.99 / month")
        XCTAssertEqual(
            SubscriptionTerms.offerLine(
                mode: .payUpFront, offerPrice: "$4.99", offerValue: 3, offerUnit: .month, periodCount: 1,
                regularPrice: "$19.99", regularValue: 1, regularUnit: .year),
            "$4.99 for 3 months, then $19.99 / year")
        // A paid offer never says "free".
        for mode in [SubscriptionTerms.OfferMode.payAsYouGo, .payUpFront] {
            let line = SubscriptionTerms.offerLine(
                mode: mode, offerPrice: "$0.99", offerValue: 1, offerUnit: .week, periodCount: 2,
                regularPrice: "$19.99", regularValue: 1, regularUnit: .year)
            XCTAssertFalse(line.contains("free"), line)
        }
    }
}
