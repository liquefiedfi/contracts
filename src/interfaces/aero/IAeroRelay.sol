// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/// @notice The parts of an Aero Autopilot (a Relay) that Liquefied uses, from the verified Base source of the live
///         Maxi implementation 0x3909f8b833A8Beba57CEf8c6E713E885b6c359cE (USDC Maxi
///         0xAfa7cA53e0A63d94218728842ED286308435DD86). Struct layouts must match theirs exactly.
interface IAeroRelay {
    /// The Autopilot's tier. Only a Protocol Autopilot's owner can eject a deposit, and only a Maxi Autopilot's reward
    /// token is fixed.
    enum RelayType {
        Maxi,
        ProtocolL1,
        ProtocolL2
    }

    /// One deposit, by id: pending while `requestedAt` is non-zero (`amount` is net weight), processed once it is zero
    /// (`amount` is the shares it holds). Deleted when it exits.
    struct Deposit {
        address recipient;
        uint48 requestedAt;
        uint128 tokenId;
        uint128 amount;
    }

    /// The Autopilot's settings, fixed at its creation but for `name`. `keeperWindow`: how long the keeper has to
    /// process a deposit before anyone may; `evacuationWindow`: once the oldest withdrawal has waited this long since
    /// it was registered and the idle weight cannot pay it, anyone, not only the owner, may close the Autopilot.
    struct RelayConfig {
        uint256 tokenId;
        uint256 minDeposit;
        uint256 keeperWindow;
        uint256 entrypointTimelock;
        uint48 lockWeeks;
        uint48 evacuationWindow;
        string name;
        string symbol;
    }

    /// Move the whole stake of `_tokenId` (`_amount` must be type(uint256).max) into the Autopilot, queued until it is
    /// processed; the shares then go to `_recipient`. The caller must own or be approved for it.
    function requestDeposit(uint256 _tokenId, uint256 _amount, address _recipient) external;

    /// Process deposits that have waited at least the Autopilot's keeper window. Anyone can call it.
    function processOverduePending(uint256[] calldata _ids) external;

    /// Exit one processed deposit whole: its shares queue, and the weight later lands on `_destination`.
    function registerOnWithdrawQueue(uint256 _depositId, uint256 _destination) external;

    /// Vote in Aero's governance with the PT votes delegated to the caller at the proposal's snapshot: the Autopilot
    /// casts the same share of its own sAERO's votes as those PT votes are of all PT. `_support` 0 against, 1 for,
    /// 2 abstain, 255 fractional (weights in `_params`).
    function expressVote(uint256 _proposalId, uint8 _support, bytes calldata _params, string calldata _reason) external;

    /// Pay the caller's accrued `_token` rewards to `_to`.
    function claim(address _token, address _to) external returns (uint256 _amount);

    function claimable(address _holder, address _token) external view returns (uint256 _amount);
    function deposits(uint256 _id)
        external
        view
        returns (address _recipient, uint48 _requestedAt, uint128 _tokenId, uint128 _amount);
    function depositList() external view returns (uint40 _head, uint40 _tail, uint40 _count);
    /// The exit queue: the oldest exit still waiting (zero when drained), the last id issued, and how many wait.
    function withdrawQueue() external view returns (uint40 _head, uint40 _tail, uint40 _count);
    /// One queued exit; all zero once the Autopilot has settled it.
    function withdrawals(uint256 _id)
        external
        view
        returns (address _holder, uint48 _registeredAt, uint256 _shares, uint256 _destination);
    /// Shares a holder has queued to exit and not yet settled.
    function escrowedShares(address _holder) external view returns (uint256 _shares);
    function rewardTokens() external view returns (address[] memory _tokens);
    function relayType() external view returns (RelayType _relayType);
    function relayConfig() external view returns (RelayConfig memory _config);
    function totalBacking() external view returns (uint256 _backing);
    function principalToken() external view returns (address);
    function yieldToken() external view returns (address);
    function vpm() external view returns (address);
    function VOTING_ESCROW() external view returns (address);
}

/// @notice The Autopilot's PT (a RelayTokenVotes clone, Solady ERC20Votes): its holder may delegate the PT votes
///         `expressVote` counts. Every holder delegates to itself on its first mint.
interface IAeroRelayVotes {
    function delegate(address _delegatee) external;
    function delegates(address _delegator) external view returns (address);
}
