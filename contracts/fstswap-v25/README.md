# FstSwap V2.5 主网合约

网络为 BNB Smart Chain 主网，Chain ID 为 `56`。下列五个地址的部署字节码和运行字节码已在 Sourcify 通过 Exact Match 验证。Solidity 源码采用 MIT 许可证。

| 合约 | 主网地址 | 源码 | Sourcify |
| --- | --- | --- | --- |
| 聚合 Router `FstSwap` | `0x199a46aAC90f4408B16142eF15948c8F4b46Fd99` | [FstSwap.sol](src/FstSwap.sol) | [验证记录](https://repo.sourcify.dev/56/0x199a46aAC90f4408B16142eF15948c8F4b46Fd99) |
| 线性执行器 `FstLinearExecutor` | `0xd741DB0cB8d09f562c29ebB7DF687BB4C3074952` | [FstSwap.sol](src/FstSwap.sol) | [验证记录](https://repo.sourcify.dev/56/0xd741DB0cB8d09f562c29ebB7DF687BB4C3074952) |
| FstSwap V2 适配器 `FstSwapAdapter56` | `0x65BbfD65239D07f05bef64ADb30DB35A4d3EcF20` | [FstSwapAdapter56.sol](../fstswap-v21/src/FstSwapAdapter56.sol) | [验证记录](https://repo.sourcify.dev/56/0x65BbfD65239D07f05bef64ADb30DB35A4d3EcF20) |
| PancakeSwap V2 适配器 `PancakeAdapter56` | `0x644e66cdE3A081c4124bd49D1498Fe6128AE24E7` | [PancakeAdapter56.sol](../fstswap-v21/src/PancakeAdapter56.sol) | [验证记录](https://repo.sourcify.dev/56/0x644e66cdE3A081c4124bd49D1498Fe6128AE24E7) |
| PancakeSwap V3 适配器 `PancakeV3Adapter` | `0x2a5182AA5D50BbE9199eb56B6268E59679B02160` | [PancakeV3Adapter.sol](src/PancakeV3Adapter.sol) | [验证记录](https://repo.sourcify.dev/56/0x2a5182AA5D50BbE9199eb56B6268E59679B02160) |

验证编译器为 `0.8.26+commit.8a97fa7a`，启用了 `viaIR` 和优化器（100 次），EVM 目标为 `paris`。Sourcify 的验证记录提供完整源码和原始编译配置。依赖源码位于仓库的 [OpenZeppelin 目录](../v10/lib/openzeppelin-contracts)。
