// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice PancakeSwap V3 adapter (BSC 56/97, SwapRouter
/// 0x1b81D678ffb9C0263b24A97847620C99d213eB14 — the same address serves both
/// chains). Encapsulates the V3 exactInput format; the path is encoded as
/// tokenIn || fee24 || tokenOut (single-hop). Only the bound aggregator may
/// call; the received amounts are measured from the recipient's balance.
struct V3QuoteParams {
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint24 fee;
    uint160 sqrtPriceLimitX96;
}

struct V3ExactInputSingleParams {
    address tokenIn;
    address tokenOut;
    uint24 fee;
    address recipient;
    uint256 deadline;
    uint256 amountIn;
    uint256 amountOutMinimum;
    uint160 sqrtPriceLimitX96;
}

interface IPancakeV3Router {
    function factory() external view returns(address);
    function exactInputSingle(V3ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

interface IPancakeV3Quoter {
    function quoteExactInputSingle(V3QuoteParams calldata params) external payable returns (uint256 amountOut);
}

interface IPancakeV3Factory {
    function getPool(address tokenIn,address tokenOut,uint24 fee) external view returns(address);
}

interface IPancakeV3Wrapped {
    function withdraw(uint256 amount) external;
}

contract PancakeV3Adapter {
    string public constant VERSION = "2.3.0";
    using SafeERC20 for IERC20;

    address public immutable quoter;
    address public constant ROUTER = 0x1b81D678ffb9C0263b24A97847620C99d213eB14;
    address public immutable aggregator;
    address public immutable weth;

    error Unauthorized();
    error InvalidPath();
    error NoQuote();
    error PartialInput();
    error TransferMismatch();

    constructor(address aggregator_, address weth_, address quoter_) {
        if (quoter_.code.length == 0) revert NoQuote();
        aggregator = aggregator_;
        weth = weth_;
        quoter = quoter_;
    }

    modifier onlyAggregator() {
        if (msg.sender != aggregator) revert Unauthorized();
        _;
    }

    function router() external pure returns (address) { return ROUTER; }
    function wethToken() external view returns (address) { return weth; }
    function supportsExactV3Transfers() external pure returns(bool) { return true; }

    /// @dev Decodes a single-hop path. The factory resolves the encoded fee tier.
    function decodePath(bytes calldata path) public pure returns (address tokenIn, address tokenOut, uint24 fee) {
        if (path.length != 43) revert InvalidPath(); // 20 + 3 + 20
        tokenIn = address(bytes20(path[0:20]));
        fee = uint24(bytes3(path[20:23]));
        tokenOut = address(bytes20(path[23:43]));
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidPath();
    }

    /// @notice V3 quote via the on-chain QuoterV2 (the non-view pool.swap
    /// simulation). This function is itself NON-view: the RPC eth_call runs
    /// the full simulation without broadcasting, and a static context would
    /// revert inside the quoter.
    function quoteExactIn(bytes calldata path, uint256 amountIn) external returns (uint256 amountOut) {
        (address tokenIn, address tokenOut, uint24 fee) = decodePath(path);
        (bool ok, bytes memory ret) = quoter.call(
            abi.encodeCall(IPancakeV3Quoter.quoteExactInputSingle, (V3QuoteParams(tokenIn, tokenOut, amountIn, fee, 0)))
        );
        if (!ok || ret.length < 32) revert NoQuote();
        amountOut = abi.decode(ret, (uint256));
        if (amountOut == 0) revert NoQuote();
    }

    /// @notice Buy with the native BNB: exactInputSingle with the WETH input
    /// then unwraps nothing (the token goes straight to the recipient).
    function executeBuy(bytes calldata path, uint256 minOut, address to, uint256 deadline)
        external payable onlyAggregator returns (uint256 received)
    {
        (address tokenIn, address tokenOut, uint24 fee) = decodePath(path);
        if (tokenIn != weth) revert InvalidPath();
        uint256 nativeBefore = ROUTER.balance;
        received = _swapPool(V3ExactInputSingleParams(tokenIn, tokenOut, fee, to, deadline, msg.value, minOut, 0), msg.value);
        if (ROUTER.balance != nativeBefore) revert PartialInput();
    }

    /// @notice Pull the exact input and unwrap only this swap's WBNB output.
    function executeSell(address payer, bytes calldata path, uint256 amountIn, uint256 minOut, address to, uint256 deadline)
        external onlyAggregator returns (uint256 received)
    {
        (address tokenIn, address tokenOut, uint24 fee) = decodePath(path);
        if (tokenOut != weth) revert InvalidPath();
        received = _swapToken(payer, V3ExactInputSingleParams(tokenIn, tokenOut, fee, address(this), deadline, amountIn, minOut, 0));
        uint256 wrappedBefore = IERC20(weth).balanceOf(address(this));
        uint256 nativeBefore = address(this).balance;
        uint256 recipientBefore = to.balance;
        IPancakeV3Wrapped(weth).withdraw(received);
        if (IERC20(weth).balanceOf(address(this)) != wrappedBefore - received
            || address(this).balance != nativeBefore + received) revert TransferMismatch();
        (bool sent,) = payable(to).call{value: received}("");
        if (!sent || address(this).balance != nativeBefore || to.balance != recipientBefore + received) revert TransferMismatch();
    }

    /// @notice Deliver the exact ERC20 output of one pool to the specified recipient.
    function executeTokenToToken(address payer, bytes calldata path, uint256 amountIn, uint256 minOut, address to, uint256 deadline)
        external onlyAggregator returns (uint256 received)
    {
        (address tokenIn, address tokenOut, uint24 fee) = decodePath(path);
        received = _swapToken(payer, V3ExactInputSingleParams(tokenIn, tokenOut, fee, to, deadline, amountIn, minOut, 0));
    }

    function _swapToken(address payer, V3ExactInputSingleParams memory params) private returns (uint256 received) {
        IERC20 input = IERC20(params.tokenIn);
        uint256 beforePull = input.balanceOf(address(this));
        input.safeTransferFrom(payer, address(this), params.amountIn);
        if (input.balanceOf(address(this)) != beforePull + params.amountIn) revert PartialInput();
        input.forceApprove(ROUTER, params.amountIn);
        received = _swapPool(params, 0);
        input.forceApprove(ROUTER, 0);
        if (input.balanceOf(address(this)) != beforePull) revert PartialInput();
    }

    function _swapPool(V3ExactInputSingleParams memory params, uint256 value) private returns (uint256 received) {
        IPancakeV3Router dex = IPancakeV3Router(ROUTER);
        address pool = IPancakeV3Factory(dex.factory()).getPool(params.tokenIn, params.tokenOut, params.fee);
        if (pool.code.length == 0 || pool == params.recipient) revert InvalidPath();
        IERC20 input = IERC20(params.tokenIn);
        IERC20 output = IERC20(params.tokenOut);
        uint256 beforeInput = input.balanceOf(pool);
        uint256 beforeOutput = output.balanceOf(pool);
        uint256 beforeRecipient = output.balanceOf(params.recipient);
        received = dex.exactInputSingle{value: value}(params);
        if (received == 0 || beforeOutput < received || output.balanceOf(pool) != beforeOutput - received
            || output.balanceOf(params.recipient) != beforeRecipient + received
            || input.balanceOf(pool) != beforeInput + params.amountIn) revert TransferMismatch();
    }

    receive() external payable {}
}
