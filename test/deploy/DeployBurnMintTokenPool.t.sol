// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {DeployBurnMintTokenPool} from "../../script/deploy/DeployBurnMintTokenPool.s.sol";
import {BaseForkTest} from "../BaseForkTest.t.sol";

/// @notice Fork tests for script/deploy/DeployBurnMintTokenPool.s.sol: the pool must be wired
/// to the fixture token, report the expected type and version, and hold mint/burn roles.
contract DeployBurnMintTokenPoolForkTest is BaseForkTest {
    CrossChainToken internal token;
    BurnMintTokenPool internal pool;

    function setUp() public override {
        super.setUp();
        (address tokenAddress, address poolAddress) = deployTokenAndPoolFixture();
        token = CrossChainToken(tokenAddress);
        pool = BurnMintTokenPool(poolAddress);
    }

    function test_DeployBurnMintTokenPool_TypeAndVersion() public view {
        assertEq(pool.typeAndVersion(), "BurnMintTokenPool 2.0.0", "unexpected typeAndVersion");
    }

    function test_DeployBurnMintTokenPool_WiredToFixture() public view {
        assertEq(address(pool.getToken()), address(token), "pool not wired to fixture token");
        assertEq(pool.getTokenDecimals(), token.decimals(), "pool decimals mismatch");
        (address router,,) = pool.getDynamicConfig();
        assertEq(router, networkConfig.router, "pool router mismatch");
        assertEq(pool.getRmnProxy(), networkConfig.rmnProxy, "pool RMN proxy mismatch");
        assertEq(pool.owner(), DEFAULT_SENDER, "pool owner is not the deployer");
    }

    function test_DeployBurnMintTokenPool_HasMintAndBurnRoles() public view {
        assertTrue(token.hasRole(token.MINTER_ROLE(), address(pool)), "pool missing MINTER_ROLE");
        assertTrue(token.hasRole(token.BURNER_ROLE(), address(pool)), "pool missing BURNER_ROLE");
    }

    /// @dev A deployer that cannot grant (the token's burn-mint admin is a Safe or timelock) still gets
    ///      its pool, and the grant is not sent: a reverting call under broadcast fails the whole run.
    function test_DeployBurnMintTokenPool_DeployerWithoutBurnMintAdmin_DeploysWithoutGrant() public {
        address broadcaster = _scriptBroadcaster();
        bytes32 burnMintAdmin = token.BURN_MINT_ADMIN_ROLE();
        vm.prank(broadcaster);
        token.renounceRole(burnMintAdmin, broadcaster);

        uint256 nonceBefore = vm.getNonce(broadcaster);
        new DeployBurnMintTokenPool().run();
        address secondPool = vm.computeCreateAddress(broadcaster, nonceBefore);

        assertGt(secondPool.code.length, 0, "pool not deployed");
        assertEq(vm.getNonce(broadcaster), nonceBefore + 1, "a grant transaction was sent");
        assertFalse(token.hasRole(token.MINTER_ROLE(), secondPool), "pool got MINTER_ROLE");
        assertFalse(token.hasRole(token.BURNER_ROLE(), secondPool), "pool got BURNER_ROLE");
    }

    function test_DeployBurnMintTokenPool_GrantThatGrantsNothing_IsNotSent() public {
        vm.mockCall(address(token), abi.encodeWithSelector(CrossChainToken.grantMintAndBurnRoles.selector), "");

        vm.expectCall(address(token), abi.encodeWithSelector(CrossChainToken.grantMintAndBurnRoles.selector), 1);
        new DeployBurnMintTokenPool().run();
    }
}
