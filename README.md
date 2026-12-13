# VioletFlip — Immutable Onchain Elimination Game on Base

**Half-back elimination coin-flip on Base Mainnet using native USDC and Chainlink VRF v2.5.**

- **Live App:** https://violetflip.com
- **Decentralized IPFS Mirror:** https://gateway.pinata.cloud/ipfs/bafybeife34o5rpbtcdoolyfsbmgafgey7ci7gol6coxn7doon5xrih334q/
- **Core Contract (`VioletFlipCore`):** [`0x2f2534491b9475B7623F50D8eA3924AAEfd79aB0`](https://basescan.org/address/0x2f2534491b9475B7623F50D8eA3924AAEfd79aB0#code) (BaseScan Exact Match Verified)
- **Partner Vault (`VioletFlipReferralVault`):** [`0x5Fd091C08f7CF542E25f94050496941572963289`](https://basescan.org/address/0x5Fd091C08f7CF542E25f94050496941572963289#code) (BaseScan Exact Match Verified)
- **Immutable Rules Hash (`rulesHash`):** `0x4caa51186829d25d48f954fa48b39d1f18ad83fb18f3b465a5abb943d3ced5f6`

---

## Core Mechanics

- **Ticket Price:** Permanently fixed at `5 USDC` (`5000000` in 6-decimal native Base USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`).
- **Epoch Capacity:** `3` to `99` tickets per daily epoch (24h window closing at `00:00:00 UTC`, or early close when full). Fewer than `3` tickets automatically cancels the epoch with a **100% principal refund**.
- **Elimination & 50% Floor:** Each valid VRF-seeded round pairs active tickets deterministically and eliminates half. Every eliminated ticket immediately accrues a **50% refund of its active stake** (`claimRefund(epochId)`), scaling from `$2.50` in Round 1 up to `~$18` (`~3.6x`) in late full-room rounds.
- **Finalist Payout:** The final `2` surviving tickets automatically receive their prize payout directly on epoch finalization — up to **`~8.5x` (`+750%`)** in a full 99-ticket room.
- **Transparent 6% Protocol Fee:** Total protocol fee is permanently `6%`, split `3%` to Treasury A (`VioletFlipReferralVault`) and `3%` to Treasury B.

## Security & Trust Model

- **Non-Upgradeable Contracts:** Neither `VioletFlipCore` nor `VioletFlipReferralVault` uses a proxy or upgradeability pattern. Core game rules, payout formulas, token address, and VRF coordinator are immutable.
- **Zero Admin Custody:** No admin or Safe signer can withdraw player principal, unclaimed refunds, or active epoch balances. `backingConserved()` enforces exact 1:1 USDC solvency on-chain.
- **48-Hour Timelocked Safe 2-of-3 Governance:** Governance (`0x4efFfdC34622E7A2B083a850207aCe8C346131b7`) can only schedule parameter cap adjustments (such as `maxActivePrincipal`) with a mandatory 48-hour on-chain delay (`scheduleConfig` -> `activateConfig`).
- **Exact-Amount Approvals Only:** The official UI and SDK only request exact-amount ERC-20 approvals for the tickets purchased.
- **Client-Side Deterministic Replay:** `verification/replay.js` deterministically recomputes every round, coin flip, elimination refund, and winner payout purely from the epoch's on-chain `seed`, `ticketCount`, and `rulesHash`.

## Permissionless Partner & Game Embeds (T+0 Onchain Rev-Share)

Anyone (creators, communities, Web3 games, Mini Apps) can earn permissionless T+0 onchain USDC rewards via `VioletFlipReferralVault`:

- **Genesis Season Policy:** `100%` of Treasury A (`50%` of total protocol fees) is allocated to referrers & builders: **100% full attribution for 180 days**, transitioning to a **30% lifetime tail** thereafter.
- **Layer 1 — Zero-Code `<iframe>` Embed:**
  ```html
  <iframe
    src="https://violetflip.com/?embed=1&ref=0xYOUR_BASE_WALLET&theme=dark&lang=en"
    width="100%"
    height="640"
    style="border:0;border-radius:16px;"
    allow="clipboard-write"
  ></iframe>
  ```
- **Layer 2 — Lightweight ESM Client SDK (`sdk/violetflip-sdk.js`):**
  ```js
  import { ethers } from 'ethers';
  import { VioletFlipSDK } from 'https://violetflip.com/sdk/violetflip-sdk.js';

  const vf = await VioletFlipSDK.create({ ethers, provider, signer });
  await vf.approveAndBuy(1, { referrer: '0xYOUR_BASE_WALLET' });
  ```
- **Machine-Readable Manifest:** `https://violetflip.com/deployment.json` (CORS enabled).

---

## 繁體中文簡介

**VioletFlip** 是部署於 Base 主網的不可升級鏈上多輪淘汰拋硬幣遊戲（原生 USDC 結算 + Chainlink VRF v2.5 公平隨機數）：

- **每張 `5 USDC`**（每期 `3–99` 張；不足 `3` 張自動流局全額 `100%` 退回）。
- **淘汰保底退一半**：每一輪隨機淘汰一半票券並記賬退還當前餘額的 `50%`（首輪即退 `$2.50`，滿房打進中後輪就算淘汰也能退高達 `~3.6x`）；最終 `2` 位贏家自動直打獎金高達 **`~8.5x`（`+750%`）**。
- **100% 公開獨立復算**：任意玩家皆可透過頁面或 `verification/replay.js` 依鏈上公開 `seed` 獨立驗算每一輪結果。
- **純鏈上 T+0 合作金庫與小遊戲嵌入**：`VioletFlipReferralVault` 創世季將協議總手續費的 `50%`（Treasury A 全額）透過鏈上直記分潤給推廣者與接入廠商（前 180 天滿額 + 180 天後 30% 永久長尾），終局後 T+0 自提 USDC。

---

*Disclaimer: Experimental onchain software deployed on Base Mainnet. Verify all contract addresses and rulesHashes on BaseScan before interacting.*
