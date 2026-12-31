enum CallKitRegion {
    /// Matches the notification extension: an unknown region or storefront is allowed.
    static func isAllowed(deviceRegion: String?, storefrontCountry: String?) -> Bool {
        deviceRegion?.uppercased() != "CN" && storefrontCountry?.uppercased() != "CHN"
    }
}
