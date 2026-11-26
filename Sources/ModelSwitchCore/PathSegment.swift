import Foundation

/// Percent-encodes a whole model id as ONE URL path segment. `/` is NOT allowed
/// unescaped here even though it is in `urlPathAllowed`; oMLX and LM Studio
/// route ids (`publisher/name`) would otherwise read as two segments.
public enum PathSegment {
    public static func encode(_ id: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }
}
