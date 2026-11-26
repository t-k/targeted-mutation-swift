public func eligible(_ age: Int) -> Bool {
    return age >= 18
}

public func priority(_ score: Int) -> Bool {
    return score > 50
}

public func recordedButNotAsserted(_ stock: Int) -> Bool {
    return stock >= 5
}

public func unused(_ position: Int) -> Bool {
    return position >= 3
}
