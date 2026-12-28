# TimeLockMerkleDropH12 tests

The original unit tests are retained. The additional suites exercise the accepted
contract directly, using the existing vendored forge-std and OpenZeppelin sources.
They need no RPC, network access, keys, or additional dependencies.

```sh
forge build
FOUNDRY_FUZZ_SEED=0xe63f928c131bcd283f7002d99c9c14ef26b99cae7ee963b86a7fd0a453771145 forge test
```

The existing `solc024` profile can also compile and test the application with
Solidity 0.8.24. No project configuration is changed by these tests.

## Coverage

`TimeLockMerkleDropH12.Adversarial.t.sol` supplements the existing exact opening
and closing boundary tests with:

- Deployment and time checks across the full `uint256` timestamp domain, including
  zero and values beyond `uint64`.
- Dense bitmap words, the maximum index, duplicate rejection, and untouched neighbors.
- Immediate contract callers, owner authentication independent of `tx.origin`, and
  rejection of common pause, upgrade, mint, and configuration selectors.
- Empty, one-wei, and large sweeps; failed recipient recovery; donation during a
  callback; authorized reentrancy; and rejection of attached ETH.
- The supplied `WalletGas` helper, copied intact, for funded and empty sweeps,
  a recipient that writes storage, recovery after a failed transfer, and claims
  in empty and partially occupied bitmap words.
- Compatibility of arbitrary proof inputs with the specified OpenZeppelin API.

The added stateless fuzz tests use 1,000 runs under the default profile.

## Stateful properties

`TimeLockMerkleDropH12.Invariant.t.sol` runs 256 sequences of 64 randomized actions.
`H12Handler` drives three actors and the fixed owner through donations, valid and
invalid claims, authorized and unauthorized sweeps, rejecting recipients, invalid
recipients, and monotonic time changes. Every sequence begins with a donation and
a successful claim, and includes a final recovery attempt after expiry.

| Review perspective | Property exercised | Relevant implementation |
| --- | --- | --- |
| Conservation | Vault ETH plus cumulative swept ETH equals donations; recipient balances equal swept ETH; claims pay nothing | `receive`, `claim`, `sweepAfterExpiry` |
| State transitions | Bitmap and records match the first successful claim; failed calls preserve them; expiry never reopens | `claim`, `isClaimed`, `claimRecord`, `isWindowOpen` |
| Round trips and narrowing | Repeated deposit/sweep cycles neither lose nor create ETH; one wei is recoverable; stored timestamps remain within the window | `claim` timestamp cast and `sweepAfterExpiry` |
| Adversarial calls | Non-owners and early sweeps fail; invalid recipients cannot drain funds; failed callbacks do not lock subsequent recovery | `sweepAfterExpiry` |
| Protocol-specific behavior | Constants and zero supply persist; exact error precedence and event fields agree with successful actions | All public views, `claim`, `sweepAfterExpiry` |

Expected records use an ordinary mapping and a finite set of boundary indices,
independent of the implementation's packed bitmap. Cumulative ETH amounts come
from submitted actions. The handler records unexpected outcomes in a persistent
failure marker, checked by an invariant, rather than reverting and allowing an
invariant runner to discard them. A deterministic handler test reaches every
phase and both successful and rejected operations.

## Proof fixture limitation

The brief supplies the immutable root but no original tree or nonempty valid
proof. Positive claims therefore use the specified raw verifier's identity case:
`leaf = MERKLE_ROOT` with an empty proof. These tests establish submission-record
semantics, not recipient eligibility or a binding between the leaf, index, and
caller. Nonempty proof inputs are checked against OpenZeppelin without changing
the deployed root or mocking verification.
