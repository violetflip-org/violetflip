import { AbiCoder, keccak256, toUtf8Bytes } from 'ethers';

const DOMAIN = keccak256(toUtf8Bytes('VIOLETFLIP_SIDE_V2'));
const coder = AbiCoder.defaultAbiCoder();

/**
 * Exact BigInt derivation matching VioletFlipCore.deriveSide (Solidity abi.encode + keccak256).
 * 0 = HEADS, 1 = TAILS.
 */
export function deriveSide({ chainId, coreAddress, rulesHash, seed, epochId, attemptId, ticketId }) {
  const encoded = coder.encode(
    ['bytes32', 'uint256', 'address', 'bytes32', 'uint256', 'uint256', 'uint256', 'uint256'],
    [DOMAIN, BigInt(chainId), coreAddress, rulesHash, BigInt(seed), BigInt(epochId), BigInt(attemptId), BigInt(ticketId)]
  );
  return Number(BigInt(keccak256(encoded)) & 1n);
}

/**
 * Independent deterministic full-epoch replay from public seed + ticket roster.
 * Produces attempt-by-attempt history and final conservation ledger to cross-check against on-chain state.
 */
export function replayEpoch({ chainId, coreAddress, rulesHash, epochId, seed, price, tickets }) {
  const ticketPrice = BigInt(price);
  let active = tickets.map((t) => ({
    id: BigInt(t.id),
    owner: t.owner,
    balance: ticketPrice,
  }));

  const attempts = [];
  let attemptId = 0n;
  let validRoundId = 0;
  let totalRefunds = 0n;
  let totalDust = 0n;

  while (active.length > 2 && attemptId < 1000n) {
    attemptId += 1n;
    const heads = [];
    const tails = [];
    for (const t of active) {
      const side = deriveSide({
        chainId,
        coreAddress,
        rulesHash,
        seed,
        epochId,
        attemptId,
        ticketId: t.id,
      });
      if (side === 0) heads.push(t);
      else tails.push(t);
    }

    const valid = heads.length > 0 && tails.length > 0 && heads.length !== tails.length;
    if (!valid) {
      attempts.push({
        attemptId: Number(attemptId),
        valid: false,
        validRoundId: null,
        beforeCount: active.length,
        afterCount: active.length,
        heads: heads.length,
        tails: tails.length,
        refundEach: 0n,
        refundTotal: 0n,
        pool: 0n,
        dust: 0n,
        afterBalance: active[0]?.balance ?? 0n,
      });
      continue;
    }

    validRoundId += 1;
    const survivors = heads.length > tails.length ? heads : tails;
    const eliminated = heads.length > tails.length ? tails : heads;
    const beforeBal = active[0].balance;
    const refundEach = beforeBal / 2n;
    const forfeitEach = beforeBal - refundEach;
    const refundTotal = BigInt(eliminated.length) * refundEach;
    const pool = BigInt(eliminated.length) * forfeitEach;
    const nextCount = BigInt(survivors.length);
    const share = pool / nextCount;
    const dust = pool % nextCount;
    const afterBal = beforeBal + share;

    totalRefunds += refundTotal;
    totalDust += dust;

    attempts.push({
      attemptId: Number(attemptId),
      valid: true,
      validRoundId,
      beforeCount: active.length,
      afterCount: survivors.length,
      heads: heads.length,
      tails: tails.length,
      eliminatedIds: eliminated.map((t) => Number(t.id)),
      refundEach,
      refundTotal,
      pool,
      dust,
      afterBalance: afterBal,
    });

    active = survivors.map((t) => ({ ...t, balance: afterBal }));
  }

  let finalTotal = 0n;
  let feeTotal = 0n;
  let feeA = 0n;
  let feeB = 0n;
  let prizeEach = 0n;
  let finalDust = 0n;

  if (active.length === 2) {
    finalTotal = active[0].balance * 2n;
    feeTotal = (finalTotal * 600n) / 10000n;
    feeA = feeTotal / 2n;
    feeB = feeTotal - feeA;
    const prizePool = finalTotal - feeTotal;
    prizeEach = prizePool / 2n;
    finalDust = prizePool % 2n;
    totalDust += finalDust;
  }

  return {
    attempts,
    validRounds: validRoundId,
    invalidAttempts: attempts.length - validRoundId,
    finalists: active,
    summary: {
      totalDeposited: BigInt(tickets.length) * ticketPrice,
      totalRefunds,
      feeTotal,
      feeA,
      feeB,
      prizeEach,
      totalPrizes: prizeEach * 2n,
      totalDust,
    },
  };
}
