// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @dev Interface for the InboundForwarder: receives a CCTP v2 message on Injective EVM, which mints USDC to the
 *      forwarder, and sends it onward through the Injective IBC precompile in the same transaction.
 */
interface IInboundForwarder {
    /// @notice Distinguishes the two refund situations recorded by the Refunded event.
    enum RefundKind {
        MintTime, // mintAndRefund: minted then immediately refunded (never routed)
        PostRoute // refund()/refund(amount): sweeping funds left on the forwarder after a route attempt
    }

    // ── Errors ──
    error ZeroAddress();
    error EmptyRoute(); // initialize: empty destinationChainId/destinationReceiver
    error EmptyHookRoute(); // mintAndRoute: decoded hookData has empty channelId/receiver
    error NotOperator();
    error Reentrancy();
    error NativeNotAccepted();
    error ReceiveFailed(); // transmitter.receiveMessage returned false
    error NothingMinted(); // balance delta after receiveMessage was zero
    error WrongDestination(); // message.destinationDomain != INJECTIVE_DOMAIN
    error WrongRecipient(); // burn.mintRecipient != address(this)
    error ZeroAmount();
    error MissingBalance(); // refund amount exceeds current balance

    // ── Events ──
    /// @notice Emitted after a successful precompile transfer, carrying the arguments it was called with.
    ///         (sourceChannel, sequence) identifies the IBC packet; sourceNonce is the CCTP message it came from.
    ///         topic0 = keccak256("IBCTransferSent(bytes32,uint64,string,string,address,uint256,uint64,string)")
    event IBCTransferSent(
        bytes32 indexed sourceNonce,
        uint64 indexed sequence,
        string sourceChannel,
        string receiver,
        address token,
        uint256 amount,
        uint64 timeoutTimestamp,
        string memo
    );

    /// @notice Accounting signal for refunds. Distinct from IBCTransferSent so a refund is never conflated with
    ///         a transfer.
    event Refunded(bytes32 indexed sourceNonce, address indexed to, uint256 amount, RefundKind kind);

    // ── State-changing (operator-only) ──
    function mintAndRoute(bytes calldata message, bytes calldata attestation) external;
    function mintAndRefund(bytes calldata message, bytes calldata attestation) external;
    function refund() external;
    function refund(uint256 amount) external;

    // ── Views ──
    function getRoute()
        external
        view
        returns (
            address sender,
            string memory destinationChainId,
            string memory destinationReceiver,
            address refundRecipient
        );
}
