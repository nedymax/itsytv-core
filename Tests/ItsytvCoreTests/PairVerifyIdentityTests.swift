import XCTest
import CryptoKit
@testable import ItsytvCore

/// Plays the Apple TV's side of pair-verify M2 so the identity checks can be
/// exercised end to end.
final class PairVerifyIdentityTests: XCTestCase {

    private struct FakeAppleTV {
        let id: String
        let signingKey = Curve25519.Signing.PrivateKey()

        /// What a client that paired with this Apple TV would have stored.
        func pairedCredentials() -> HAPCredentials {
            let clientKey = Curve25519.Signing.PrivateKey()
            return HAPCredentials(
                clientLTSK: clientKey.rawRepresentation,
                clientLTPK: clientKey.publicKey.rawRepresentation,
                clientID: "client-of-\(id)",
                serverLTPK: signingKey.publicKey.rawRepresentation,
                serverID: id
            )
        }

        /// Build M2 in reply to the client's M1, claiming to be `claimedID`.
        func m2(replyingTo m1: CompanionFrame, claimingToBe claimedID: String? = nil) throws -> CompanionFrame {
            let opack = try OPACK.unpack(m1.payload)
            let pd = try XCTUnwrap(opack["_pd"]?.dataValue)
            let clientEphemeral = try XCTUnwrap(TLV8.find(.publicKey, in: TLV8.decode(pd)))

            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let ephemeralPublic = ephemeral.publicKey.rawRepresentation
            let shared = try ephemeral.sharedSecretFromKeyAgreement(
                with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientEphemeral)
            )
            let sessionKey = CryptoHelpers.hkdfFromShared(
                shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info"
            )

            let idData = Data((claimedID ?? id).utf8)
            let signature = try signingKey.signature(for: ephemeralPublic + idData + clientEphemeral)
            let inner = TLV8.encode([(.identifier, idData), (.signature, Data(signature))])
            let sealed = try ChaChaPoly.seal(
                inner, using: SymmetricKey(data: sessionKey), nonce: CryptoHelpers.padNonce("PV-Msg02")
            )

            let tlv = TLV8.encode([
                (.seqNo, Data([0x02])),
                (.publicKey, ephemeralPublic),
                (.encryptedData, Data(sealed.ciphertext) + Data(sealed.tag)),
            ])
            return CompanionFrame(type: .pairVerifyNext, payload: OPACK.pack(.dictionary([("_pd", .data(tlv))])))
        }
    }

    func testKnownAppleTVVerifies() throws {
        let tv = FakeAppleTV(id: "living-room")
        let credentials = tv.pairedCredentials()
        let verify = PairVerify(credentials: credentials)

        let m3 = try verify.processAndProve(m2Frame: tv.m2(replyingTo: verify.startVerify()))

        XCTAssertEqual(m3.type, .pairVerifyNext)
        XCTAssertEqual(verify.matchedCredentials?.serverID, "living-room")
        XCTAssertNotNil(verify.deriveTransportKeys())
    }

    func testUnknownAppleTVIsAnIdentityMismatch() throws {
        let known = FakeAppleTV(id: "living-room")
        let stranger = FakeAppleTV(id: "someone-else")
        let verify = PairVerify(credentials: known.pairedCredentials())

        XCTAssertThrowsError(try verify.processAndProve(m2Frame: stranger.m2(replyingTo: verify.startVerify()))) { error in
            guard case PairVerify.Error.identityMismatch = error else {
                return XCTFail("Expected identityMismatch, got \(error)")
            }
        }
        XCTAssertNil(verify.matchedCredentials)
    }

    /// Identifiers are not secret. Claiming a paired Apple TV's identifier
    /// without its long-term key must fail on the signature.
    func testSpoofedIdentifierFailsSignatureCheck() throws {
        let known = FakeAppleTV(id: "living-room")
        let impostor = FakeAppleTV(id: "impostor")
        let verify = PairVerify(credentials: known.pairedCredentials())

        let m2 = try impostor.m2(replyingTo: verify.startVerify(), claimingToBe: "living-room")
        XCTAssertThrowsError(try verify.processAndProve(m2Frame: m2)) { error in
            guard case PairVerify.Error.verificationFailed = error else {
                return XCTFail("Expected verificationFailed, got \(error)")
            }
        }
        XCTAssertNil(verify.matchedCredentials)
    }

    // MARK: - Recognising a renamed Apple TV among several stored pairings

    func testCandidateMatchingTheServerIsSelected() throws {
        let bedroom = FakeAppleTV(id: "bedroom")
        let livingRoom = FakeAppleTV(id: "living-room")
        let candidates = [bedroom.pairedCredentials(), livingRoom.pairedCredentials()]
        let verify = PairVerify(candidates: candidates)

        _ = try verify.processAndProve(m2Frame: livingRoom.m2(replyingTo: verify.startVerify()))

        XCTAssertEqual(verify.matchedCredentials?.serverID, "living-room")
        XCTAssertEqual(verify.matchedCredentials?.clientID, "client-of-living-room")
    }

    func testNoCandidateMatchesANewAppleTV() throws {
        let bedroom = FakeAppleTV(id: "bedroom")
        let brandNew = FakeAppleTV(id: "brand-new")
        let verify = PairVerify(candidates: [bedroom.pairedCredentials()])

        XCTAssertThrowsError(try verify.processAndProve(m2Frame: brandNew.m2(replyingTo: verify.startVerify())))
        XCTAssertNil(verify.matchedCredentials)
    }

    func testCandidateIsNotAdoptedOnASpoofedIdentifier() throws {
        let bedroom = FakeAppleTV(id: "bedroom")
        let impostor = FakeAppleTV(id: "impostor")
        let verify = PairVerify(candidates: [bedroom.pairedCredentials()])

        let m2 = try impostor.m2(replyingTo: verify.startVerify(), claimingToBe: "bedroom")
        XCTAssertThrowsError(try verify.processAndProve(m2Frame: m2))
        XCTAssertNil(verify.matchedCredentials)
    }
}
