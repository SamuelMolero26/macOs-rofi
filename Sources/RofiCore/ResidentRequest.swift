/// One `-show` handed to the resident server (ADR 0003): what makes the run
/// the client's own, apart from its stdio, which travels beside it as file
/// descriptors. On the wire: a 4-byte big-endian length, then NUL-terminated
/// identity, directory, argc, argv and environment entries. None of them can
/// hold a NUL, as each is a C string in the client.
public struct ResidentRequest: Equatable, Sendable {
    /// The client executable's resolved path and modification time, so a
    /// server from another build can refuse the request.
    public var identity: [UInt8]
    public var directory: [UInt8]
    /// Raw argument bytes, argv[0] included.
    public var argv: [[UInt8]]
    /// `NAME=value` entries.
    public var environment: [[UInt8]]

    public init(identity: [UInt8], directory: [UInt8], argv: [[UInt8]], environment: [[UInt8]]) {
        self.identity = identity
        self.directory = directory
        self.argv = argv
        self.environment = environment
    }

    /// Nil for a malformed payload.
    public init?(payload: [UInt8]) {
        var fields = payload.split(separator: 0, omittingEmptySubsequences: false).map(Array.init)
        guard fields.popLast() == [], fields.count >= 3,
            let argc = Int(String(decoding: fields[2], as: UTF8.self)), argc >= 0, fields.count >= 3 + argc
        else { return nil }
        self.init(
            identity: fields[0], directory: fields[1], argv: Array(fields[3..<3 + argc]),
            environment: Array(fields[(3 + argc)...]))
    }

    public var payload: [UInt8] {
        ([identity, directory, Array(String(argv.count).utf8)] + argv + environment).flatMap { $0 + [0] }
    }
}
