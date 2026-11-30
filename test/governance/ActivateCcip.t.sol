// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {TokenPool} from "@chainlink/contracts-ccip/contracts/pools/TokenPool.sol";
import {TokenAdminRegistry} from "@chainlink/contracts-ccip/contracts/tokenAdminRegistry/TokenAdminRegistry.sol";
import {
    RegistryModuleOwnerCustom
} from "@chainlink/contracts-ccip/contracts/tokenAdminRegistry/RegistryModuleOwnerCustom.sol";
import {IBurnMintERC20} from "@chainlink/contracts-ccip/contracts/interfaces/IBurnMintERC20.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {ActivateCcip} from "../../script/governance/ActivateCcip.s.sol";

address constant TOKEN = 0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0;
address constant TOKEN_DEPLOYER = 0x8E074360EBe367558EB5363eabE601eB396Ac450;
address constant GOV_SAFE = 0xf9c14a3e10a5F31Ad21a64937c32a501C397247B;
address constant GOV_TIMELOCK = 0xD472d7Fa39fD67Aff3fd41946fFcE0566D9457a4;
address constant ADMIN_SAFE = 0x4a57B034319F80bc378d4B4D74c9E8E3bD2BCaa8;
address constant ADMIN_TIMELOCK = 0x4d8b261eB2dC1AB8A1b08488eA466CBA95A1dFeC;
address constant TAR = 0xb22764f98dD05c789929716D677382Df22C05Cb6;
address constant ROUTER = 0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D;

uint64 constant BASE_SELECTOR = 15971525489660198786;
uint64 constant BSC_SELECTOR = 11344663589394136015;
uint64 constant ARB_SELECTOR = 4949039107694359620;
address constant BASE_POOL = 0xeeAea0abE934E6f660A5a0B91B4cd9e509842f12;
address constant BSC_POOL = 0x6B65b23A7AD61F03DFE8286F7F9DDBbb42C78972;
uint128 constant CAPACITY = 2_000_000e18;
uint128 constant RATE = 55555555555555555555;
uint128 constant INBOUND_CAPACITY = 2_200_000e18;
uint128 constant INBOUND_RATE = 61111111111111111111;

contract ActivateHarness is ActivateCcip {
    address internal immutable pool;
    bool internal useProjectStore;
    bool internal noLanes;

    constructor(address pool_) {
        pool = pool_;
    }

    bool internal sameSafes;

    function readLanesFromProjectStore() external {
        useProjectStore = true;
    }

    function declareNoLanes() external {
        noLanes = true;
    }

    function useGovSafeAsAdminSafe() external {
        sameSafes = true;
    }

    /// @dev The lanes{} PR 9 records for Ethereum, so the fork tests do not depend on the project store.
    function _expectedLanes() internal view override returns (ExpectedLane[] memory lanes) {
        if (useProjectStore) return super._expectedLanes();
        if (noLanes) return new ExpectedLane[](0);
        lanes = new ExpectedLane[](2);
        lanes[0] = ExpectedLane({
            name: "ethereum-mainnet-base-1",
            selector: BASE_SELECTOR,
            remotePool: BASE_POOL,
            remoteToken: TOKEN,
            outboundCapacity: CAPACITY,
            outboundRate: RATE,
            inboundCapacity: INBOUND_CAPACITY,
            inboundRate: INBOUND_RATE
        });
        lanes[1] = ExpectedLane({
            name: "binance_smart_chain-mainnet",
            selector: BSC_SELECTOR,
            remotePool: BSC_POOL,
            remoteToken: TOKEN,
            outboundCapacity: CAPACITY,
            outboundRate: RATE,
            inboundCapacity: INBOUND_CAPACITY,
            inboundRate: INBOUND_RATE
        });
    }

    function _inputs() internal override returns (Inputs memory p) {
        p.token = CrossChainToken(TOKEN);
        p.pool = BurnMintTokenPool(pool);
        p.tokenDeployer = TOKEN_DEPLOYER;
        p.govSafe = GOV_SAFE;
        p.govTimelock = GOV_TIMELOCK;
        p.adminSafe = sameSafes ? GOV_SAFE : ADMIN_SAFE;
        p.adminTimelock = ADMIN_TIMELOCK;
        _addChainConfig(p);
    }

    /// @dev Executes the `admin` batch through the real Admin Safe, as the signers would.
    function landAdmin() external {
        Inputs memory p = _inputs();
        (CctActions.Call[] memory wrapped,) = _adminWrapped(p);
        _execOnFork(ISafe(p.adminSafe), wrapped);
    }

    /// @dev Executes the `gov` batch through the real Governance Safe, as the signers would.
    function landGov() external {
        Inputs memory p = _inputs();
        (CctActions.Call[] memory wrapped,) = _govWrapped(p);
        _execOnFork(ISafe(p.govSafe), wrapped);
    }
}

/// @notice Mainnet fork, pinned after the token admin moved to the Governance timelock and before any
///         pool exists: the real token, registry, Safes and timelocks. The pool is deployed and
///         configured here the way the deployer will do it. Skipped when ETHEREUM_MAINNET_RPC_URL is unset.
contract ActivateCcipForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26298642;

    BurnMintTokenPool internal pool;
    ActivateHarness internal activate;

    function setUp() public {
        string memory rpc = vm.envOr("ETHEREUM_MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);

        vm.startPrank(TOKEN_DEPLOYER);
        pool = new BurnMintTokenPool(IBurnMintERC20(TOKEN), 18, address(0), _rmnProxy(), ROUTER);
        TokenPool.ChainUpdate[] memory lanes = new TokenPool.ChainUpdate[](2);
        lanes[0] = _lane(BASE_SELECTOR, BASE_POOL);
        lanes[1] = _lane(BSC_SELECTOR, BSC_POOL);
        pool.applyChainUpdates(new uint64[](0), lanes);
        pool.setDynamicConfig(ROUTER, ADMIN_SAFE, address(0));
        pool.transferOwnership(ADMIN_TIMELOCK);
        vm.stopPrank();

        activate = new ActivateHarness(address(pool));
    }

    function test_Simulate_PutsPoolInServiceUnderTheTimelocks() public {
        activate.simulate();

        TokenAdminRegistry.TokenConfig memory c = TokenAdminRegistry(TAR).getTokenConfig(TOKEN);
        assertEq(c.administrator, GOV_TIMELOCK);
        assertEq(c.pendingAdministrator, address(0));
        assertEq(c.tokenPool, address(pool));
        assertEq(pool.owner(), ADMIN_TIMELOCK);
        CrossChainToken t = CrossChainToken(TOKEN);
        assertTrue(t.hasRole(t.MINTER_ROLE(), address(pool)));
        assertTrue(t.hasRole(t.BURNER_ROLE(), address(pool)));
    }

    function test_Gov_LeavesForkStateUnchanged() public {
        activate.landAdmin();
        uint256 nonce = ISafe(GOV_SAFE).nonce();
        activate.gov();

        TokenAdminRegistry.TokenConfig memory c = TokenAdminRegistry(TAR).getTokenConfig(TOKEN);
        assertEq(c.administrator, address(0));
        assertEq(c.tokenPool, address(0));
        assertEq(ISafe(GOV_SAFE).nonce(), nonce);
    }

    function test_Admin_LeavesForkStateUnchanged() public {
        activate.admin();
        assertEq(pool.owner(), TOKEN_DEPLOYER);
    }

    function test_AdminThenGov_BothLandThroughTheSafes() public {
        activate.admin();
        activate.landAdmin();
        activate.gov();
        activate.landGov();

        assertEq(pool.owner(), ADMIN_TIMELOCK);
        assertEq(TokenAdminRegistry(TAR).getTokenConfig(TOKEN).tokenPool, address(pool));
        CrossChainToken t = CrossChainToken(TOKEN);
        assertTrue(t.hasRole(t.MINTER_ROLE(), address(pool)));
        assertTrue(t.hasRole(t.BURNER_ROLE(), address(pool)));
    }

    function test_Gov_RefusesBeforeAdminLands() public {
        vm.expectRevert(bytes("gov: ADMIN_TIMELOCK does not own the pool yet; land admin first"));
        activate.gov();
    }

    function test_Gov_RefusesPendingPoolOwnershipTransfer() public {
        activate.landAdmin();
        vm.prank(ADMIN_TIMELOCK);
        pool.transferOwnership(makeAddr("someoneElse"));
        vm.expectRevert(bytes("gov: a pool ownership transfer is pending"));
        activate.gov();
    }

    function test_Gov_RefusesPendingTokenAdminTransfer() public {
        activate.landAdmin();
        vm.prank(GOV_TIMELOCK);
        CrossChainToken(TOKEN).beginDefaultAdminTransfer(makeAddr("someoneElse"));
        vm.expectRevert(bytes("gov: a token admin transfer is pending"));
        activate.gov();
    }

    function test_Gov_RejectsLaneWithoutRateLimit() public {
        RateLimiter.Config memory off;
        TokenPool.RateLimitConfigArgs[] memory args = new TokenPool.RateLimitConfigArgs[](1);
        args[0] = TokenPool.RateLimitConfigArgs({
            remoteChainSelector: BSC_SELECTOR,
            fastFinality: false,
            outboundRateLimiterConfig: _limit(CAPACITY, RATE),
            inboundRateLimiterConfig: off
        });
        vm.prank(ADMIN_SAFE);
        pool.setRateLimitConfig(args);

        activate.landAdmin();

        vm.expectRevert(bytes(string.concat(_bscLane(), " inbound limit is not lanes{}'s ", _inboundPolicy())));
        activate.gov();
    }

    function test_Gov_RejectsBucketAboveDeclared() public {
        _setBscLimits(_limit(CAPACITY * 2, RATE), _limit(INBOUND_CAPACITY, INBOUND_RATE));
        activate.landAdmin();
        vm.expectRevert(
            bytes(
                string.concat(
                    _bscLane(),
                    " outbound limit is not lanes{}'s ",
                    vm.toString(CAPACITY),
                    " @ ",
                    vm.toString(RATE),
                    "/s"
                )
            )
        );
        activate.gov();
    }

    function test_Gov_RejectsUndeclaredLane() public {
        TokenPool.ChainUpdate[] memory extra = new TokenPool.ChainUpdate[](1);
        extra[0] = _lane(ARB_SELECTOR, makeAddr("deployerControlledPool"));
        vm.prank(TOKEN_DEPLOYER);
        pool.applyChainUpdates(new uint64[](0), extra);
        activate.landAdmin();
        vm.expectRevert(bytes(string.concat("pool: lane ", vm.toString(ARB_SELECTOR), " is not declared in lanes{}")));
        activate.gov();
    }

    function test_Gov_RejectsWrongRemotePool() public {
        uint64[] memory removes = new uint64[](1);
        removes[0] = BSC_SELECTOR;
        TokenPool.ChainUpdate[] memory replaced = new TokenPool.ChainUpdate[](1);
        replaced[0] = _lane(BSC_SELECTOR, makeAddr("deployerControlledPool"));
        vm.prank(TOKEN_DEPLOYER);
        pool.applyChainUpdates(removes, replaced);
        activate.landAdmin();
        vm.expectRevert(bytes(string.concat(_bscLane(), " remote pool is not ", vm.toString(BSC_POOL))));
        activate.gov();
    }

    function test_Gov_RejectsSecondRemotePool() public {
        vm.prank(TOKEN_DEPLOYER);
        pool.addRemotePool(BSC_SELECTOR, abi.encode(makeAddr("deployerControlledPool")));
        activate.landAdmin();
        vm.expectRevert(bytes(string.concat(_bscLane(), " remote pool is not ", vm.toString(BSC_POOL))));
        activate.gov();
    }

    function test_Gov_RejectsFastFinalityBucket() public {
        TokenPool.RateLimitConfigArgs[] memory args = new TokenPool.RateLimitConfigArgs[](1);
        args[0] = TokenPool.RateLimitConfigArgs({
            remoteChainSelector: BSC_SELECTOR,
            fastFinality: true,
            outboundRateLimiterConfig: _limit(CAPACITY, RATE),
            inboundRateLimiterConfig: _limit(CAPACITY, RATE)
        });
        vm.prank(ADMIN_SAFE);
        pool.setRateLimitConfig(args);
        activate.landAdmin();
        vm.expectRevert(bytes(string.concat(_bscLane(), " has a faster-than-finality bucket")));
        activate.gov();
    }

    function test_Gov_RefusesEmptyLanes() public {
        activate.declareNoLanes();
        activate.landAdmin();
        vm.expectRevert(bytes("pool: no lanes declared in lanes{}"));
        activate.gov();
    }

    function test_Gov_AcceptsTheProjectStoreLanes() public {
        activate.readLanesFromProjectStore();
        activate.landAdmin();
        assertNotEq(activate.gov(), bytes32(0));
    }

    function test_Admin_RejectsSameSafeForGovAndAdmin() public {
        activate.useGovSafeAsAdminSafe();
        vm.expectRevert(bytes("safes: GOV_SAFE and ADMIN_SAFE are the same Safe"));
        activate.admin();
    }

    function test_Gov_RejectsLowSafeThreshold() public {
        activate.landAdmin();
        vm.mockCall(GOV_SAFE, abi.encodeCall(ISafe.getThreshold, ()), abi.encode(uint256(1)));
        vm.expectRevert(bytes("safes: GOV_SAFE threshold is below 2"));
        activate.gov();
    }

    function test_Gov_RejectsAdminTimelockKeepingBurnMintAdmin() public {
        CrossChainToken t = CrossChainToken(TOKEN);
        bytes32 role = t.BURN_MINT_ADMIN_ROLE();
        vm.prank(GOV_TIMELOCK);
        t.grantRole(role, ADMIN_TIMELOCK);
        activate.landAdmin();
        vm.expectRevert(bytes("final: ADMIN_TIMELOCK holds BURN_MINT_ADMIN_ROLE"));
        activate.gov();
    }

    function test_Gov_RejectsFeeAdmin() public {
        vm.prank(TOKEN_DEPLOYER);
        pool.setDynamicConfig(ROUTER, ADMIN_SAFE, ADMIN_SAFE);
        activate.landAdmin();
        vm.expectRevert(bytes("pool: feeAdmin is set"));
        activate.gov();
    }

    function test_Gov_RejectsRateLimitAdminOtherThanAdminSafe() public {
        vm.prank(TOKEN_DEPLOYER);
        pool.setDynamicConfig(ROUTER, TOKEN_DEPLOYER, address(0));
        activate.landAdmin();
        vm.expectRevert(bytes("pool: rateLimitAdmin is not ADMIN_SAFE"));
        activate.gov();
    }

    function test_Gov_RejectsFasterThanFinality() public {
        vm.prank(TOKEN_DEPLOYER);
        pool.setAllowedFinalityConfig(bytes4(uint32(10)));
        activate.landAdmin();
        vm.expectRevert(bytes("pool: faster-than-finality is allowed"));
        activate.gov();
    }

    function test_Gov_RejectsMissingDeclaredLane() public {
        uint64[] memory removes = new uint64[](1);
        removes[0] = BSC_SELECTOR;
        vm.prank(TOKEN_DEPLOYER);
        pool.applyChainUpdates(removes, new TokenPool.ChainUpdate[](0));
        activate.landAdmin();
        vm.expectRevert(bytes(string.concat(_bscLane(), " is declared but not configured")));
        activate.gov();
    }

    function test_Gov_RefusesToRunTwice() public {
        activate.simulate();
        vm.expectRevert(bytes("gov: the pool already holds MINTER_ROLE or BURNER_ROLE"));
        activate.gov();
    }

    function test_Gov_RefusesTokenAlreadyInRegistry() public {
        address module =
            vm.parseJsonAddress(vm.readFile("config/chains/ethereum-mainnet.json"), ".ccip.registryModuleOwnerCustom");
        vm.prank(GOV_TIMELOCK);
        RegistryModuleOwnerCustom(module).registerAdminViaGetCCIPAdmin(TOKEN);

        activate.landAdmin();

        vm.expectRevert(bytes("gov: TOKEN is already in the TokenAdminRegistry"));
        activate.gov();
    }

    function test_Admin_RefusesWhenOwnershipWasNotOffered() public {
        vm.prank(TOKEN_DEPLOYER);
        pool.transferOwnership(makeAddr("someoneElse"));
        vm.expectRevert(bytes("admin: pool ownership is not offered to ADMIN_TIMELOCK"));
        activate.admin();
    }

    function test_Admin_RefusesPoolNotOwnedByDeployer() public {
        activate.simulate();
        vm.expectRevert(bytes("admin: TOKEN_DEPLOYER is not the pool owner"));
        activate.admin();
    }

    function _lane(uint64 selector, address remotePool) internal pure returns (TokenPool.ChainUpdate memory u) {
        bytes[] memory pools = new bytes[](1);
        pools[0] = abi.encode(remotePool);
        u = TokenPool.ChainUpdate({
            remoteChainSelector: selector,
            remotePoolAddresses: pools,
            remoteTokenAddress: abi.encode(TOKEN),
            outboundRateLimiterConfig: _limit(CAPACITY, RATE),
            inboundRateLimiterConfig: _limit(INBOUND_CAPACITY, INBOUND_RATE)
        });
    }

    function _setBscLimits(RateLimiter.Config memory outbound, RateLimiter.Config memory inbound) internal {
        TokenPool.RateLimitConfigArgs[] memory args = new TokenPool.RateLimitConfigArgs[](1);
        args[0] = TokenPool.RateLimitConfigArgs({
            remoteChainSelector: BSC_SELECTOR,
            fastFinality: false,
            outboundRateLimiterConfig: outbound,
            inboundRateLimiterConfig: inbound
        });
        vm.prank(ADMIN_SAFE);
        pool.setRateLimitConfig(args);
    }

    function _bscLane() internal pure returns (string memory) {
        return string.concat("pool: lane binance_smart_chain-mainnet (", vm.toString(BSC_SELECTOR), ")");
    }

    function _inboundPolicy() internal pure returns (string memory) {
        return string.concat(vm.toString(INBOUND_CAPACITY), " @ ", vm.toString(INBOUND_RATE), "/s");
    }

    function _limit(uint128 capacity, uint128 rate) internal pure returns (RateLimiter.Config memory) {
        return RateLimiter.Config({isEnabled: true, capacity: capacity, rate: rate});
    }

    function _rmnProxy() internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile("config/chains/ethereum-mainnet.json"), ".ccip.rmnProxy");
    }
}
