extension KeyedDecodingContainer {
    /// The value at `key`, or nil where it is absent or not a `T`.
    func valueIfReadable<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}
