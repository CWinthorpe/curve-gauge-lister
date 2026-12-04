// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ForkExpirySpec} from "../test/fork/ForkExpiry.t.sol";

/// @dev Concrete fork runner for the §8.4 live-gauge expiry birth
/// (actual-listedAt boundary, real FD cooldown rejection with complete
/// retention, same-tx atomic accounting on the direct retry). Instantiated
/// only under FOUNDRY_PROFILE=fork.
contract ExpiryForkTest is ForkExpirySpec {}
