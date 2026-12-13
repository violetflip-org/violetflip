/**
 * VioletFlip Permissionless Client SDK (Zero-Contact Self-Serve Integration)
 * Docs & Embed Generator: https://violetflip.com (Click "Partner" -> "Games & Builders")
 *
 * Non-custodial by design: players always sign with their own wallet so 50% safety-net refunds
 * and finalist prizes settle directly to the player while T+0 referral fees settle on-chain to
 * your studio wallet via VioletFlipReferralVault.
 */

export const DEFAULT_ORIGIN = 'https://violetflip.com';

export const CORE_MINIMAL_ABI = [
  'function getSystemStatus() view returns (tuple(uint256 chainId, uint256 ticketPrice, uint256 sellingEpochId, bool admissionBlocked, bool admissionPaused, bool hasStall, uint256 pauseCycle, uint256 pendingCount, uint256 activePrincipal, uint256 maxActivePrincipal, uint256 configVersion, bool hasPendingConfig))',
  'function getEpoch(uint256 epochId) view returns (tuple(uint256 id, uint256 price, uint256 dayId, uint8 status, bytes32 rulesHash, uint256 configVersion, bytes32 configHash, address treasuryA, address treasuryB, uint256 vrfSubscriptionId, bytes32 vrfKeyHash, uint32 vrfCallbackGasLimit, uint16 vrfRequestConfirmations, bool vrfNativePayment, uint64 openedAt, uint64 closesAt, uint64 salesCutoff, uint64 lockedAt, uint64 requestDeadline, uint64 requestedAt, uint64 seedDeadline, uint256 requestId, bool requestIssued, bool seedReady, uint256 seed, bool oracleStallFlagged, uint64 stallFlaggedAt, uint8 cancelReason, uint16 totalTickets, uint16 liveTickets, uint256 nextAttemptId, uint256 validRoundCount, uint256 invalidAttemptCount))',
  'function buyAmount(uint256 expectedEpochId, uint256 amount, uint64 deadline, bytes32 expectedRulesHash) returns (uint256)',
  'function claimRefund(uint256 epochId) returns (uint256)',
  'function getClaimable(uint256 epochId, address beneficiary) view returns (tuple(uint256 accrued, uint256 paid, uint256 outstanding) refund, tuple(uint256 accrued, uint256 paid, uint256 outstanding) prize, tuple(uint256 accrued, uint256 paid, uint256 outstanding) fee)',
];

export const VAULT_MINIMAL_ABI = [
  'function bind(address referrer)',
  'function claim() returns (uint256)',
  'function getPolicy() view returns (tuple(uint16 seasonShareBps, uint64 fullWindowSeconds, uint16 tailRateBps))',
  'function getPlayerBinding(address player) view returns (address referrer, uint64 boundTimestamp, bool isBound)',
  'function getReferrerStats(address referrer) view returns (uint256 claimableAmount, uint256 earnedTotal, uint256 claimedTotal, uint32 referredUsers, uint16 effectiveShareBps)',
];

export const ERC20_MINIMAL_ABI = [
  'function balanceOf(address owner) view returns (uint256)',
  'function allowance(address owner, address spender) view returns (uint256)',
  'function approve(address spender, uint256 amount) returns (bool)',
];

/**
 * Layer 1: Build a zero-code compact iframe embed URL for any Web3 game or Mini App.
 */
export function buildEmbedUrl({
  referrer,
  theme = 'dark',
  lang = 'en',
  origin = DEFAULT_ORIGIN,
} = {}) {
  const url = new URL(origin);
  url.searchParams.set('embed', '1');
  if (referrer && /^0x[0-9a-fA-F]{40}$/.test(referrer)) {
    url.searchParams.set('ref', referrer);
  }
  if (theme === 'light' || theme === 'dark') url.searchParams.set('theme', theme);
  if (lang) url.searchParams.set('lang', lang);
  return url.toString();
}

/**
 * Listen to read-only lifecycle events emitted by an embedded VioletFlip iframe
 * (violetflip:ready | violetflip:epoch | violetflip:bound | violetflip:bought).
 */
export function listenEmbedEvents(callback, allowedOrigin = DEFAULT_ORIGIN) {
  const handler = (event) => {
    if (allowedOrigin && event.origin !== allowedOrigin) return;
    const data = event.data;
    if (!data || typeof data !== 'object' || typeof data.type !== 'string' || !data.type.startsWith('violetflip:')) {
      return;
    }
    callback(data);
  };
  window.addEventListener('message', handler);
  return () => window.removeEventListener('message', handler);
}

/**
 * Fetch the live machine-readable contract manifest (CORS enabled).
 */
export async function fetchManifest(origin = DEFAULT_ORIGIN) {
  const res = await fetch(`${origin.replace(/\/$/, '')}/deployment.json`, { cache: 'no-store' });
  if (!res.ok) throw new Error(`Failed to fetch VioletFlip manifest (${res.status})`);
  return res.json();
}

/**
 * Layer 2: Thin ethers v6 client wrapper for custom native game UIs.
 * Pass your own `ethers` module (e.g. `import { ethers } from 'ethers'`).
 */
export class VioletFlipSDK {
  constructor({ ethers, manifest, provider = null, signer = null }) {
    if (!ethers || !manifest) throw new Error('VioletFlipSDK requires { ethers, manifest }');
    this.ethers = ethers;
    this.manifest = manifest;
    this.provider = provider || new ethers.JsonRpcProvider(manifest.rpcUrl);
    this.signer = signer;
  }

  static async create({ ethers, origin = DEFAULT_ORIGIN, provider = null, signer = null }) {
    const manifest = await fetchManifest(origin);
    return new VioletFlipSDK({ ethers, manifest, provider, signer });
  }

  _core(runner) {
    return new this.ethers.Contract(this.manifest.coreAddress, CORE_MINIMAL_ABI, runner);
  }

  _usdc(runner) {
    return new this.ethers.Contract(this.manifest.token, ERC20_MINIMAL_ABI, runner);
  }

  _vault(runner) {
    const addr = this.manifest.referralVaultAddress;
    if (!addr || !/^0x[0-9a-fA-F]{40}$/.test(addr)) {
      throw new Error('ReferralVault is not active in deployment.json yet.');
    }
    return new this.ethers.Contract(addr, VAULT_MINIMAL_ABI, runner);
  }

  async getLiveEpoch() {
    const core = this._core(this.provider);
    const status = await core.getSystemStatus();
    const sellingId = Number(status.sellingEpochId);
    const epoch = sellingId > 0 ? await core.getEpoch(sellingId) : null;
    return {
      chainId: Number(status.chainId),
      ticketPrice: status.ticketPrice,
      sellingEpochId: sellingId,
      admissionBlocked: status.admissionBlocked,
      totalTickets: epoch ? Number(epoch.totalTickets) : 0,
      seatsLeft: epoch ? 99 - Number(epoch.totalTickets) : 99,
      closesAt: epoch ? Number(epoch.closesAt) : 0,
      status: epoch ? Number(epoch.status) : 0,
    };
  }

  async getPartnerInfo(partnerAddress) {
    const vault = this._vault(this.provider);
    const [policy, stats] = await Promise.all([
      vault.getPolicy(),
      vault.getReferrerStats(partnerAddress),
    ]);
    return {
      policy: {
        seasonShareBps: Number(policy.seasonShareBps),
        fullWindowSeconds: Number(policy.fullWindowSeconds),
        tailRateBps: Number(policy.tailRateBps),
      },
      claimableUsdc: stats.claimableAmount,
      totalEarnedUsdc: stats.earnedTotal,
      totalClaimedUsdc: stats.claimedTotal,
      referredUsers: Number(stats.referredUsers),
      effectiveShareBps: Number(stats.effectiveShareBps),
    };
  }

  async bindReferrer(partnerAddress, signer = this.signer) {
    if (!signer) throw new Error('Signer required');
    const vault = this._vault(signer);
    const player = await signer.getAddress();
    const binding = await vault.getPlayerBinding(player);
    if (binding.isBound) return { alreadyBound: true, referrer: binding.referrer };
    const tx = await vault.bind(partnerAddress);
    const receipt = await tx.wait();
    return { alreadyBound: false, txHash: receipt.hash, referrer: partnerAddress };
  }

  async approveAndBuy(ticketCount, { signer = this.signer, referrer = null, deadlineSec = 600 } = {}) {
    if (!signer) throw new Error('Signer required');
    if (!Number.isInteger(ticketCount) || ticketCount < 1 || ticketCount > 20) {
      throw new Error('ticketCount must be an integer between 1 and 20');
    }
    const player = await signer.getAddress();
    if (referrer && this.manifest.referralVaultAddress) {
      await this.bindReferrer(referrer, signer);
    }
    const live = await this.getLiveEpoch();
    if (live.sellingEpochId === 0 || live.status !== 1) throw new Error('No open epoch available');
    const totalAmount = BigInt(ticketCount) * BigInt(live.ticketPrice);
    const usdc = this._usdc(signer);
    const allowance = await usdc.allowance(player, this.manifest.coreAddress);
    if (allowance < totalAmount) {
      const approveTx = await usdc.approve(this.manifest.coreAddress, totalAmount);
      await approveTx.wait();
    }
    const deadline = BigInt(Math.floor(Date.now() / 1000) + deadlineSec);
    const core = this._core(signer);
    const tx = await core.buyAmount(BigInt(live.sellingEpochId), totalAmount, deadline, this.manifest.rulesHash);
    return tx.wait();
  }

  async claimRefund(epochId, signer = this.signer) {
    if (!signer) throw new Error('Signer required');
    const tx = await this._core(signer).claimRefund(BigInt(epochId));
    return tx.wait();
  }

  async claimPartnerRewards(signer = this.signer) {
    if (!signer) throw new Error('Signer required');
    const tx = await this._vault(signer).claim();
    return tx.wait();
  }
}
