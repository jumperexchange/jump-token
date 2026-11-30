// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {TokenPool} from "@chainlink/contracts-ccip/contracts/pools/TokenPool.sol";
import {IBurnMintERC20} from "@chainlink/contracts-ccip/contracts/interfaces/IBurnMintERC20.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {AddRemoteChains} from "../../script/governance/AddRemoteChains.s.sol";

address constant TOKEN = 0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0;
address constant POOL = 0x4D60Ee0117963e58A8184431d4cD0d50Bcb28f90;
address constant ADMIN_SAFE = 0x4a57B034319F80bc378d4B4D74c9E8E3bD2BCaa8;
address constant ADMIN_TIMELOCK = 0x4d8b261eB2dC1AB8A1b08488eA466CBA95A1dFeC;
address constant ROUTER = 0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D;

uint64 constant BASE_SELECTOR = 15971525489660198786;
uint64 constant BSC_SELECTOR = 11344663589394136015;
uint64 constant ARB_SELECTOR = 4949039107694359620;
uint64 constant SECOND_SELECTOR = 1234567890123456789;
uint64 constant SOLANA_DEVNET_SELECTOR = 16423721717087811551;
address constant BASE_POOL = 0xeeAea0abE934E6f660A5a0B91B4cd9e509842f12;
address constant BSC_POOL = 0x6B65b23A7AD61F03DFE8286F7F9DDBbb42C78972;
address constant ARB_POOL = 0x000000000000000000000000000000000000A4b1;
address constant ARB_TOKEN = 0x00000000000000000000000000000000000A4b12;
address constant SECOND_POOL = 0x0000000000000000000000000000000000002222;
uint128 constant CAPACITY = 2_000_000e18;
uint128 constant RATE = 55555555555555555555;
uint128 constant INBOUND_CAPACITY = 2_200_000e18;
uint128 constant INBOUND_RATE = 61111111111111111111;

contract AddRemoteChainsHarness is AddRemoteChains {
    address internal pool = POOL;
    string[] internal remoteChains;
    bool internal useProjectStore;
    bool internal arbWithoutInbound;
    bool internal secondUndeployed;
    bytes32 internal expectedOperationId;

    constructor(string[] memory remoteChains_) {
        remoteChains = remoteChains_;
    }

    function setPool(address pool_) external {
        pool = pool_;
    }

    function readLanesFromProjectStore() external {
        useProjectStore = true;
    }

    function dropArbInbound() external {
        arbWithoutInbound = true;
    }

    function undeploySecondRemote() external {
        secondUndeployed = true;
    }

    function expectOperationId(bytes32 id) external {
        expectedOperationId = id;
    }

    function laneFromJson(string memory json, string memory key) external view returns (ExpectedLane memory) {
        return _expectedLane(json, key);
    }

    /// @dev Ethereum's recorded lanes{} plus Arbitrum, a second new remote and a Solana lane with no
    ///      EVM addresses, so the tests do not depend on the project store and every run shows that a
    ///      declared lane the batch does not touch need not be usable.
    function _expectedLanes() internal view override returns (ExpectedLane[] memory lanes) {
        if (useProjectStore) return super._expectedLanes();
        lanes = new ExpectedLane[](5);
        lanes[0] = _lane("ethereum-mainnet-base-1", BASE_SELECTOR, BASE_POOL, TOKEN);
        lanes[1] = _lane("binance_smart_chain-mainnet", BSC_SELECTOR, BSC_POOL, TOKEN);
        lanes[2] = _lane("ethereum-mainnet-arbitrum-1", ARB_SELECTOR, ARB_POOL, ARB_TOKEN);
        lanes[3] = _lane("second-remote", SECOND_SELECTOR, SECOND_POOL, TOKEN);
        lanes[4] = _lane("solana-devnet", SOLANA_DEVNET_SELECTOR, address(0), address(0));
        if (secondUndeployed) lanes[3].remotePool = address(0);
        if (arbWithoutInbound) {
            lanes[2].inboundCapacity = 0;
            lanes[2].inboundRate = 0;
        }
    }

    function _lane(string memory name, uint64 selector, address remotePool, address remoteToken)
        private
        pure
        returns (ExpectedLane memory)
    {
        return ExpectedLane({
            name: name,
            selector: selector,
            remotePool: remotePool,
            remoteToken: remoteToken,
            outboundCapacity: CAPACITY,
            outboundRate: RATE,
            inboundCapacity: INBOUND_CAPACITY,
            inboundRate: INBOUND_RATE
        });
    }

    function _inputs() internal view override returns (Inputs memory p) {
        p.token = CrossChainToken(TOKEN);
        p.pool = BurnMintTokenPool(pool);
        p.adminSafe = ADMIN_SAFE;
        p.adminTimelock = ADMIN_TIMELOCK;
        p.remoteChains = remoteChains;
        p.operationSalt = DEFAULT_OPERATION_SALT;
        p.expectedOperationId = expectedOperationId;
    }

    function operationId() external view returns (bytes32) {
        return _plan(_inputs()).operationId;
    }

    function nextStep() external view returns (Step) {
        return _plan(_inputs()).step;
    }

    /// @dev Executes the Safe transaction `batch()` builds, through the real Admin Safe.
    function landNextStep() external {
        Inputs memory p = _inputs();
        Plan memory plan = _plan(p);
        _execOnFork(ISafe(p.adminSafe), _safeCalls(p, plan, plan.step));
    }
}

/// @notice Mainnet fork with the live JUMP pool owned by the live Admin timelock (0 delay), its lanes to
///         Base and BSC, and the real Admin Safe. Skipped when ETHEREUM_MAINNET_RPC_URL is unset.
contract AddRemoteChainsForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26528277;

    BurnMintTokenPool internal pool = BurnMintTokenPool(POOL);

    function setUp() public {
        string memory rpc = vm.envOr("ETHEREUM_MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);
    }

    function test_Simulate_AddsArbitrumThroughAdminSafeAndTimelock() public {
        _harness(_one("ethereum-mainnet-arbitrum-1")).simulate();
        _assertArbLane();
        assertEq(pool.getSupportedChains().length, 3);
        assertEq(pool.owner(), ADMIN_TIMELOCK);
    }

    function test_Batch_LeavesForkStateUnchanged() public {
        uint256 nonce = ISafe(ADMIN_SAFE).nonce();
        _harness(_one("ethereum-mainnet-arbitrum-1")).batch();
        assertFalse(pool.isSupportedChain(ARB_SELECTOR));
        assertEq(ISafe(ADMIN_SAFE).nonce(), nonce);
    }

    function test_Batch_IsOneSafeTransactionAtZeroDelay() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        assertEq(uint8(h.nextStep()), uint8(AddRemoteChains.Step.ScheduleAndExecute));
        h.batch();
        h.landNextStep();
        _assertArbLane();
    }

    function test_Simulate_AddsTwoChainsInOneBatch() public {
        string[] memory names = new string[](2);
        names[0] = "ethereum-mainnet-arbitrum-1";
        names[1] = "second-remote";
        _harness(names).simulate();
        _assertArbLane();
        assertTrue(pool.isSupportedChain(SECOND_SELECTOR));
        assertEq(pool.getSupportedChains().length, 4);
    }

    function test_Batch_SchedulesThenExecutesWithNonZeroDelay() public {
        _setDelay(2 days);
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));

        assertEq(uint8(h.nextStep()), uint8(AddRemoteChains.Step.Schedule));
        h.batch();
        h.landNextStep();
        assertFalse(pool.isSupportedChain(ARB_SELECTOR));

        vm.warp(block.timestamp + 2 days);
        h.expectOperationId(h.operationId());
        assertEq(uint8(h.nextStep()), uint8(AddRemoteChains.Step.Execute));
        h.batch();
        h.landNextStep();
        _assertArbLane();
    }

    function test_Batch_RefusesScheduledOperationBeforeItIsReady() public {
        _setDelay(2 days);
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        bytes32 op = h.operationId();
        h.landNextStep();
        vm.expectRevert(
            bytes(
                string.concat(
                    "timelock: operation ",
                    vm.toString(op),
                    " is scheduled and becomes ready at ",
                    vm.toString(block.timestamp + 2 days)
                )
            )
        );
        h.batch();
    }

    function test_Batch_RefusesAnotherOperationThanOperationId() public {
        _setDelay(2 days);
        AddRemoteChainsHarness scheduled = _harness(_one("ethereum-mainnet-arbitrum-1"));
        bytes32 op = scheduled.operationId();
        scheduled.landNextStep();
        vm.warp(block.timestamp + 2 days);

        string[] memory names = new string[](2);
        names[0] = "ethereum-mainnet-arbitrum-1";
        names[1] = "second-remote";
        AddRemoteChainsHarness edited = _harness(names);
        bytes32 editedOp = edited.operationId();
        edited.expectOperationId(op);
        vm.expectRevert(
            bytes(
                string.concat(
                    "timelock: this batch is operation ",
                    vm.toString(editedOp),
                    ", not OPERATION_ID ",
                    vm.toString(op),
                    "; lanes{}, REMOTE_CHAINS or OPERATION_SALT changed since it was scheduled"
                )
            )
        );
        edited.batch();
    }

    function test_Simulate_WaitsOutNonZeroDelay() public {
        _setDelay(2 days);
        _harness(_one("ethereum-mainnet-arbitrum-1")).simulate();
        _assertArbLane();
    }

    function test_RefusesPoolNotOwnedByAdminTimelock() public {
        BurnMintTokenPool other = new BurnMintTokenPool(IBurnMintERC20(TOKEN), 18, address(0), _rmnProxy(), ROUTER);
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        h.setPool(address(other));
        vm.expectRevert(bytes("pool: owner is not ADMIN_TIMELOCK"));
        h.batch();
    }

    function test_RefusesPendingOwnershipTransfer() public {
        vm.prank(ADMIN_TIMELOCK);
        pool.transferOwnership(makeAddr("someoneElse"));
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        vm.expectRevert(bytes("pool: an ownership transfer is pending"));

        h.batch();
    }

    function test_RefusesLaneWithoutRateLimits() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        h.dropArbInbound();
        vm.expectRevert(
            bytes("lanes: ethereum-mainnet-arbitrum-1 must declare a non-zero outbound and inbound capacity and rate")
        );
        h.batch();
    }

    function test_RefusesRemoteWithoutRecordedPool() public {
        AddRemoteChainsHarness h = _harness(_one("second-remote"));
        h.undeploySecondRemote();
        vm.expectRevert(bytes("lanes: second-remote has no addresses.active.tokenPool"));
        h.batch();
    }

    function test_RefusesNonEvmRemote() public {
        AddRemoteChainsHarness h = _harness(_one("solana-devnet"));
        vm.expectRevert(bytes("lanes: solana-devnet is a svm chain; these scripts check EVM remotes only"));
        h.batch();
    }

    function test_RefusesRemoteSelectorThatIsNotTheChainConfigs() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        string memory json =
            string.concat('{"lanes":{"ethereum-mainnet-base-1":{"remoteSelector":"', vm.toString(BSC_SELECTOR), '"}}}');
        vm.expectRevert(
            bytes(
                string.concat(
                    "lanes: ethereum-mainnet-base-1 remoteSelector ",
                    vm.toString(BSC_SELECTOR),
                    " is not config/chains/ethereum-mainnet-base-1.json's chainSelector ",
                    vm.toString(BASE_SELECTOR)
                )
            )
        );
        h.laneFromJson(json, "ethereum-mainnet-base-1");
    }

    function test_RefusesLaneWithoutChainConfig() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        vm.expectRevert(bytes("lanes: zz-scratch-none has no config/chains/zz-scratch-none.json"));
        h.laneFromJson('{"lanes":{"zz-scratch-none":{"remoteSelector":"1"}}}', "zz-scratch-none");
    }

    function test_RefusesChainNotInLanes() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        h.readLanesFromProjectStore();
        vm.expectRevert(
            bytes("lanes: ethereum-mainnet-arbitrum-1 is not in lanes{}; declare it with make add-lane first")
        );
        h.batch();
    }

    function test_RefusesLaneAlreadyOnThePool() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-base-1"));
        h.readLanesFromProjectStore();
        vm.expectRevert(
            bytes(
                string.concat(
                    "pool: lane ethereum-mainnet-base-1 (",
                    vm.toString(BASE_SELECTOR),
                    ") is already configured; this script only adds lanes"
                )
            )
        );
        h.batch();
    }

    function test_RefusesDuplicateRemoteChain() public {
        string[] memory names = new string[](2);
        names[0] = "ethereum-mainnet-arbitrum-1";
        names[1] = "ethereum-mainnet-arbitrum-1";
        AddRemoteChainsHarness h = _harness(names);
        vm.expectRevert(bytes("REMOTE_CHAINS lists ethereum-mainnet-arbitrum-1 twice"));

        h.batch();
    }

    function test_RefusesExistingLaneThatDriftedFromLanes() public {
        TokenPool.RateLimitConfigArgs[] memory args = new TokenPool.RateLimitConfigArgs[](1);
        args[0] = TokenPool.RateLimitConfigArgs({
            remoteChainSelector: BSC_SELECTOR,
            fastFinality: false,
            outboundRateLimiterConfig: RateLimiter.Config({isEnabled: true, capacity: CAPACITY * 2, rate: RATE}),
            inboundRateLimiterConfig: RateLimiter.Config({
                isEnabled: true, capacity: INBOUND_CAPACITY, rate: INBOUND_RATE
            })
        });
        vm.prank(ADMIN_SAFE);
        pool.setRateLimitConfig(args);

        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        vm.expectRevert(
            bytes(
                string.concat(
                    "pool: lane binance_smart_chain-mainnet (",
                    vm.toString(BSC_SELECTOR),
                    ") outbound limit is not lanes{}'s ",
                    vm.toString(CAPACITY),
                    " @ ",
                    vm.toString(RATE),
                    "/s"
                )
            )
        );

        h.batch();
    }

    function test_RefusesLowSafeThreshold() public {
        vm.mockCall(ADMIN_SAFE, abi.encodeCall(ISafe.getThreshold, ()), abi.encode(uint256(1)));
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        vm.expectRevert(bytes("safes: ADMIN_SAFE threshold is below 2"));

        h.batch();
    }

    function test_RefusesRepeatOfAnExecutedOperation() public {
        AddRemoteChainsHarness h = _harness(_one("ethereum-mainnet-arbitrum-1"));
        bytes32 op = h.operationId();
        h.simulate();
        uint64[] memory removes = new uint64[](1);
        removes[0] = ARB_SELECTOR;
        vm.prank(ADMIN_TIMELOCK);
        pool.applyChainUpdates(removes, new TokenPool.ChainUpdate[](0));

        vm.expectRevert(
            bytes(
                string.concat(
                    "timelock: operation ",
                    vm.toString(op),
                    " was already executed; set a new OPERATION_SALT to send the same batch again"
                )
            )
        );
        h.batch();
    }

    function _assertArbLane() internal view {
        assertTrue(pool.isSupportedChain(ARB_SELECTOR));
        bytes[] memory remotePools = pool.getRemotePools(ARB_SELECTOR);
        assertEq(remotePools.length, 1);
        assertEq(remotePools[0], abi.encode(ARB_POOL));
        assertEq(pool.getRemoteToken(ARB_SELECTOR), abi.encode(ARB_TOKEN));
        (RateLimiter.TokenBucket memory outbound, RateLimiter.TokenBucket memory inbound) =
            pool.getCurrentRateLimiterState(ARB_SELECTOR, false);
        assertTrue(outbound.isEnabled && inbound.isEnabled);
        assertEq(outbound.capacity, CAPACITY);
        assertEq(outbound.rate, RATE);
        assertEq(inbound.capacity, INBOUND_CAPACITY);
        assertEq(inbound.rate, INBOUND_RATE);
    }

    function _setDelay(uint256 delay) internal {
        vm.prank(ADMIN_TIMELOCK);
        TimelockController(payable(ADMIN_TIMELOCK)).updateDelay(delay);
    }

    function _harness(string[] memory names) internal returns (AddRemoteChainsHarness) {
        return new AddRemoteChainsHarness(names);
    }

    function _one(string memory name) internal pure returns (string[] memory names) {
        names = new string[](1);
        names[0] = name;
    }

    function _rmnProxy() internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile("config/chains/ethereum-mainnet.json"), ".ccip.rmnProxy");
    }
}
