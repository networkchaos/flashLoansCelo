// SPDX-License-Identifier: MIT
pragma solidity ^0.8.10;

import "hardhat/console.sol";

import "@uniswap/v2-periphery/contracts/interfaces/IUniswapV2Router02.sol";
import "@uniswap/v3-core/contracts/interfaces/IUniswapV3Factory.sol";
import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";
import "@uniswap/v3-periphery/contracts/libraries/TransferHelper.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { SafeMath } from "@openzeppelin/contracts/utils/math/SafeMath.sol";

contract FlashLoanCelo {
    using SafeERC20 for IERC20;
    using SafeMath for uint256;

    // --- Celo DEX addresses & Uniswap V3 factory/router (mainnet) ---
    // Ubeswap V2 router (UniswapV2 fork on Celo)
    IUniswapV2Router02 constant ubeswapV2 = IUniswapV2Router02(0xE3D8bd6Aed4F159bc8000a9cD47CffDb95F96121);

    // Uniswap V3 SwapRouter (SwapRouter02) on Celo (for V3 style swaps)
    ISwapRouter constant uniswapV3Router = ISwapRouter(0x5615CDAb10dc425a742d643d949a7F474C01abc4);

    // Uniswap V3 Factory on Celo (used to get pool address)
    IUniswapV3Factory constant uniswapV3Factory = IUniswapV3Factory(0xAfE208a311B21f13EF87E33A90049fC17A7acDEc);

    // Celo stable tokens (USDC / USDT) — fixed addresses per Celo docs
    IERC20 private immutable usdc = IERC20(0xcebA9300f2b948710d2653dD7B07f33A8B32118C);
    IERC20 private immutable usdt = IERC20(0x48065fbBE25f71C9282ddf5e1cD6D6A887483D5e);

    // The v3 pool we will use for flash
    IUniswapV3Pool private immutable pool;

    struct FlashCallbackData {
        uint amount0;
        uint amount1;
        address caller;
        address[2] path;
        uint8[3] exchRoute;
        uint24 fee;
    }

    // NOTE: We fix tokens to USDC/USDT on Celo. The constructor only needs the fee tier of the pool.
    constructor(uint24 _fee) {
        // getPool returns address(0) if pool not created — check to avoid mistakes
        address poolAddr = uniswapV3Factory.getPool(address(usdc), address(usdt), _fee);
        require(poolAddr != address(0), "v3 pool not found for USDC/USDT with that fee");
        pool = IUniswapV3Pool(poolAddr);
    }

    // Initiate flash borrow on the pool
    function flashloanRequest(
        address[2] memory _path,
        uint256 _amount0, // USDC amount (token0 by convention)
        uint256 _amount1, // USDT amount (token1)
        uint24 _fee,
        uint8[3] memory _exchRoute
    ) external {
        bytes memory data = abi.encode(
            FlashCallbackData({
                amount0: _amount0,
                amount1: _amount1,
                caller: msg.sender,
                path: _path,
                exchRoute: _exchRoute,
                fee: _fee
            })
        );
        console.log("");
        console.log("Flashloan Pool Address: ", address(pool));
        // calls pool.flash -> pool will send tokens to this contract then call uniswapV3FlashCallback(...)
        IUniswapV3Pool(pool).flash(address(this), _amount0, _amount1, data);
    }

    // UNISWAP V3 FLASH CALLBACK (pool will call this exact function)
    function uniswapV3FlashCallback(
        uint256 fee0,
        uint256 fee1,
        bytes calldata data
    ) external {
        require(msg.sender == address(pool), "not authorized");
        FlashCallbackData memory decoded = abi.decode(data, (FlashCallbackData));

        // Which token was borrowed (token0 vs token1)
        // NOTE: In v3 pool token0/token1 ordering is fixed; using fee0>0 test as you did is fine here.
        IERC20 baseToken = (fee0 > 0) ? usdc : usdt;
        uint256 acquiredAmt = (fee0 > 0) ? decoded.amount0 : decoded.amount1;

        console.log("Fee0: ", fee0);
        console.log("Fee1: ", fee1);
        console.log("baseToken: ", address(baseToken));
        console.log("BORROW: ", acquiredAmt);

        // Trade 1
        acquiredAmt = _place_swap(
            acquiredAmt,
            [address(baseToken), decoded.path[0]],
            decoded.exchRoute[0],
            decoded.fee
        );
        console.log("SWAP1 Token: ", decoded.path[0]);
        console.log("SWAP1 Amount: ", acquiredAmt);

        // Trade 2
        acquiredAmt = _place_swap(
            acquiredAmt,
            [decoded.path[0], decoded.path[1]],
            decoded.exchRoute[1],
            decoded.fee
        );
        console.log("SWAP2 Token: ", decoded.path[1]);
        console.log("SWAP2 Amount: ", acquiredAmt);

        // Trade 3
        acquiredAmt = _place_swap(
            acquiredAmt,
            [decoded.path[1], address(baseToken)],
            decoded.exchRoute[2],
            decoded.fee
        );
        console.log("SWAP3 Token: ", address(baseToken));
        console.log("SWAP3 Amount: ", acquiredAmt);

        // Repay flash loan + send profit to caller
        if (fee0 > 0) {
            // repay pool: amount + fee
            usdc.safeTransfer(address(pool), decoded.amount0 + fee0);
            console.log("USDC Balance after repay: ", usdc.balanceOf(address(this)));
            // send remaining USDC as profit to caller
            uint256 profit0 = usdc.balanceOf(address(this));
            if (profit0 > 0) usdc.safeTransfer(decoded.caller, profit0);
        } else {
            usdt.safeTransfer(address(pool), decoded.amount1 + fee1);
            console.log("USDT Balance after repay: ", usdt.balanceOf(address(this)));
            uint256 profit1 = usdt.balanceOf(address(this));
            if (profit1 > 0) usdt.safeTransfer(decoded.caller, profit1);
        }
    }

    // Swap helper: supports Ubeswap (V2) and Uniswap V3 router
    function _place_swap(
        uint256 _amountIn,
        address[2] memory _tokenPath,
        uint8 _routing, // 0 => V2 (Ubeswap), 1 => V3 (SwapRouter)
        uint24 _v3_fee
    ) private returns (uint256) {
        uint256 deadline = block.timestamp + 30; // short deadline
        uint256 swap_amount_out = 0;

        address;
        path[0] = _tokenPath[0];
        path[1] = _tokenPath[1];

        if (_routing == 0) {
            // V2 (Ubeswap)
            TransferHelper.safeApprove(_tokenPath[0], address(ubeswapV2), _amountIn);
            // swapExactTokensForTokens returns amounts array; [1] is amountOut
            swap_amount_out = ubeswapV2.swapExactTokensForTokens(
                _amountIn,
                0,
                path,
                address(this),
                deadline
            )[1];
        } else {
            // V3 (Uniswap V3 SwapRouter)
            TransferHelper.safeApprove(_tokenPath[0], address(uniswapV3Router), _amountIn);

            ISwapRouter.ExactInputSingleParams memory params = ISwapRouter
                .ExactInputSingleParams({
                    tokenIn: _tokenPath[0],
                    tokenOut: _tokenPath[1],
                    fee: _v3_fee,
                    recipient: address(this),
                    deadline: block.timestamp,
                    amountIn: _amountIn,
                    amountOutMinimum: 0,
                    sqrtPriceLimitX96: 0
                });
            swap_amount_out = uniswapV3Router.exactInputSingle(params);
        }
        return swap_amount_out;
    }
}
