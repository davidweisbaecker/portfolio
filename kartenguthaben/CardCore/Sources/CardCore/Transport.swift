import Foundation

/// The answer to one ISO 7816-4 command: payload plus the two status bytes.
public struct APDUResponse: Equatable, Sendable {
    public var data: Bytes
    public var sw1: UInt8
    public var sw2: UInt8

    public init(data: Bytes = [], sw1: UInt8, sw2: UInt8) {
        self.data = data
        self.sw1 = sw1
        self.sw2 = sw2
    }
}

/// Something that can exchange APDUs with a card.
///
/// The app implements this on top of CoreNFC; the tests implement it with a simulated card.
/// Errors thrown here mean the link itself failed (card removed, session ended) and abort
/// whatever is running. Refusals by the card arrive as status bytes instead.
public protocol CardTransport {
    func transceive(_ apdu: Bytes) async throws -> APDUResponse
}
