import SwiftUI

@main
struct DemoApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @State private var eligibilityResult = "idle"
    @State private var discountStatus = "idle"

    var body: some View {
        VStack(spacing: 16) {
            Button("Check Eligibility") {
                let under = EligibilityRules.isEligible(17) ? "allowed" : "denied"
                let exact = EligibilityRules.isEligible(18) ? "allowed" : "denied"
                eligibilityResult = "\(under)/\(exact)"
            }
            .accessibilityIdentifier("check-eligibility")

            Text(eligibilityResult)
                .accessibilityIdentifier("eligibility-result")

            Button("Check Discount") {
                _ = EligibilityRules.hasDiscount(5000)
                discountStatus = "checked"
            }
            .accessibilityIdentifier("check-discount")

            Text(discountStatus)
                .accessibilityIdentifier("discount-status")
        }
        .padding()
    }
}
