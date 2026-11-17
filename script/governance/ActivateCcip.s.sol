// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {TokenAdminRegistry} from "@chainlink/contracts-ccip/contracts/tokenAdminRegistry/TokenAdminRegistry.sol";
import {IPoolV2} from "@chainlink/contracts-ccip/contracts/interfaces/IPoolV2.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TimelockController} from "@openzeppelin/contracts@5.3.0/governance/TimelockController.sol";
import {HelperConfig} from "../HelperConfig.s.sol";
import {DeploymentRecorder} from "../utils/DeploymentRecorder.s.sol";
import {LanePolicySource} from "../utils/LanePolicySource.s.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {Timelocks} from "../../src/governance/Timelocks.sol";
import {RegistryWriter} from "../../src/utils/RegistryWriter.sol";
import {SafeTimelockScript} from "./SafeTimelockScript.s.sol";

/// @notice Puts a configured BurnMint pool into service in two Safe batches per chain: `admin` accepts
///         pool ownership via the Admin timelock, then `gov` grants mint/burn and registers the pool via the
///         Governance timelock. Read-only; each batch is dry-run and checked before it is printed.
///
/// The pool's lanes must match this chain's `project/<chain>.json` `lanes{}` exactly: the same remote
/// selectors, each lane's single remote pool equal to that remote's `addresses.active.tokenPool`, and
/// outbound/inbound buckets equal to the declared ones.
///
/// `simulate()` replays `admin`, so it reverts once `admin` has landed on the chain.
///
/// Environment Variables:
///   TOKEN                (required) the CrossChainToken; the Governance timelock is its admin and CCIP admin
///   TOKEN_POOL           (required) its BurnMintTokenPool
///   TOKEN_DEPLOYER       (required) the pool deployer, which offers ownership to ADMIN_TIMELOCK
///   GOV_SAFE             (required) the Governance Safe
///   GOV_TIMELOCK         (required) its CREATE2 timelock, 0 delay
///   ADMIN_SAFE           (required) the Admin Safe, also the pool's rate-limit admin
///   ADMIN_TIMELOCK       (required) its CREATE2 timelock, 0 delay
///   GOV_TIMELOCK_SALT    (optional) the Governance timelock's CREATE2 salt, default 0x0
///   ADMIN_TIMELOCK_SALT  (optional) the Admin timelock's CREATE2 salt, default 0x0
///   GOV_SAFE_NONCE       (optional) build `gov` for a later Governance Safe nonce than the current one
///   ADMIN_SAFE_NONCE     (optional) build `admin` for a later Admin Safe nonce than the current one
///
///   forge script script/governance/ActivateCcip.s.sol --sig "simulate()" --rpc-url <url>
///   forge script script/governance/ActivateCcip.s.sol --sig "gov()" --rpc-url <url>
///   forge script script/governance/ActivateCcip.s.sol --sig "admin()" --rpc-url <url>
contract ActivateCcip is SafeTimelockScript, LanePolicySource {
    bytes32 internal constant GOV_SALT = keccak256("JUMP CCIP activation: Governance timelock");
    bytes32 internal constant ADMIN_SALT = keccak256("JUMP CCIP activation: Admin timelock");
    uint256 internal constant MIN_SAFE_THRESHOLD = 2;

    struct ExpectedLane {
        string name;
        uint64 selector;
        address remotePool;
        uint256 outboundCapacity;
        uint256 outboundRate;
        uint256 inboundCapacity;
        uint256 inboundRate;
    }

    struct Inputs {
        CrossChainToken token;
        BurnMintTokenPool pool;
        address tokenDeployer;
        address govSafe;
        address govTimelock;
        address adminSafe;
        address adminTimelock;
        TokenAdminRegistry tar;
        address registryModule;
        address router;
        address rmnProxy;
    }

    function gov() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        _checkTimelocks(p);
        _checkPool(p);
        _checkBeforeGov(p);
        (CctActions.Call[] memory wrapped,) = _govWrapped(p);

        uint256 snapshotId = vm.snapshotState();
        _execOnFork(ISafe(p.govSafe), wrapped);
        _checkAfterGov(p);
        require(vm.revertToState(snapshotId), "gov: could not restore the fork after the dry run");

        safeTxHash = _review(
            "jump-ccip-gov",
            "register the token and enable its pool through the Governance timelock",
            ISafe(p.govSafe),
            vm.envOr("GOV_SAFE_NONCE", ISafe(p.govSafe).nonce()),
            wrapped,
            "GOV_SAFE_NONCE"
        );
    }

    function admin() external returns (bytes32 safeTxHash) {
        Inputs memory p = _inputs();
        _checkTimelocks(p);
        _checkPool(p);
        require(p.pool.owner() == p.tokenDeployer, "admin: TOKEN_DEPLOYER is not the pool owner");
        require(_pendingOwner(p.pool) == p.adminTimelock, "admin: pool ownership is not offered to ADMIN_TIMELOCK");
        (CctActions.Call[] memory wrapped,) = _adminWrapped(p);

        uint256 snapshotId = vm.snapshotState();
        _execOnFork(ISafe(p.adminSafe), wrapped);
        _checkAfterAdmin(p);
        require(vm.revertToState(snapshotId), "admin: could not restore the fork after the dry run");

        safeTxHash = _review(
            "jump-ccip-admin",
            "accept the pool ownership through the Admin timelock",
            ISafe(p.adminSafe),
            vm.envOr("ADMIN_SAFE_NONCE", ISafe(p.adminSafe).nonce()),
            wrapped,
            "ADMIN_SAFE_NONCE"
        );
    }

    function simulate() external {
        Inputs memory p = _inputs();
        uint256 supply = p.token.totalSupply();
        _checkTimelocks(p);
        _checkPool(p);

        (CctActions.Call[] memory adminWrapped, bytes32 adminOp) = _adminWrapped(p);
        _execOnFork(ISafe(p.adminSafe), adminWrapped);
        _checkAfterAdmin(p);
        _checkBeforeGov(p);
        (CctActions.Call[] memory govWrapped, bytes32 govOp) = _govWrapped(p);
        _execOnFork(ISafe(p.govSafe), govWrapped);

        _checkAfterGov(p);
        _checkPool(p);
        require(TimelockController(payable(p.govTimelock)).isOperationDone(govOp), "simulate: gov operation not done");
        require(
            TimelockController(payable(p.adminTimelock)).isOperationDone(adminOp), "simulate: admin operation not done"
        );
        require(p.token.totalSupply() == supply, "simulate: total supply changed");
        console.log("Simulation OK: both Safe transactions executed; end state verified.");
    }

    // ---------------------------------------------------------------- calls

    function _adminWrapped(Inputs memory p) internal view returns (CctActions.Call[] memory wrapped, bytes32 op) {
        (wrapped, op) =
            Timelocks._wrapZeroDelay(p.adminTimelock, CctActions._acceptOwnership(address(p.pool)), ADMIN_SALT);
    }

    function _govWrapped(Inputs memory p) internal view returns (CctActions.Call[] memory wrapped, bytes32 op) {
        (wrapped, op) = Timelocks._wrapZeroDelay(p.govTimelock, _govCalls(p), GOV_SALT);
    }

    function _govCalls(Inputs memory p) internal pure returns (CctActions.Call[] memory calls) {
        calls = new CctActions.Call[](1);
        calls[0] = CctActions.Call({
            target: address(p.token),
            value: 0,
            data: abi.encodeCall(CrossChainToken.grantMintAndBurnRoles, (address(p.pool)))
        });
        calls = CctActions._concat(
            calls, CctActions._registerAndAcceptAdminViaGetCCIPAdmin(p.registryModule, address(p.tar), address(p.token))
        );
        calls = CctActions._concat(calls, CctActions._setPool(address(p.tar), address(p.token), address(p.pool)));
    }

    // ---------------------------------------------------------------- state checks

    function _checkTimelocks(Inputs memory p) internal view {
        require(p.govSafe != p.adminSafe, "safes: GOV_SAFE and ADMIN_SAFE are the same Safe");
        require(ISafe(p.govSafe).getThreshold() >= MIN_SAFE_THRESHOLD, "safes: GOV_SAFE threshold is below 2");
        require(ISafe(p.adminSafe).getThreshold() >= MIN_SAFE_THRESHOLD, "safes: ADMIN_SAFE threshold is below 2");
        Timelocks._requireConfigured(p.govTimelock, p.govSafe, 0, vm.envOr("GOV_TIMELOCK_SALT", bytes32(0)));
        Timelocks._requireConfigured(p.adminTimelock, p.adminSafe, 0, vm.envOr("ADMIN_TIMELOCK_SALT", bytes32(0)));
    }

    /// @dev The pool as the deployer must leave it: wired to this chain's CCIP contracts, exactly the
    ///      declared lanes, no fee, no hooks, no faster-than-finality, and the Admin Safe as rate-limit admin.
    function _checkPool(Inputs memory p) internal view {
        BurnMintTokenPool pool = p.pool;
        string memory typeAndVersion = string.concat("BurnMintTokenPool ", DeploymentRecorder.POOL_VERSION);
        require(
            keccak256(bytes(pool.typeAndVersion())) == keccak256(bytes(typeAndVersion)),
            string.concat("pool: typeAndVersion is not ", typeAndVersion)
        );
        require(address(pool.getToken()) == address(p.token), "pool: not the pool of TOKEN");
        require(pool.getTokenDecimals() == p.token.decimals(), "pool: decimals differ from the token");
        require(pool.getRmnProxy() == p.rmnProxy, "pool: RMN proxy is not this chain's");
        (address router, address rateLimitAdmin, address feeAdmin) = pool.getDynamicConfig();
        require(router == p.router, "pool: router is not this chain's");
        require(rateLimitAdmin == p.adminSafe, "pool: rateLimitAdmin is not ADMIN_SAFE");
        require(feeAdmin == address(0), "pool: feeAdmin is set");
        require(address(pool.getAdvancedPoolHooks()) == address(0), "pool: advanced pool hooks are set");
        require(pool.getAllowedFinalityConfig() == bytes4(0), "pool: faster-than-finality is allowed");

        ExpectedLane[] memory expected = _expectedLanes();
        require(expected.length > 0, "pool: no lanes declared in lanes{}");
        uint64[] memory remotes = pool.getSupportedChains();
        for (uint256 i = 0; i < remotes.length; i++) {
            require(
                _isDeclared(expected, remotes[i]),
                string.concat("pool: lane ", vm.toString(remotes[i]), " is not declared in lanes{}")
            );
        }
        for (uint256 i = 0; i < expected.length; i++) {
            _checkLane(p, expected[i]);
        }
    }

    function _isDeclared(ExpectedLane[] memory expected, uint64 selector) private pure returns (bool) {
        for (uint256 i = 0; i < expected.length; i++) {
            if (expected[i].selector == selector) return true;
        }
        return false;
    }

    function _checkLane(Inputs memory p, ExpectedLane memory e) internal view {
        string memory lane = string.concat("pool: lane ", e.name, " (", vm.toString(e.selector), ")");
        require(p.pool.isSupportedChain(e.selector), string.concat(lane, " is declared but not configured"));
        require(
            keccak256(p.pool.getRemoteToken(e.selector)) == keccak256(abi.encode(address(p.token))),
            string.concat(lane, " remote token is not TOKEN's address")
        );
        bytes[] memory remotePools = p.pool.getRemotePools(e.selector);
        require(
            remotePools.length == 1 && keccak256(remotePools[0]) == keccak256(abi.encode(e.remotePool)),
            string.concat(lane, " remote pool is not ", vm.toString(e.remotePool))
        );
        (RateLimiter.TokenBucket memory outbound, RateLimiter.TokenBucket memory inbound) =
            p.pool.getCurrentRateLimiterState(e.selector, false);
        _requireBucket(outbound, e.outboundCapacity, e.outboundRate, string.concat(lane, " outbound"));
        _requireBucket(inbound, e.inboundCapacity, e.inboundRate, string.concat(lane, " inbound"));
        (RateLimiter.TokenBucket memory fastOut, RateLimiter.TokenBucket memory fastIn) =
            p.pool.getCurrentRateLimiterState(e.selector, true);
        require(!fastOut.isEnabled && !fastIn.isEnabled, string.concat(lane, " has a faster-than-finality bucket"));
        IPoolV2.TokenTransferFeeConfig memory fee =
            p.pool.getTokenTransferFeeConfig(address(p.token), e.selector, bytes4(0), "");
        require(!fee.isEnabled, string.concat(lane, " has a token transfer fee"));
        console.log(
            string.concat(
                lane,
                ": remote pool ",
                vm.toString(e.remotePool),
                ", outbound ",
                vm.toString(outbound.capacity),
                " @ ",
                vm.toString(outbound.rate),
                "/s, inbound ",
                vm.toString(inbound.capacity),
                " @ ",
                vm.toString(inbound.rate),
                "/s"
            )
        );
    }

    function _requireBucket(RateLimiter.TokenBucket memory b, uint256 capacity, uint256 rate, string memory what)
        private
        pure
    {
        require(
            b.isEnabled && b.capacity == capacity && b.rate == rate,
            string.concat(what, " limit is not lanes{}'s ", vm.toString(capacity), " @ ", vm.toString(rate), "/s")
        );
    }

    /// @dev The lanes{} of this chain's project store, each joined with its remote's active pool. Every
    ///      lane must declare both buckets, so a missing `inbound` never reads as "no limit".
    function _expectedLanes() internal view virtual returns (ExpectedLane[] memory lanes) {
        (bool found, string memory name,) = _findLocalChainConfig();
        require(found, "lanes: no config/chains file for this chain id");
        string memory json = _localProjectJson(name);
        require(vm.keyExistsJson(json, ".lanes"), "lanes: the project store has no lanes{}");
        string[] memory keys = vm.parseJsonKeys(json, ".lanes");
        lanes = new ExpectedLane[](keys.length);
        for (uint256 i = 0; i < keys.length; i++) {
            lanes[i] = _expectedLane(json, keys[i]);
        }
    }

    function _expectedLane(string memory json, string memory key) private view returns (ExpectedLane memory e) {
        string memory path = string.concat(".lanes.", key);
        e.name = key;
        e.selector = uint64(vm.parseJsonUint(json, string.concat(path, ".remoteSelector")));
        e.remotePool = RegistryWriter._read(key, "tokenPool");
        require(e.remotePool != address(0), string.concat("lanes: ", key, " has no addresses.active.tokenPool"));
        (e.outboundCapacity, e.outboundRate) = _declaredBucket(json, path);
        (e.inboundCapacity, e.inboundRate) = _declaredBucket(json, string.concat(path, ".inbound"));
        require(
            e.outboundCapacity > 0 && e.outboundRate > 0 && e.inboundCapacity > 0 && e.inboundRate > 0,
            string.concat("lanes: ", key, " must declare a non-zero outbound and inbound capacity and rate")
        );
    }

    /// @dev The pool gets mint rights only once the Admin timelock owns it, so the deployer key never
    ///      controls a pool that can mint.
    function _checkBeforeGov(Inputs memory p) internal view {
        require(p.pool.owner() == p.adminTimelock, "gov: ADMIN_TIMELOCK does not own the pool yet; land admin first");
        require(_pendingOwner(p.pool) == address(0), "gov: a pool ownership transfer is pending");
        CrossChainToken t = p.token;
        require(t.defaultAdmin() == p.govTimelock, "gov: GOV_TIMELOCK is not the token admin");
        (address pendingAdmin, uint48 schedule) = t.pendingDefaultAdmin();
        require(pendingAdmin == address(0) && schedule == 0, "gov: a token admin transfer is pending");
        require(t.getCCIPAdmin() == p.govTimelock, "gov: GOV_TIMELOCK is not the CCIP admin");
        require(t.hasRole(t.BURN_MINT_ADMIN_ROLE(), p.govTimelock), "gov: GOV_TIMELOCK lacks BURN_MINT_ADMIN");
        require(
            !t.hasRole(t.MINTER_ROLE(), address(p.pool)) && !t.hasRole(t.BURNER_ROLE(), address(p.pool)),
            "gov: the pool already holds MINTER_ROLE or BURNER_ROLE"
        );
        TokenAdminRegistry.TokenConfig memory c = p.tar.getTokenConfig(address(t));
        require(
            c.administrator == address(0) && c.pendingAdministrator == address(0) && c.tokenPool == address(0),
            "gov: TOKEN is already in the TokenAdminRegistry"
        );
    }

    function _checkAfterGov(Inputs memory p) internal view {
        CrossChainToken t = p.token;
        TokenAdminRegistry.TokenConfig memory c = p.tar.getTokenConfig(address(t));
        require(c.administrator == p.govTimelock, "final: registry admin is not GOV_TIMELOCK");
        require(c.pendingAdministrator == address(0), "final: a registry admin transfer is pending");
        require(c.tokenPool == address(p.pool), "final: registry pool is not TOKEN_POOL");
        require(p.pool.isSupportedToken(address(t)), "final: pool does not support TOKEN");
        require(
            t.hasRole(t.MINTER_ROLE(), address(p.pool)) && t.hasRole(t.BURNER_ROLE(), address(p.pool)),
            "final: the pool cannot mint and burn"
        );
        _requireCannotMintOrBurn(t, p.tokenDeployer, "final: TOKEN_DEPLOYER");
        _requireCannotMintOrBurn(t, p.govSafe, "final: GOV_SAFE");
        _requireCannotMintOrBurn(t, p.govTimelock, "final: GOV_TIMELOCK");
        _requireCannotMintOrBurn(t, p.adminSafe, "final: ADMIN_SAFE");
        _requireCannotMintOrBurn(t, p.adminTimelock, "final: ADMIN_TIMELOCK");
        _requireNoBurnMintAdmin(t, p.tokenDeployer, "final: TOKEN_DEPLOYER");
        _requireNoBurnMintAdmin(t, p.govSafe, "final: GOV_SAFE");
        _requireNoBurnMintAdmin(t, p.adminSafe, "final: ADMIN_SAFE");
        _requireNoBurnMintAdmin(t, p.adminTimelock, "final: ADMIN_TIMELOCK");
    }

    function _requireNoBurnMintAdmin(CrossChainToken t, address account, string memory who) private view {
        require(!t.hasRole(t.BURN_MINT_ADMIN_ROLE(), account), string.concat(who, " holds BURN_MINT_ADMIN_ROLE"));
    }

    function _checkAfterAdmin(Inputs memory p) internal view {
        require(p.pool.owner() == p.adminTimelock, "final: pool owner is not ADMIN_TIMELOCK");
        require(_pendingOwner(p.pool) == address(0), "final: a pool ownership transfer is pending");
    }

    /// @dev Ownable2Step has no pendingOwner getter: s_pendingOwner is slot 0, s_owner slot 1.
    function _pendingOwner(BurnMintTokenPool pool) internal view returns (address) {
        require(
            address(uint160(uint256(vm.load(address(pool), bytes32(uint256(1)))))) == pool.owner(),
            "pool: storage slot 1 is not owner(); the Ownable2Step layout changed"
        );
        return address(uint160(uint256(vm.load(address(pool), bytes32(0)))));
    }

    function _inputs() internal virtual returns (Inputs memory p) {
        p.token = CrossChainToken(vm.envAddress("TOKEN"));
        p.pool = BurnMintTokenPool(vm.envAddress("TOKEN_POOL"));
        p.tokenDeployer = vm.envAddress("TOKEN_DEPLOYER");
        p.govSafe = vm.envAddress("GOV_SAFE");
        p.govTimelock = vm.envAddress("GOV_TIMELOCK");
        p.adminSafe = vm.envAddress("ADMIN_SAFE");
        p.adminTimelock = vm.envAddress("ADMIN_TIMELOCK");
        _addChainConfig(p);
    }

    function _addChainConfig(Inputs memory p) internal {
        HelperConfig.NetworkConfig memory config = new HelperConfig().getNetworkConfig(block.chainid);
        p.tar = TokenAdminRegistry(config.tokenAdminRegistry);
        p.registryModule = config.registryModuleOwnerCustom;
        p.router = config.router;
        p.rmnProxy = config.rmnProxy;
        require(
            address(p.tar) != address(0) && p.registryModule != address(0) && p.router != address(0)
                && p.rmnProxy != address(0),
            "this chain's config lacks a TokenAdminRegistry, RegistryModuleOwnerCustom, router or RMN proxy"
        );
    }
}
