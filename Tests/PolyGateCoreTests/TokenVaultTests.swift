import XCTest
@testable import PolyGateCore
import PolyGateDomain

final class TokenVaultTests: XCTestCase {
    func testGeneratedTokenIsNeverEmptyForNonPositiveByteCount() {
        let zeroBytes = TokenVault.generateToken(byteCount: 0)
        let negativeBytes = TokenVault.generateToken(byteCount: -8)
        XCTAssertEqual(zeroBytes.count, 2, "1 字节 base64url 无填充应为 2 个字符")
        XCTAssertEqual(negativeBytes.count, 2)
        XCTAssertNotEqual(zeroBytes, negativeBytes)
        XCTAssertFalse(TokenVault.generateToken().isEmpty)
    }

    func testMintResolveAndRevokeLifecycle() async {
        let vault = TokenVault(shortLivedTTL: 60)
        let token = await vault.mintShortLived(invocationID: "inv-1", agentID: "agent-1", path: ["agent-1"])
        XCTAssertFalse(token.isEmpty)
        let context = await vault.resolveToken(token)
        XCTAssertEqual(context?.parentInvocationID, "inv-1")
        XCTAssertEqual(context?.path, ["agent-1"])

        await vault.revoke(invocationID: "inv-1")
        let afterRevoke = await vault.resolveToken(token)
        XCTAssertNil(afterRevoke, "终态吊销后 token 必须立即失效")
        let emptyResolved = await vault.resolveToken("")
        XCTAssertNil(emptyResolved)
    }
}
