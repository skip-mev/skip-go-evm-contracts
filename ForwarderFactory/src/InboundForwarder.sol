// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "openzeppelin-contracts/proxy/utils/Initializable.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";

import {IReceiver} from "./interfaces/IReceiver.sol";
import {IInboundForwarder} from "./interfaces/IInboundForwarder.sol";
import {IIBCModule} from "./interfaces/IIBCModule.sol";
import {CCTPV2Message} from "./libraries/CCTPV2Message.sol";

/**
 * @title InboundForwarder
 * @notice Per-route inbound conduit (logic impl behind a BeaconProxy), bound to the *final intent*
 *         (sender, destinationChainId, destinationReceiver). Receives a CCTP v2 message, which mints USDC to this
 *         address.
 *
 *         mintAndRoute mints and sends the minted amount onward through the Injective IBC precompile in the same
 *         transaction; a precompile failure reverts the whole call, mint included, so the CCTP nonce stays usable.
 *
 *         Routing model v2: the address commits to the stable final intent; the volatile per-transfer route
 *         (channelId, receiver, memo) rides in attestation-backed hookData and is decoded here (D-2/D-3).
 *         destinationChainId/destinationReceiver never appear in the CCTP message, so destination integrity is
 *         pure-trust on the source burner (D-1) — the attestation only prevents hookData redirection.
 * @dev config (usdc/transmitter/operator/INJECTIVE_DOMAIN) is impl immutable and shared by all instances (rotated in
 *      bulk via a beacon upgrade). Per-route values live in proxy storage. All entry points are operator-only and
 *      non-reentrant.
 */
contract InboundForwarder is IInboundForwarder, Initializable {
    using SafeERC20 for IERC20;
    using CCTPV2Message for bytes;

    // ── deploy-fixed constants (build-time) ──
    /// @notice Injective ICS-20 transfer precompile (chain-fixed address).
    address public constant IBC_PRECOMPILE = 0x0000000000000000000000000000000000000069;

    // ── config (impl immutable, shared by all instances; injected by Deployment) ──
    IERC20 public immutable usdc;
    IReceiver public immutable transmitter; // CCTP v2 MessageTransmitter
    address public immutable operator; // single trusted entity
    uint32 public immutable INJECTIVE_DOMAIN; // CCTP destination domain (binding check)

    // ── per-route (proxy storage; salt inputs = the stable final intent) ──
    address public sender; // route key #1 — namespace, not a verified claim (see _validateBinding)
    string public destinationChainId; // final destination chain id (route key #2 · address-engraved)
    string public destinationReceiver; // final-hop recipient        (route key #3 · address-engraved)
    /// @notice Refund sink for both mintAndRefund and refund(). Fixed to `sender` at initialize and never writable
    ///         afterwards (D-20). Note this is the route's `sender`, not the burn's actual depositor — those can
    ///         differ now that messageSender is unbound, so a refund follows the route, not the origin.
    address public refundRecipient;

    uint256 private _reentrant;
    // append-only: add new state variables before __gap and shrink __gap (never prepend).
    uint256[48] private __gap;

    modifier nonReentrant() {
        if (_reentrant == 1) revert Reentrancy();
        _reentrant = 1;
        _;
        _reentrant = 0;
    }

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    constructor(address usdc_, address transmitter_, address operator_, uint32 injectiveDomain_) {
        if (usdc_ == address(0) || transmitter_ == address(0) || operator_ == address(0)) revert ZeroAddress();
        usdc = IERC20(usdc_);
        transmitter = IReceiver(transmitter_);
        operator = operator_;
        INJECTIVE_DOMAIN = injectiveDomain_;
        _disableInitializers();
    }

    /// @notice Called once by the factory right after deployment to inject the route identity values.
    function initialize(address _sender, string calldata _destinationChainId, string calldata _destinationReceiver)
        external
        initializer
    {
        if (_sender == address(0)) revert ZeroAddress();
        if (bytes(_destinationChainId).length == 0 || bytes(_destinationReceiver).length == 0) revert EmptyRoute();
        sender = _sender;
        destinationChainId = _destinationChainId;
        destinationReceiver = _destinationReceiver;
        refundRecipient = _sender; // fixed to sender (D-20); no setter exists
    }

    function version() external pure virtual returns (uint256) {
        return 3;
    }

    /// @notice Mint via CCTP and send the minted amount onward over IBC through the precompile.
    /// @dev Only the minted delta moves, so a balance left from earlier refunds is untouched. A later ack error or
    ///      timeout refunds to this forwarder (the packet sender) and is recovered with refund().
    function mintAndRoute(bytes calldata message, bytes calldata attestation) external onlyOperator nonReentrant {
        uint256 minted = _receiveAndValidate(message, attestation);

        // Per-transfer IBC route comes from the attestation-backed hookData (D-2), not proxy storage.
        (string memory channelId, string memory receiver, bytes memory memo) = _decodeHook(message._getHookData());
        // IBC timeout_timestamp is unix nanoseconds (uint64), computed on-chain rather than taken from hookData.
        // block.timestamp * 1e9 ≈ 1.78e18 today, well under uint64 max (~1.84e19) until ~year 2554.
        uint64 timeout = uint64((block.timestamp + 1 days) * 1e9);

        // Revert propagates on purpose: it rolls back the mint and keeps the CCTP nonce reusable. The return value
        // must be decoded — that is what makes a call to a codeless (inactive) precompile revert instead of passing.
        uint64 sequence = IIBCModule(IBC_PRECOMPILE)
            .transfer(channelId, receiver, address(usdc), minted, IIBCModule.TimeoutHeight(0, 0), timeout, string(memo));

        emit IBCTransferSent(
            message._getNonce(), sequence, channelId, receiver, address(usdc), minted, timeout, string(memo)
        );
    }

    /// @notice Mint and immediately return the funds to refundRecipient, skipping the route entirely.
    function mintAndRefund(bytes calldata message, bytes calldata attestation) external onlyOperator nonReentrant {
        uint256 minted = _receiveAndValidate(message, attestation);
        address to = refundRecipient;
        usdc.safeTransfer(to, minted);
        emit Refunded(message._getNonce(), to, minted, RefundKind.MintTime);
    }

    /// @notice Sweep the forwarder's whole USDC balance to refundRecipient: IBC ack-error/timeout refunds, which
    ///         arrive as an ERC20-paired bank coin (G5), plus anything parked by pre-precompile mintAndRoute calls.
    ///         Not tied to a CCTP message, hence sourceNonce 0.
    function refund() external onlyOperator nonReentrant {
        uint256 bal = usdc.balanceOf(address(this));
        if (bal == 0) revert ZeroAmount();
        _refund(bal);
    }

    /// @notice Refund a specific amount.
    function refund(uint256 amount) external onlyOperator nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (usdc.balanceOf(address(this)) < amount) revert MissingBalance();
        _refund(amount);
    }

    /// @dev Shared refund core — prevents drift between the two entry points.
    function _refund(uint256 amount) private {
        address to = refundRecipient;
        usdc.safeTransfer(to, amount);
        emit Refunded(bytes32(0), to, amount, RefundKind.PostRoute);
    }

    function getRoute() external view returns (address, string memory, string memory, address) {
        return (sender, destinationChainId, destinationReceiver, refundRecipient);
    }

    // ── internal (CCTP v2 message handling) ──

    /// @dev Validate the route binding, run receiveMessage, and return the minted balance delta.
    function _receiveAndValidate(bytes calldata message, bytes calldata attestation) internal returns (uint256 minted) {
        _validateBinding(message);
        uint256 balBefore = usdc.balanceOf(address(this));
        if (!transmitter.receiveMessage(message, attestation)) revert ReceiveFailed();
        minted = usdc.balanceOf(address(this)) - balBefore;
        if (minted == 0) revert NothingMinted();
    }

    /// @dev G4 binding: the message must mint to THIS forwarder, on the Injective domain. mintRecipient ==
    ///      address(this) — itself CREATE2(salt(sender, destinationChainId, destinationReceiver)) — is what commits
    ///      the final intent and keeps a message on its route.
    ///
    ///      burn.messageSender is deliberately NOT compared against `sender`. It is bytes32, and non-EVM source
    ///      domains (Solana, Sui, Aptos) use all 32 bytes, so matching it against a 20-byte address would reject
    ///      every message from them. Dropping it makes `sender` a route key rather than an enforced claim: anyone
    ///      can burn to this forwarder, and those funds follow the route's committed destination. Nothing the route
    ///      owner holds is at risk — the destination is fixed by the address — but provenance is no longer proven
    ///      on-chain, and D-19 (sourceDomain left out of the salt because the sender field covered it) no longer
    ///      has that backstop.
    ///
    ///      ⚠️ Do NOT add a `burnToken == usdc` check. `burnToken` is a SOURCE-domain address, so it can never equal
    ///      this chain's `usdc` and the check would reject every legitimate message. Token identity is already
    ///      enforced more strongly downstream: `_receiveAndValidate` reverts unless THIS chain's balance grew.
    function _validateBinding(bytes calldata message) internal view {
        message.validateLength();
        if (message._getDestinationDomain() != INJECTIVE_DOMAIN) revert WrongDestination();
        if (message._getMintRecipient() != _toBytes32(address(this))) revert WrongRecipient();
    }

    /// @dev Decode the attestation-backed hookData into the per-transfer IBC route (D-2/D-3):
    ///        abi.encode(address relayer, bytes inner), inner = abi.encode(string channelId, string receiver, bytes memo)
    ///      receiver is the NEXT hop (a PFM intermediate under multi-hop), generally not destinationReceiver.
    ///
    ///      `relayer` is a discovery tag the off-chain monitor filters burns by — read and dropped, never validated
    ///      or stored. Malformed input reverts inside abi.decode, rolling the mint back. Attestation-backed, so none
    ///      of it is forgeable by the operator (D-22 ③).
    function _decodeHook(bytes calldata hookData)
        internal
        pure
        returns (string memory channelId, string memory receiver, bytes memory memo)
    {
        // Strip the discovery envelope; `relayer` is monitor-only and deliberately dropped.
        (, bytes memory inner) = abi.decode(hookData, (address, bytes));
        (channelId, receiver, memo) = abi.decode(inner, (string, string, bytes));
        if (bytes(channelId).length == 0 || bytes(receiver).length == 0) revert EmptyHookRoute();
    }

    function _toBytes32(address a) private pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    /// @notice Reject direct native transfers; this forwarder only handles ERC20/bank USDC.
    receive() external payable {
        revert NativeNotAccepted();
    }

    fallback() external payable {
        revert NativeNotAccepted();
    }
}
