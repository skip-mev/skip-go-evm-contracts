// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/proxy/beacon/UpgradeableBeacon.sol";

import "../script/UpgradeTransitHook.s.sol";

// Design DH-10: the hook upgrade against LIVE Avalanche PROD state. Skipped unless FORK_RPC_AVALANCHE is set.
// Attestations cannot be forged on a fork, so only the mint is stubbed; the burn goes to Circle's real
// TokenMessengerV2, which proves depositForBurnWithHook accepts what the forwarder sends.

interface IFiatToken {
    function masterMinter() external view returns (address);
    function configureMinter(address minter, uint256 allowance) external returns (bool);
    function mint(address to, uint256 amount) external returns (bool);
}

/// @dev forge 1.x cheatcode missing from this repo's pinned forge-std Vm interface.
interface IGasSnapshot {
    function snapshotGasLastCall(string calldata name) external returns (uint256);
}

/// @dev Etched over the v1 transmitter: mints the message's amount to its mintRecipient, as the real one would.
contract MintStub {
    function receiveMessage(bytes calldata message, bytes calldata) external returns (bool) {
        address to = address(uint160(uint256(bytes32(message[152:184]))));
        return IFiatToken(USDC_AVALANCHE).mint(to, uint256(bytes32(message[184:216])));
    }
}

contract ProdHookScript is UpgradeTransitHookScript {
    function _isDevEnv() internal pure override returns (bool) {
        return false;
    }
}

contract TransitForkInvariantsTest is Test {
    address constant EXECUTOR = 0xF9701898e7a543028d47A3913BC191CaE7371334;
    address constant FACTORY = 0x62FbB2745A293c5E5A3115961b4DE69c2D524FFb;
    address constant OWNER = 0xc64b438C822a568557a14c2DAa5db8783464f1E9;
    /// @dev A PROD forwarder created before this upgrade (transit-mainnet-first-run).
    address constant LIVE_FWD = 0xa04e62734c31FA47F743Be0476529007ACa18012;
    uint256 constant AMOUNT = 1_000_000;

    bool forked;
    uint64 nonce;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_AVALANCHE", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;
    }

    /// @dev Pranks cannot coexist with the script's startBroadcast, so take ownership on the fork and be the
    ///      broadcaster ourselves.
    function _upgrade() internal {
        vm.startPrank(OWNER);
        TransitExecutor(EXECUTOR).transferOwnership(address(this));
        TransitForwarderFactory(FACTORY).transferOwnership(address(this));
        vm.stopPrank();
        TransitExecutor(EXECUTOR).acceptOwnership();
        TransitForwarderFactory(FACTORY).acceptOwnership();

        new ProdHookScript().upgradeSequence(EXECUTOR, FACTORY);
    }

    function _stubMint() internal {
        vm.etch(TRANSMITTER_AVALANCHE, type(MintStub).runtimeCode);
        // FiatToken packs balances, so deal() cannot write them; make the stub a minter instead.
        vm.prank(IFiatToken(USDC_AVALANCHE).masterMinter());
        IFiatToken(USDC_AVALANCHE).configureMinter(TRANSMITTER_AVALANCHE, 10 * AMOUNT);
    }

    function _message(address mintRecipient) internal returns (bytes memory) {
        nonce++;
        return abi.encodePacked(
            abi.encodePacked(uint32(0), uint32(4), AVALANCHE_CCTP_DOMAIN, nonce, bytes32(0), bytes32(0), bytes32(0)),
            abi.encodePacked(
                uint32(0), bytes32(uint256(0x5011)), bytes32(uint256(uint160(mintRecipient))), AMOUNT, bytes32(0)
            )
        );
    }

    function test_Fork_UpgradeKeepsLiveStateAndBothPathsBurnForReal() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        TransitForwarderFactory factory = TransitForwarderFactory(FACTORY);
        (address s, uint32 d, bytes32 r) = TransitForwarder(payable(LIVE_FWD)).getRoute();
        assertEq(factory.getForwarderAddress(s, d, r), LIVE_FWD, "precondition: the live route resolves");

        _upgrade();

        // ① state of a pre-upgrade forwarder is untouched, and it is a legacy route
        (address s2, uint32 d2, bytes32 r2) = TransitForwarder(payable(LIVE_FWD)).getRoute();
        assertTrue(s2 == s && d2 == d && r2 == r, "live route moved");
        assertEq(TransitForwarder(payable(LIVE_FWD)).hookDataHash(), bytes32(0));
        // ② legacy address space unchanged, ③ versions
        assertEq(factory.getForwarderAddress(s, d, r), LIVE_FWD);
        assertEq(TransitExecutor(EXECUTOR).version(), 3);
        assertEq(TransitForwarder(payable(UpgradeableBeacon(factory.beacon()).implementation())).version(), 3);
        assertEq(factory.version(), 2);

        _stubMint();
        address operator = TransitExecutor(EXECUTOR).operator();

        // Legacy path on the pre-upgrade forwarder, burned by the real messenger.
        vm.prank(operator);
        TransitExecutor(EXECUTOR)
            .executeTransit(_message(LIVE_FWD), "", s, d, r, 0, 2000, bytes32(uint256(uint160(OWNER))));
        // Real-messenger fee-quote inputs (FR-S10). The mint is stubbed, so these are lower bounds.
        IGasSnapshot(address(vm)).snapshotGasLastCall("fork_legacy_executeTransit");
        assertEq(IERC20(USDC_AVALANCHE).balanceOf(LIVE_FWD), 0, "legacy burn must consume the mint");

        // ④ Hook path: created on first use, burned with hookData by the real messenger.
        bytes memory hookData = abi.encode(address(1), abi.encode("channel-0", "dydx1receiver", bytes("")));
        bytes32 inbound = bytes32(uint256(0x1B0F));
        address hookFwd = factory.getForwarderAddressWithHook(s, INJECTIVE_CCTP_DOMAIN, inbound, keccak256(hookData));
        vm.prank(operator);
        TransitExecutor(EXECUTOR)
            .executeTransitWithHook(_message(hookFwd), "", s, INJECTIVE_CCTP_DOMAIN, inbound, hookData, 0, 2000);
        IGasSnapshot(address(vm)).snapshotGasLastCall("fork_hook_executeTransitWithHook_firstUse");
        assertGt(hookFwd.code.length, 0);
        assertEq(IERC20(USDC_AVALANCHE).balanceOf(hookFwd), 0, "hook burn must consume the mint");

        vm.prank(operator);
        TransitExecutor(EXECUTOR)
            .executeTransitWithHook(_message(hookFwd), "", s, INJECTIVE_CCTP_DOMAIN, inbound, hookData, 0, 2000);
        IGasSnapshot(address(vm)).snapshotGasLastCall("fork_hook_executeTransitWithHook_reuse");
    }
}
