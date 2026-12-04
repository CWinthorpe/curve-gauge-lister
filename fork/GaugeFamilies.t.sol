// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ForkGaugeFamiliesScenarios} from "../test/fork/ForkGaugeFamilies.t.sol";

/// @dev Concrete fork runner for the two §3.5 RESTATEMENT identities
/// (reused real root/vault coverage on HYBRID3's clock, adapters and
/// same-tx FD law). Lives outside the default source roots; instantiated
/// only under FOUNDRY_PROFILE=fork.
contract GaugeFamiliesForkTest is ForkGaugeFamiliesScenarios {}
