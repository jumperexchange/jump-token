// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {CrossChainToken} from "@chainlink/contracts-ccip/contracts/tokens/CrossChainToken.sol";
import {CctActions} from "../../src/actions/CctActions.sol";
import {ISafe} from "../../src/base/ISafe.sol";
import {OutcomeLog} from "../../src/base/OutcomeLog.sol";
import {SafeMode} from "../../src/base/SafeMode.sol";
import {SafeTxHash} from "../../src/base/SafeTxHash.sol";

/// @notice Shared plumbing for the governance scripts whose Safe transactions the signers review by
///         hash: encode for a 1.5.0 Safe, print the transaction with hashes cross-checked against the
///         Safe, write the Transaction Builder batch, and execute it on a fork through the real Safe.
abstract contract SafeTimelockScript is Script {
    /// @dev The 1.5.0 MultiSendCallOnly, which the Safe{Wallet} UI pairs with 1.5.0 Safes. Same ABI and
    ///      calldata as 1.4.1; only the address (and so the safeTxHash) differs.
    address internal constant MULTI_SEND_CALL_ONLY_150 = 0xA83c336B20401Af773B6219BA5027174338D1836;

    /// @dev The Safe UI pairs a 1.5.0 Safe with the 1.5.0 MultiSendCallOnly; any other pairing gives a
    ///      safeTxHash the signers' devices will not show. A DELEGATECALL to an address without code
    ///      succeeds and does nothing, so the MultiSendCallOnly must exist on this chain.
    function _encode(ISafe safe, CctActions.Call[] memory calls)
        internal
        view
        returns (address to, uint256 value, bytes memory data, uint8 operation)
    {
        _requireSafe150(safe);
        (to, value, data, operation) = SafeMode._encodeForSafe(calls);
        if (operation == 1) {
            require(MULTI_SEND_CALL_ONLY_150.code.length > 0, "MultiSendCallOnly 1.5.0 not deployed on this chain");
            to = MULTI_SEND_CALL_ONLY_150;
        }
    }

    function _requireSafe150(ISafe safe) internal view {
        require(
            keccak256(bytes(safe.VERSION())) == keccak256("1.5.0"),
            string.concat("Safe ", vm.toString(address(safe)), " is not v1.5.0")
        );
    }

    /// @dev Prints the exact Safe transaction and its hashes, cross-checked against the Safe itself,
    ///      and writes the Transaction Builder batch. Signers compare `safeTxHash` with their device.
    ///      `nonceEnv` names the variable that rebuilds the batch for a later Safe nonce.
    function _review(
        string memory batchName,
        string memory action,
        ISafe safe,
        uint256 nonce,
        CctActions.Call[] memory calls,
        string memory nonceEnv
    ) internal returns (bytes32 safeTxHash) {
        require(nonce >= safe.nonce(), "Safe nonce override is below the Safe's current nonce");
        SafeTxHash.SafeTx memory t = _safeTx(safe, nonce, calls);
        safeTxHash = _checkedHash(safe, t);

        SafeMode._emitBatch(batchName, address(safe), calls);
        _logSafe(safe);
        console.log("Safe transaction (safeTxGas, baseGas, gasPrice 0; no gas token or refund receiver):");
        console.log(string.concat("  chainId:     ", vm.toString(block.chainid)));
        console.log(string.concat("  to:          ", vm.toString(t.to)));
        console.log(string.concat("  value:       ", vm.toString(t.value)));
        console.log(string.concat("  operation:   ", vm.toString(t.operation)));
        console.log(string.concat("  nonce:       ", vm.toString(t.nonce)));
        console.log(string.concat("  data:        ", vm.toString(t.data)));
        console.log(
            string.concat("  domainHash:  ", vm.toString(SafeTxHash._domainSeparator(block.chainid, address(safe))))
        );
        console.log(string.concat("  messageHash: ", vm.toString(SafeTxHash._structHash(t))));
        console.log(string.concat("  safeTxHash:  ", vm.toString(safeTxHash)));
        console.log("A signing device that shows any other safeTxHash is signing something else: stop.");
        console.log(
            "The Safe UI proposes at the next nonce after any queued transaction. If one is queued, rebuild with"
        );
        console.log(string.concat(nonceEnv, " set to the nonce the UI shows."));
        console.log(OutcomeLog._lineFor(action, false));
    }

    function _safeTx(ISafe safe, uint256 nonce, CctActions.Call[] memory calls)
        private
        view
        returns (SafeTxHash.SafeTx memory t)
    {
        (t.to, t.value, t.data, t.operation) = _encode(safe, calls);
        t.nonce = nonce;
    }

    /// @dev The local safeTxHash, required to equal the Safe's own computation.
    function _checkedHash(ISafe safe, SafeTxHash.SafeTx memory t) private view returns (bytes32 safeTxHash) {
        require(
            SafeTxHash._domainSeparator(block.chainid, address(safe)) == safe.domainSeparator(),
            "local domain separator != Safe.domainSeparator"
        );
        safeTxHash = SafeTxHash._compute(block.chainid, address(safe), t);
        require(
            safeTxHash
                == safe.getTransactionHash(
                    t.to, t.value, t.data, t.operation, 0, 0, 0, address(0), address(0), t.nonce
                ),
            "local safeTxHash != Safe.getTransactionHash"
        );
    }

    function _logSafe(ISafe safe) private view {
        address[] memory owners = safe.getOwners();
        console.log(
            string.concat(
                "Safe ",
                vm.toString(address(safe)),
                ": ",
                vm.toString(safe.getThreshold()),
                " of ",
                vm.toString(owners.length)
            )
        );
        for (uint256 i = 0; i < owners.length; i++) {
            console.log(string.concat("  owner ", vm.toString(owners[i])));
        }
    }

    /// @dev Executes the Safe transaction for `calls` on the fork through the real Safe: `threshold`
    ///      owners approve the hash (pranked), then `execTransaction` runs with approved-hash signatures.
    function _execOnFork(ISafe safe, CctActions.Call[] memory calls) internal {
        (address to, uint256 value, bytes memory data, uint8 operation) = _encode(safe, calls);
        uint256 nonce = safe.nonce();
        bytes32 hash = safe.getTransactionHash(to, value, data, operation, 0, 0, 0, address(0), address(0), nonce);

        address[] memory signers = _sortedSigners(safe);
        bytes memory signatures;
        for (uint256 i = 0; i < signers.length; i++) {
            vm.prank(signers[i]);
            safe.approveHash(hash);
            signatures = abi.encodePacked(signatures, bytes32(uint256(uint160(signers[i]))), bytes32(0), uint8(1));
        }
        require(
            safe.execTransaction(to, value, data, operation, 0, 0, 0, address(0), payable(address(0)), signatures),
            "execTransaction returned false"
        );
        require(safe.nonce() == nonce + 1, "Safe nonce did not advance");
    }

    /// @dev Revoking BURN_MINT_ADMIN_ROLE does not take back MINTER_ROLE or BURNER_ROLE it granted.
    function _requireCannotMintOrBurn(CrossChainToken t, address account, string memory who) internal view {
        require(
            !t.hasRole(t.MINTER_ROLE(), account) && !t.hasRole(t.BURNER_ROLE(), account),
            string.concat(who, " holds MINTER_ROLE or BURNER_ROLE")
        );
    }

    /// @dev The first `threshold` owners, ascending: the order `checkSignatures` requires.
    function _sortedSigners(ISafe safe) private view returns (address[] memory signers) {
        address[] memory owners = safe.getOwners();
        signers = new address[](safe.getThreshold());
        for (uint256 i = 0; i < signers.length; i++) {
            signers[i] = owners[i];
        }
        for (uint256 i = 1; i < signers.length; i++) {
            address s = signers[i];
            uint256 j = i;
            while (j > 0 && signers[j - 1] > s) {
                signers[j] = signers[j - 1];
                j--;
            }
            signers[j] = s;
        }
    }
}
