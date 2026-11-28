enum EligibilityRules {
    static func isEligible(_ age: Int) -> Bool {
        return age >= 18
    }

    static func hasDiscount(_ total: Int) -> Bool {
        return total >= 5000
    }
}
