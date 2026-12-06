// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";

/// @notice sAERO, the staking NFT: Aero V3's VotingEscrow, from the verified Base source of
///         0xBF7977E1521e9a3032bf7243Ee4712f311f13915. Struct layouts must match theirs exactly.
interface IAeroVotingEscrow is IERC721 {
    struct StakedBalance {
        uint128 amount;
        uint48 end;
        bool isPermanent;
    }

    /// Source leg of a VoterPaymentsModule (VPM) move: weight taken from a tokenId.
    struct SourceDelta {
        uint256 tokenId;
        uint128 amount;
    }

    /// Destination leg of a VPM move: tokenId 0 is the fee accumulator (burned), type(uint256).max mints a new
    /// sAERO to `recipient`.
    struct DestinationDelta {
        uint256 tokenId;
        uint128 amount;
        address recipient;
    }

    function TOKEN() external view returns (address);
    function VOTER() external view returns (address);

    function createStake(uint128 _value, uint48 _stakingWeeks, bool _isPermanent) external returns (uint256 _tokenId);
    function increaseStakeAmount(uint256 _tokenId, uint128 _value) external;
    function upgradeToPermanentStake(uint256 _tokenId) external;

    function staked(uint256 _tokenId) external view returns (StakedBalance memory);
    function isAuthorizedVPM(address _account) external view returns (bool);

    function tokenOfOwnerByIndex(address _owner, uint256 _index) external view returns (uint256);

    /// Delegate `_delegator`'s governance votes to `_delegatee` (0 or itself to clear). Permanent stakes only; not in
    /// the block it changed owner. A transfer clears it.
    function delegate(uint256 _delegator, uint256 _delegatee) external;

    function delegates(uint256 _delegator) external view returns (uint256);
}
