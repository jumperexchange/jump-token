// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {IAccessControl} from "@openzeppelin/contracts@5.3.0/access/IAccessControl.sol";
import {
    IAccessControlDefaultAdminRules
} from "@openzeppelin/contracts@5.3.0/access/extensions/IAccessControlDefaultAdminRules.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";
import {DeployTimelock} from "../../script/governance/DeployTimelock.s.sol";
import {MigrateTokenAdmin} from "../../script/governance/MigrateTokenAdmin.s.sol";

address constant TOKEN = 0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0;
address constant TREASURY_SAFE = 0x58A63F2F641c7563624Fa3aFc1Bf5cC427AD0937;
address constant GOV_SAFE = 0xf9c14a3e10a5F31Ad21a64937c32a501C397247B;
address constant GOV_TIMELOCK = 0xD472d7Fa39fD67Aff3fd41946fFcE0566D9457a4;
address constant TOKEN_DEPLOYER = 0x8E074360EBe367558EB5363eabE601eB396Ac450;

contract DeployTimelockHarness is DeployTimelock {
    address internal immutable tokenDeployer;

    constructor(address tokenDeployer_) {
        tokenDeployer = tokenDeployer_;
    }

    function _tokenDeployer() internal view override returns (address) {
        return tokenDeployer;
    }

    function _inputs() internal pure override returns (address, uint256, bytes32) {
        return (GOV_SAFE, 0, bytes32(0));
    }
}

contract MigrateHarness is MigrateTokenAdmin {
    function _inputs() internal pure override returns (Inputs memory) {
        return Inputs(CrossChainToken(TOKEN), TREASURY_SAFE, GOV_SAFE, GOV_TIMELOCK, TOKEN_DEPLOYER);
    }

    function deployTimelock() external {
        _ensureTimelock(_inputs());
    }

    function execBegin() external {
        Inputs memory p = _inputs();
        _checkBeforeBegin(p);
        _execOnFork(ISafe(TREASURY_SAFE), _beginCalls(p));
    }

    function execAccept() external returns (bytes32 operationId) {
        CctActions.Call[] memory wrapped;
        (wrapped, operationId) = Timelocks._wrapZeroDelay(GOV_TIMELOCK, _acceptCalls(_inputs()), ACCEPT_SALT);
        _execOnFork(ISafe(GOV_SAFE), wrapped);
    }

    function wrapAccept() external view {
        Timelocks._wrapZeroDelay(GOV_TIMELOCK, _acceptCalls(_inputs()), ACCEPT_SALT);
    }
}

/// @notice Mainnet fork, pinned before the migration: the real token, Safes and owners. Skipped when
///         ETHEREUM_MAINNET_RPC_URL is unset.
contract MigrateTokenAdminForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26248307;

    MigrateHarness internal migrate;

    function setUp() public {
        string memory rpc = vm.envOr("ETHEREUM_MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);
        migrate = new MigrateHarness();
    }

    function test_PredictedTimelockAddressIsPinned() public pure {
        assertEq(Timelocks._predict(GOV_SAFE, 0, bytes32(0)), GOV_TIMELOCK);
    }

    function test_Simulate_EndsWithGovernanceTimelockAsOnlyAdmin() public {
        migrate.simulate();
    }

    function test_DeployTimelock_FrontRunDeployIsAcceptedNotRedeployed() public {
        vm.prank(makeAddr("frontrunner"));
        (bool ok,) = Timelocks.CREATE2_FACTORY.call(abi.encodePacked(bytes32(0), Timelocks._initCode(GOV_SAFE, 0)));
        assertTrue(ok);

        assertEq(new DeployTimelockHarness(TOKEN_DEPLOYER).run(), GOV_TIMELOCK);
    }

    function test_DeployTimelock_RefusesTokenDeployerAtNonceZero() public {
        // Under forge test, a bare startBroadcast() broadcasts from DEFAULT_SENDER.
        DeployTimelockHarness script = new DeployTimelockHarness(DEFAULT_SENDER);
        vm.setNonceUnsafe(DEFAULT_SENDER, 0);

        vm.expectRevert(
            bytes("DeployTimelock: broadcaster is TOKEN_DEPLOYER at nonce 0; deploy the token first or use another key")
        );
        script.run();

        assertEq(GOV_TIMELOCK.code.length, 0);
        assertEq(vm.getNonce(DEFAULT_SENDER), 0);
    }

    function test_DeployTimelock_AcceptsTokenDeployerAfterTokenDeploy() public {
        DeployTimelockHarness script = new DeployTimelockHarness(DEFAULT_SENDER);
        vm.setNonceUnsafe(DEFAULT_SENDER, 1);

        assertEq(script.run(), GOV_TIMELOCK);
        Timelocks._requireConfigured(GOV_TIMELOCK, GOV_SAFE, 0, bytes32(0));
    }

    function test_DeployTimelock_DeploysFromAnotherKey() public {
        DeployTimelockHarness script = new DeployTimelockHarness(TOKEN_DEPLOYER);

        assertEq(script.run(), GOV_TIMELOCK);
        assertGt(GOV_TIMELOCK.code.length, 0);
    }

    function test_RequireConfigured_RejectsTimelockOfAnotherSafe() public {
        migrate.deployTimelock();
        vm.expectRevert(
            bytes(
                string.concat(
                    "Timelocks: ",
                    vm.toString(GOV_TIMELOCK),
                    " is not the CREATE2 timelock of Safe ",
                    vm.toString(TREASURY_SAFE),
                    " (check the Safe, initial delay and salt)"
                )
            )
        );
        this.requireConfigured(GOV_TIMELOCK, TREASURY_SAFE);
    }

    function test_Begin_RequiresTimelockOnChain() public {
        vm.expectRevert(
            bytes(
                "GOV_TIMELOCK is not deployed on this chain: run DeployTimelock first (simulate() deploys it on the fork)"
            )
        );
        migrate.begin();
    }

    function test_Begin_BuildsAgainstDeployedTimelock() public {
        migrate.deployTimelock();
        assertNotEq(migrate.begin(), bytes32(0));
    }

    function test_Begin_RejectsSafeThatIsNotV150() public {
        migrate.deployTimelock();
        vm.mockCall(TREASURY_SAFE, abi.encodeCall(ISafe.VERSION, ()), abi.encode("1.4.1"));
        vm.expectRevert(bytes(string.concat("Safe ", vm.toString(TREASURY_SAFE), " is not v1.5.0")));
        migrate.begin();
    }

    function test_Begin_RejectsGovSafeThatIsNotV150() public {
        migrate.deployTimelock();
        vm.mockCall(GOV_SAFE, abi.encodeCall(ISafe.VERSION, ()), abi.encode("1.4.1"));
        vm.expectRevert(bytes(string.concat("Safe ", vm.toString(GOV_SAFE), " is not v1.5.0")));
        migrate.begin();
    }

    function test_Begin_RejectsTimelockWithDelay() public {
        migrate.deployTimelock();
        vm.prank(GOV_TIMELOCK);
        TimelockController(payable(GOV_TIMELOCK)).updateDelay(1);

        vm.expectRevert(bytes("GOV_TIMELOCK delay is not 0: accept needs schedule and execute in one Safe transaction"));
        migrate.begin();
    }

    function test_Begin_RejectsTreasuryThatCanMint() public {
        migrate.deployTimelock();
        CrossChainToken token = CrossChainToken(TOKEN);
        bytes32 minterRole = token.MINTER_ROLE();
        vm.prank(TREASURY_SAFE);
        token.grantRole(minterRole, TREASURY_SAFE);

        vm.expectRevert(bytes("begin: TREASURY_SAFE holds MINTER_ROLE or BURNER_ROLE"));
        migrate.begin();
    }

    function test_Begin_RejectsTokenDeployerWithBurnMintAdmin() public {
        migrate.deployTimelock();
        CrossChainToken token = CrossChainToken(TOKEN);
        bytes32 burnMintAdminRole = token.BURN_MINT_ADMIN_ROLE();
        vm.prank(TREASURY_SAFE);
        token.grantRole(burnMintAdminRole, TOKEN_DEPLOYER);

        vm.expectRevert(bytes("begin: TOKEN_DEPLOYER holds BURN_MINT_ADMIN"));
        migrate.begin();
    }

    function test_Accept_RejectsMinterGrantedToTreasuryAfterBegin() public {
        migrate.deployTimelock();
        migrate.execBegin();
        CrossChainToken token = CrossChainToken(TOKEN);
        bytes32 minterRole = token.MINTER_ROLE();
        vm.prank(TREASURY_SAFE);
        token.grantRole(minterRole, TREASURY_SAFE);

        vm.expectRevert(bytes("final: TREASURY_SAFE holds MINTER_ROLE or BURNER_ROLE"));
        migrate.accept();
    }

    function test_Accept_LeavesForkStateUnchanged() public {
        migrate.deployTimelock();
        migrate.execBegin();
        uint256 govNonce = ISafe(GOV_SAFE).nonce();

        migrate.accept();

        assertEq(ISafe(GOV_SAFE).nonce(), govNonce);
        assertEq(CrossChainToken(TOKEN).defaultAdmin(), TREASURY_SAFE);
    }

    function test_Deploy_OutsideBroadcastReverts() public {
        vm.expectRevert(bytes("Timelocks: deployed address != prediction (outside a broadcast, use _deployOnFork)"));
        this.deployOutsideBroadcast();
    }

    function test_Accept_BuildsInSameBlockAsBegin() public {
        migrate.deployTimelock();
        migrate.execBegin();
        assertNotEq(migrate.accept(), bytes32(0));
    }

    function test_Accept_RechecksTimelockRoles() public {
        migrate.deployTimelock();
        migrate.execBegin();
        TimelockController tl = TimelockController(payable(GOV_TIMELOCK));
        bytes32 executorRole = tl.EXECUTOR_ROLE();
        vm.prank(GOV_TIMELOCK);
        tl.revokeRole(executorRole, GOV_SAFE);

        vm.expectRevert(bytes("Timelocks: Safe lost EXECUTOR_ROLE"));
        migrate.accept();
    }

    function test_RequireConfigured_RejectsOpenExecutor() public {
        migrate.deployTimelock();
        TimelockController tl = TimelockController(payable(GOV_TIMELOCK));
        bytes32 executorRole = tl.EXECUTOR_ROLE();
        vm.prank(GOV_TIMELOCK);
        tl.grantRole(executorRole, address(0));

        vm.expectRevert(bytes("Timelocks: executor role is open to anyone"));
        this.requireConfigured(GOV_TIMELOCK, GOV_SAFE);
    }

    function test_Accept_InSameBlockAsBeginReverts() public {
        migrate.deployTimelock();
        migrate.execBegin();
        (, uint48 schedule) = CrossChainToken(TOKEN).pendingDefaultAdmin();

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, schedule
            )
        );
        migrate.execAccept();
    }

    function test_Accept_NobodyButGovSafeCanScheduleOrExecute() public {
        migrate.deployTimelock();
        migrate.execBegin();
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12);

        TimelockController tl = TimelockController(payable(GOV_TIMELOCK));
        address[] memory targets = new address[](1);
        targets[0] = TOKEN;
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = abi.encodeCall(CrossChainToken(TOKEN).acceptDefaultAdminTransfer, ());
        address attacker = makeAddr("attacker");
        bytes32 proposerRole = tl.PROPOSER_ROLE();
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, proposerRole)
        );
        tl.scheduleBatch(targets, new uint256[](1), payloads, bytes32(0), bytes32(0), 0);

        vm.prank(GOV_SAFE);
        tl.scheduleBatch(targets, new uint256[](1), payloads, bytes32(0), bytes32(0), 0);
        bytes32 executorRole = tl.EXECUTOR_ROLE();
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, executorRole)
        );
        tl.executeBatch(targets, new uint256[](1), payloads, bytes32(0), bytes32(0));
    }

    function test_Accept_CannotBeReplayed() public {
        migrate.deployTimelock();
        migrate.execBegin();
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12);
        bytes32 operationId = migrate.execAccept();
        assertTrue(TimelockController(payable(GOV_TIMELOCK)).isOperationDone(operationId));

        vm.expectRevert(
            bytes(string.concat("Timelocks: operation ", vm.toString(operationId), " already exists; use a new salt"))
        );
        migrate.wrapAccept();
    }

    function deployOutsideBroadcast() external {
        Timelocks._deploy(GOV_SAFE, 0, bytes32(0));
    }

    function requireConfigured(address timelock, address safe) external view {
        Timelocks._requireConfigured(timelock, safe, 0, bytes32(0));
    }
}
