# V2 Router Multihop Swap (Contract Guide)

This note is for contracts (not frontends) that need to 1) quote a multi-hop swap and 2) execute it through the V2 `Router`. Routes can span any approved factory and can mix stable/volatile pools.

## Route shape
- `Route { from, to, stable, factory }`
  - `from`/`to`: token addresses for this hop (ordered in execution order).
  - `stable`: `true` = stable pool, `false` = volatile pool.
  - `factory`: pool factory for the hop; use `address(0)` to default to `Router.defaultFactory`.
- A multi-hop path is an ordered `Route[]`. The router derives each pool with `poolFor(from, to, stable, factory)` and chains the outputs.

## Quoting a multi-hop swap (view-only)
1) Build the `Route[]` representing your path.
2) Call `getAmountsOut(amountIn, routes)`.
3) The returned array length is `routes.length + 1`; the final output is at index `routes.length`.

Example (tokenIn → WETH → USDC):
```solidity
IRouter.Route[] memory routes = new IRouter.Route[](2);
routes[0] = IRouter.Route({ from: tokenIn, to: address(weth), stable: false, factory: address(0) });
routes[1] = IRouter.Route({ from: address(weth), to: usdc, stable: true, factory: address(0) });
uint256[] memory amounts = router.getAmountsOut(amountIn, routes);
uint256 quotedOut = amounts[amounts.length - 1];
```

## Executing a multi-hop swap (exact-in)
1) Ensure the caller has approved the router to spend `amountIn` of `routes[0].from` (ERC20 flow).  
2) Compute `amountOutMin` from the quote with your slippage buffer.  
3) Call the router with the same `Route[]` you used for quoting:
```solidity
uint256 deadline = block.timestamp + 300; // 5 minutes
uint256[] memory amounts = router.swapExactTokensForTokens(
    amountIn,
    amountOutMin,
    routes,
    recipient,
    deadline
);
uint256 received = amounts[amounts.length - 1];
```
- ETH → token: first hop `from` must be `WETH`; use `swapExactETHForTokens{value: amountIn}`.  
- Token → ETH: last hop `to` must be `WETH`; use `swapExactTokensForETH`, which unwraps to native ETH.  
- Fee-on-transfer tokens: use the `SupportingFeeOnTransferTokens` variants; they enforce `amountOutMin` by comparing balances of the final recipient.

## Minimal Router ABI for quoting + execution
```json
[
  {
    "type": "function",
    "stateMutability": "view",
    "name": "getAmountsOut",
    "inputs": [
      { "name": "amountIn", "type": "uint256" },
      {
        "name": "routes",
        "type": "tuple[]",
        "components": [
          { "name": "from", "type": "address" },
          { "name": "to", "type": "address" },
          { "name": "stable", "type": "bool" },
          { "name": "factory", "type": "address" }
        ]
      }
    ],
    "outputs": [{ "name": "amounts", "type": "uint256[]" }]
  },
  {
    "type": "function",
    "stateMutability": "nonpayable",
    "name": "swapExactTokensForTokens",
    "inputs": [
      { "name": "amountIn", "type": "uint256" },
      { "name": "amountOutMin", "type": "uint256" },
      {
        "name": "routes",
        "type": "tuple[]",
        "components": [
          { "name": "from", "type": "address" },
          { "name": "to", "type": "address" },
          { "name": "stable", "type": "bool" },
          { "name": "factory", "type": "address" }
        ]
      },
      { "name": "to", "type": "address" },
      { "name": "deadline", "type": "uint256" }
    ],
    "outputs": [{ "name": "amounts", "type": "uint256[]" }]
  },
  {
    "type": "function",
    "stateMutability": "payable",
    "name": "swapExactETHForTokens",
    "inputs": [
      { "name": "amountOutMin", "type": "uint256" },
      {
        "name": "routes",
        "type": "tuple[]",
        "components": [
          { "name": "from", "type": "address" },
          { "name": "to", "type": "address" },
          { "name": "stable", "type": "bool" },
          { "name": "factory", "type": "address" }
        ]
      },
      { "name": "to", "type": "address" },
      { "name": "deadline", "type": "uint256" }
    ],
    "outputs": [{ "name": "amounts", "type": "uint256[]" }]
  },
  {
    "type": "function",
    "stateMutability": "nonpayable",
    "name": "swapExactTokensForETH",
    "inputs": [
      { "name": "amountIn", "type": "uint256" },
      { "name": "amountOutMin", "type": "uint256" },
      {
        "name": "routes",
        "type": "tuple[]",
        "components": [
          { "name": "from", "type": "address" },
          { "name": "to", "type": "address" },
          { "name": "stable", "type": "bool" },
          { "name": "factory", "type": "address" }
        ]
      },
      { "name": "to", "type": "address" },
      { "name": "deadline", "type": "uint256" }
    ],
    "outputs": [{ "name": "amounts", "type": "uint256[]" }]
  }
]
```
- Reuse the same `Route` component for all swap calls. Include the fee-on-transfer variants if needed.  
- For ETH flows, remember the WETH constraint on the first/last hop and supply `msg.value` accordingly.
