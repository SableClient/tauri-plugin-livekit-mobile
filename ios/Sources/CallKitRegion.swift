enum CallKitRegion {
    static func isAllowed(deviceRegion: String?, storefrontCountry: String?) -> Bool {
        deviceRegion?.uppercased() != "CN" && storefrontCountry?.uppercased() != "CHN"
    }
}
