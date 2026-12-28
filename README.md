# TimeLockMerkleDropH12

**Hour 12 of 24 — Halfway Around the Mirror (180°) · The Shutter Holds**  
Secret Santa (#simsanta) for cee.wtf on Sepolia

This vault records the first successful claim for each index. Claims cost no protocol fee, mint nothing and pay no ETH. There is no protocol token, proxy, pause switch or upgrade mechanism.

## Eligibility limit

**Anyone can claim any unused index while the window is open.** The specified proof check takes a caller-supplied `bytes32` leaf and checks whether folding the supplied siblings into it yields the public root. An empty proof leaves the input unchanged, so `verifyLeaf(MERKLE_ROOT, [])` succeeds. The tests exercise this case against the fixed root.

The contract never derives a leaf from the caller or index. A proof can be reused for other indices, and a copied submission can get there first. Treat the record as evidence of submission only. Anyone assigning gifts or other benefits should check eligibility independently. The owner cannot correct or delete records.

## Deployment

| Parameter | Fixed value |
| --- | --- |
| Network | Sepolia, chain ID `11155111` |
| Single application | `src/TimeLockMerkleDropH12.sol:TimeLockMerkleDropH12` |
| Constructor | Zero arguments, zero ETH, no external calls or time checks |
| Owner | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` |
| `DROP_HOUR` | `12` |
| `symbol()` and `totalSupply()` | `TLMD12` and `0` |
| `UNLOCK_AT` | `1798693200` · 2026-12-31 05:00:00 UTC, inclusive |
| `EXPIRES_AT` | `1798779600` · 2027-01-01 05:00:00 UTC, exclusive |
| `MERKLE_ROOT` | `0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394` |

The launch operator should confirm the owner, root and dates before deployment. The factory deploys the contract directly. All library code is internal and there is no initialization transaction. Deploying late shortens the usable window. Deployment at or after expiry succeeds with claims permanently closed.

## Claims

The organizer supplies the index, leaf and any sibling hashes in order from leaf to root. `verifyLeaf(leaf, proof)` uses OpenZeppelin `MerkleProof.verify` with sorted Keccak-256 pairs. It works at any time and performs no additional leaf hashing. The brief supplied only the root, so the organizer should verify a real nonempty proof from the original tree before publishing it.

Call `claim(index, leaf, proof)` with zero ETH. The inclusion block's timestamp determines whether the claim falls inside the 86,400-second window. The contract checks these conditions in order.

| Condition | Result |
| --- | --- |
| Before opening | `NotYetUnlocked()` |
| At or after expiry | `DropExpired()` |
| Index already used | `AlreadyClaimed()` |
| Proof fails | `InvalidProof()` |

On success the vault sets one bit in a 256-index bitmap word, saves the record, and emits `DropClaimed(dropHour, index, claimant, leaf, claimedAt)`. The first three fields are indexed. The claimant is the immediate caller, including a relayer if one submits the transaction. Use `isWindowOpen()` and `isClaimed(index)` to check current state. `claimRecord(index)` returns the claimant, leaf and Unix timestamp as a `uint64`. Unused indices return all zeros.

## After launch

- The launch operator verifies the runtime and constants on Sepolia and publishes the confirmed address. There are no settings to change.
- Plain ETH transfers are optional and create no entitlement or refund. Only the fixed owner can call `sweepAfterExpiry(to)`, starting exactly at expiry. Ownership cannot be transferred or recovered. Loss of owner access strands any ETH.
- The owner chooses a payable recipient other than the zero address or the vault. A guarded sweep sends the entire balance and emits `Swept(to, amount)`. A failed call reverts the whole sweep, allowing a retry. An empty balance causes no transfer or event. The owner can sweep later deposits again.

## Local verification

The repository includes OpenZeppelin Contracts 5.3.0 (the four required sources) and forge-std 1.9.7 under `lib/`, with their licenses. No package installation or network access is needed with the pinned compilers installed.

```sh
forge fmt --check
forge build
FOUNDRY_FUZZ_SEED=0xe63f928c131bcd283f7002d99c9c14ef26b99cae7ee963b86a7fd0a453771145 forge test
FOUNDRY_PROFILE=solc024 forge build
FOUNDRY_PROFILE=solc024 FOUNDRY_FUZZ_SEED=0xe63f928c131bcd283f7002d99c9c14ef26b99cae7ee963b86a7fd0a453771145 forge test
```

The source targets Solidity `^0.8.24`. The `solc024` profile pins 0.8.24. The default profile pins 0.8.26 for the launch checks, which require that exact version. Both target Shanghai with 200 optimizer runs, the Yul optimizer disabled, and no CBOR metadata. The builds have the same ABI and 2,518-byte runtime with Keccak-256 hash `0x5673efb9905d95ae568baf1e5bd1f632dc0c0c1a664eff293d9fda2e7740fd83`. Their creation code differs. Use the same artifact for CREATE2 address prediction and deployment.

The Foundry suite covers construction before, during and after the window, exact time boundaries, revert priority, event data, bitmap isolation, ETH conservation, failed transfers and reentry by an authorized receiver. Independent review is still needed before release.
